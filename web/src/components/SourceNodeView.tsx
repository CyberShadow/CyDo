import { h } from "preact";
import { useContext, useEffect, useMemo, useState } from "preact/hooks";
import type { SourceNode } from "../lib/sourceTree";
import {
  buildSourceRenderPieces,
  type SourceRenderPiece,
} from "../lib/sourceTreeRenderPlan";
import {
  HighlightGateContext,
  highlightClass,
  type Highlight,
  highlightedSourceRows,
  provisionalTokens,
  tokenize,
  useHighlight,
  renderHighlightedSource,
  tokenStyle,
  type ThemedToken,
} from "../highlight";
import { useCurrentTheme } from "../useTheme";
import { CodePre, CopyButton } from "./CopyButton";
import { LocalFileDocument } from "./LocalFileContext";
import { Markdown } from "./Markdown";
import { ApplyPatchChanges } from "./FileChangeRow";
import { FileContentPreview } from "./file-preview/FileContentPreview";
import { SourceRenderedToggle } from "./file-preview/SourceRenderedToggle";

type InlinePiece = Extract<SourceRenderPiece, { kind: "inline" }>;

function isInlineCode({ highlightSource: { language } }: InlinePiece): boolean {
  return (
    !!language &&
    language !== "text" &&
    language !== "plain" &&
    language !== "terminal-output" &&
    language !== "process-output"
  );
}

function highlightKey({ language, text }: SourceNode): string {
  return JSON.stringify([language, text]);
}

function useInlineHighlights(
  blocks: RenderBlock[],
  externallyManagedRoot: SourceNode | undefined,
) {
  const gate = useContext(HighlightGateContext);
  const { sources, keys } = useMemo(() => {
    const sources = new Map<string, SourceNode>();
    const keys = new Map<SourceNode, string>();
    for (const block of blocks) {
      if (block.kind !== "inline") continue;
      for (const { highlightSource } of block.pieces) {
        if (
          highlightSource === externallyManagedRoot ||
          keys.has(highlightSource)
        )
          continue;
        const key = highlightKey(highlightSource);
        keys.set(highlightSource, key);
        sources.set(key, highlightSource);
      }
    }
    return { sources, keys };
  }, [blocks, externallyManagedRoot]);
  const theme = useCurrentTheme() === "light" ? "github-light" : "github-dark";
  type Entry = { source: SourceNode; rows: ThemedToken[][] | null };
  const [highlighted, setHighlighted] = useState<{
    sources: typeof sources;
    theme: typeof theme;
    entries: Map<string, Entry>;
  }>();
  const previous =
    highlighted?.theme === theme ? highlighted.entries : undefined;
  const matches = highlighted?.sources === sources && previous !== undefined;

  useEffect(() => {
    if (!gate || matches) return;
    const controller = new AbortController();
    const { signal } = controller;
    void Promise.all(
      Array.from(sources, async ([key, source]) => {
        const exact = previous?.get(key);
        if (exact) return [key, exact] as const;
        const rows = await tokenize(
          source.text,
          source.language,
          theme,
          signal,
        );
        signal.throwIfAborted();
        if (rows !== null) highlightedSourceRows(source.text, rows);
        return [key, { source, rows }] as const;
      }),
    ).then(
      (entries) => {
        if (!signal.aborted)
          setHighlighted({ sources, theme, entries: new Map(entries) });
      },
      (error: unknown) => {
        if (!signal.aborted) throw error;
      },
    );
    return () => {
      controller.abort();
    };
  }, [sources, theme, gate, matches, previous]);

  return useMemo(() => {
    const result = new Map<
      string,
      { tokens: ThemedToken[] | null; pending: boolean }
    >();
    for (const [key, source] of sources) {
      const exact = previous?.get(key);
      if (exact) {
        result.set(key, { tokens: exact.rows?.flat() ?? null, pending: false });
        continue;
      }
      let prefix: Entry | undefined;
      for (const candidate of previous?.values() ?? []) {
        const { language, text } = candidate.source;
        if (
          candidate.rows &&
          language === source.language &&
          text.length > (prefix?.source.text.length ?? 0) &&
          source.text.startsWith(text)
        )
          prefix = candidate;
      }
      // The inline renderer fills gaps in the source without projecting plain tokens.
      const rows =
        prefix?.rows && provisionalTokens(source.text, prefix.rows, false);
      result.set(key, { tokens: rows ? rows.flat() : null, pending: true });
    }
    return new Map(
      Array.from(keys, ([source, key]) => [source, result.get(key)!]),
    );
  }, [sources, keys, previous]);
}

