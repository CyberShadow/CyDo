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

function useInlineHighlights(
  blocks: RenderBlock[],
  externallyManagedRoot: SourceNode | undefined,
) {
  const gate = useContext(HighlightGateContext);
  const sources = useMemo(
    () => [
      ...new Set(
        blocks.flatMap((block) =>
          block.kind === "inline"
            ? block.pieces.flatMap(({ highlightSource }) =>
                highlightSource === externallyManagedRoot
                  ? []
                  : [highlightSource],
              )
            : [],
        ),
      ),
    ],
    [blocks, externallyManagedRoot],
  );
  const theme = useCurrentTheme() === "light" ? "github-light" : "github-dark";
  const [highlighted, setHighlighted] = useState<{
    sources: SourceNode[];
    theme: typeof theme;
    tokens: ReadonlyMap<SourceNode, ThemedToken[] | null>;
  } | null>(null);

  const matches =
    highlighted?.sources === sources && highlighted.theme === theme;

  useEffect(() => {
    if (!gate || sources.length === 0 || matches) return;
    let active = true;
    void Promise.all(
      sources.map(async (source) => {
        const tokens = await tokenize(source.text, source.language, theme);
        if (tokens !== null) highlightedSourceRows(source.text, tokens);
        return [source, tokens?.flat() ?? null] as const;
      }),
    ).then((entries) => {
      if (active) setHighlighted({ sources, theme, tokens: new Map(entries) });
    });
    return () => {
      active = false;
    };
  }, [sources, theme, gate, matches]);

  return matches ? highlighted.tokens : null;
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
              <LocalFileDocument filePath={piece.document.filePath}>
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
    return inlineHighlights === null && isInlineCode(piece);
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
                      : inlineHighlights?.get(piece.highlightSource)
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