function renderInlineTokens(piece: InlinePiece, tokens: ThemedToken[]) {
  const { start, end } = piece.highlightSpan;
  // A raw fragment can survive when its parent span cannot be projected.
  if (
    !piece.projection &&
    piece.text !== piece.highlightSource.text.slice(start, end)
  )
    return piece.text;
  let first = 0;
  let last = tokens.length;
  while (first < last) {
    const middle = Math.floor((first + last) / 2);
    const token = tokens[middle]!;
    if (token.offset + token.content.length <= start) first = middle + 1;
    else last = middle;
  }

  const parts: (string | h.JSX.Element)[] = [];
  let cursor = 0;
  const project = piece.projection?.();
  for (let index = first; index < tokens.length; index++) {
    const token = tokens[index]!;
    if (token.offset >= end) break;
    const local = {
      start: Math.max(start, token.offset) - start,
      end: Math.min(end, token.offset + token.content.length) - start,
    };
    const rawStart = project ? project(local.start) : local.start;
    const rawEnd = project ? project(local.end) : local.end;
    if (rawStart === null || rawEnd === null) return piece.text;
    const raw = { start: rawStart, end: rawEnd };
    if (raw.start > cursor) parts.push(piece.text.slice(cursor, raw.start));
    if (raw.end > raw.start) {
      parts.push(
        <span key={index} style={tokenStyle(token)}>
          {piece.text.slice(raw.start, raw.end)}
        </span>,
      );
    }
    cursor = raw.end;
  }
  parts.push(piece.text.slice(cursor));
  return parts;
}

function SourceInlineEmbedView({
  piece,
  tokens,
  dim,
}: {
  piece: InlinePiece;
  tokens: ThemedToken[] | null | undefined;
  dim: boolean;
}) {
  const content = tokens ? renderInlineTokens(piece, tokens) : piece.text;
  const className = highlightClass(dim);
  if (!piece.projectedInline)
    return className ? (
      <span class={className}>{content}</span>
    ) : (
      <>{content}</>
    );
  return (
    <span
      class={className}
      data-testid="source-projected-inline"
      data-language={piece.language}
    >
      {content}
    </span>
  );
}

function SourceRichEmbedView({
  piece,
  terminator,
  preClass,
  blockClass,
}: {
  piece: Extract<SourceRenderPiece, { kind: "rich" }>;
  terminator: string;
  preClass: string;
  blockClass?: string;
}) {
  const sourceText = piece.sourceText + terminator;
  const { tokens: sourceTokens, pending } = useHighlight(
    piece.mode === "rich-markdown" ? sourceText : null,
    piece.mode === "rich-markdown" ? "markdown" : null,
  );
  const blockClassName = blockClass ? ` ${blockClass}` : "";

  if (piece.mode === "rich-markdown") {
    const markdown = (
      <Markdown
        text={piece.text}
        documentMode={piece.document !== undefined}
        class="text-content"
        enableSourceToggle={false}
      />
    );
    return (
      <div class={`source-tree-rich-block${blockClassName}`}>
        <SourceRenderedToggle
          defaultSource={false}
          sourceView={
            <CodePre
              class={highlightClass(pending, preClass)}
              copyText={sourceText}
            >
              {renderHighlightedSource(sourceText, sourceTokens)}
            </CodePre>
          }
          renderedView={
            piece.document ? (
              <LocalFileDocument
                filePath={piece.document.filePath}
                agentReported
              >
                {markdown}
              </LocalFileDocument>
            ) : (
              markdown
            )
          }
        />
      </div>
    );
  }

  if (piece.mode === "rich-patch") {
    return (
      <div class={`source-tree-rich-block${blockClassName}`}>
        <ApplyPatchChanges patchText={piece.text} alwaysShowMeta />
      </div>
    );
  }

  if (!piece.document)
    throw new Error("Rich code without a document must be expanded");
  return (
    <div class={`source-tree-rich-block${blockClassName}`}>
      <FileContentPreview
        filePath={piece.document.filePath}
        agentReported
        content={piece.text}
        sourceContent={sourceText}
        defaultSource={false}
      />
    </div>
  );
}

type InlineBlock = {
  kind: "inline";
  id: string;
  pieces: Array<Extract<SourceRenderPiece, { kind: "inline" }>>;
  terminator: string;
};

type RichBlock = {
  kind: "rich";
  id: string;
  piece: Extract<SourceRenderPiece, { kind: "rich" }>;
  terminator: string;
};

type RenderBlock = InlineBlock | RichBlock;

function toRenderBlocks(
  pieces: readonly SourceRenderPiece[],
  prefix = "",
): RenderBlock[] {
  const blocks: RenderBlock[] = [];
  let inline: Array<Extract<SourceRenderPiece, { kind: "inline" }>> = [];
  const flushInline = () => {
    if (inline.length === 0) return;
    blocks.push({
      kind: "inline",
      id: prefix + inline[0]!.id,
      pieces: inline,
      terminator: "",
    });
    inline = [];
  };
  for (const piece of pieces) {
    if (piece.kind === "inline") {
      inline.push(piece);
      continue;
    }
    flushInline();
    const id = prefix + piece.id;
    if (piece.mode === "rich-code" && !piece.document) {
      const expanded = toRenderBlocks(piece.pieces, id + ".");
      if (piece.terminator) expanded.at(-1)!.terminator += piece.terminator;
      for (const block of expanded) blocks.push(block);
    } else {
      blocks.push({ kind: "rich", id, piece, terminator: "" });
    }
  }
  flushInline();
  return blocks;
}

function sourceTreeBlockClass(index: number, count: number): string {
  const classes = ["source-tree-block"];
  if (index === 0) classes.push("source-tree-block-start");
  if (index === count - 1) classes.push("source-tree-block-end");
  return classes.join(" ");
}

export function SourceNodeView({
  root,
  copyText,
  preClass = "write-content",
  externalRootHighlight,
}: {
  root: SourceNode;
  copyText: string;
  preClass?: string;
  externalRootHighlight?: Highlight;
}) {
  const blocks = useMemo(
    () => toRenderBlocks(buildSourceRenderPieces(root)),
    [root],
  );
  const inlineHighlights = useInlineHighlights(
    blocks,
    externalRootHighlight ? root : undefined,
  );
  const rootTokenRows = externalRootHighlight?.tokens;
  const rootTokens = useMemo(() => {
    if (!rootTokenRows) return null;
    highlightedSourceRows(root.text, rootTokenRows);
    return rootTokenRows.flat();
  }, [root.text, rootTokenRows]);

  function isPending(piece: InlinePiece): boolean {
    if (externalRootHighlight && piece.highlightSource === root)
      return externalRootHighlight.pending;
    return (
      inlineHighlights.get(piece.highlightSource)!.pending &&
      isInlineCode(piece)
    );
  }

  return (
    <div
      data-testid="source-tree-input"
      class="code-pre-wrap source-tree-blocks"
    >
      <CopyButton text={copyText} />
      {blocks.map((block, index) => {
        const blockClass = sourceTreeBlockClass(index, blocks.length);
        if (block.kind === "inline") {
          const allPending = block.pieces.every(isPending);
          return (
            <pre
              key={block.id}
              class={highlightClass(allPending, `${preClass} ${blockClass}`)}
            >
              {block.pieces.map((piece) => (
                <SourceInlineEmbedView
                  key={piece.id}
                  piece={piece}
                  tokens={
                    externalRootHighlight && piece.highlightSource === root
                      ? rootTokens
                      : inlineHighlights.get(piece.highlightSource)!.tokens
                  }
                  dim={!allPending && isPending(piece)}
                />
              ))}
              {block.terminator}
            </pre>
          );
        }
        return (
          <SourceRichEmbedView
            key={block.id}
            piece={block.piece}
            terminator={block.terminator}
            preClass={preClass}
            blockClass={blockClass}
          />
        );
      })}
    </div>
  );
}
