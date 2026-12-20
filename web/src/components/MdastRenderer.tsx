import {
  stripSuggestionTags,
  suggestionsForBlock,
} from "../lib/suggestionTags";
import { SuggestionChip } from "./SuggestionChip";
import {
  encodeHtmlElement,
  encodeImageMarkdown,
  encodeMarkdownDefinitionDestination,
  encodeMarkdownDestination,
  encodeMarkdownText,
  encodeMarkdownTitle,
} from "../lib/markdownSerialization";
import { decodeString } from "micromark-util-decode-string";
import {
  collectDefinitions,
  decodeCharacterReferences,
  imageAltParts,
  referenceKey,
  referenceSuffix,
} from "../lib/markdownParser";
import {
  assembleRawHtml,
  blockLines,
  isPhrasingNode,
  rootProvenance,
  type BlockRange,
} from "../lib/rawHtml";
import {
  h,
  Fragment,
  createContext,
  type ComponentChildren,
  type HTMLAttributes,
  type VNode,
} from "preact";
import { useContext, useEffect, useRef, useState } from "preact/hooks";
import {
  highlightClass,
  useHighlight,
  renderHighlightedSource,
} from "../highlight";
import { useCurrentTheme } from "../useTheme";
import { CopyButton } from "./CopyButton";
import { TaskLink } from "./TaskLink";
import { LocalFileContext, useLocalFileAccess } from "./LocalFileContext";
import { PathDisplay } from "./PathDisplay";
import { isPlainLinkClick, ownsLinkClick } from "./file-preview/linkClick";
import { LinkControls } from "./file-preview/LinkControls";
import { GitCommitCard } from "./git/GitCommitCard";
import { DetachedGitCommitToggle, GitCommitChip } from "./git/GitCommitChip";
import { GitSubjectBatchProvider } from "./git/GitSubjectBatch";
import { OpenInFileViewerButton } from "./file-preview/OpenInFileViewerButton";
import { LiveFilePreview, fileTabUrl } from "./file-preview/LiveFilePreview";
import {
  collectHostedLinks,
  type FileLinkNode,
  type LinkTarget,
} from "../lib/localFileLinks";

import type {
  Definition,
  Link,
  Root,
  RootContent,
  PhrasingContent,
  LinkReference,
  ImageReference,
  FootnoteDefinition,
  FootnoteReference,
  ListItem as MdastListItem,
  Table,
  TableRow,
  TableCell,
  Parent,
  Paragraph,
} from "mdast";

export const StaticMarkdownContext = createContext(false);

interface ReferenceQuote {
  markdown: string;
  definition: readonly [key: string, source: string];
}

const ReferenceQuoteContext = createContext<
  ReadonlyMap<FileLinkNode, ReferenceQuote>
>(new Map());

const FlowMetadataContext = createContext<{
  markdown: ReadonlyMap<RootContent, string>;
  suppressed: ReadonlySet<RootContent>;
  keys?: ReadonlyMap<RootContent, string | number>;
}>({ markdown: new Map(), suppressed: new Set() });

interface SuggestionRenderOptions {
  isPending: boolean;
  decisions: ReturnType<typeof suggestionsForBlock>;
}

const SuggestionRenderContext = createContext<
  SuggestionRenderOptions | undefined
>(undefined);

const ProvenanceContext = createContext(true);

function useAnnotation(value: string | undefined): string | undefined {
  const enabled = useContext(ProvenanceContext);
  const staticRendering = useContext(StaticMarkdownContext);
  return enabled && !staticRendering ? value : undefined;
}

export function MdastRenderer({
  ast,
  blockRanges,
  source,
  rawHtml,
  suggestions,
  stableBlocks,
  pendingBlocks,
}: {
  ast: Root;
  blockRanges: ReadonlyMap<RootContent, BlockRange>;
  source: string;
  rawHtml: boolean;
  suggestions?: boolean;
  stableBlocks?: boolean;
  pendingBlocks?: ReadonlySet<RootContent>;
}): VNode {
  const definitions = new Map<string, Definition>();
  for (const node of ast.children) collectDefinitions(node, definitions);
  const quotes = new Map<FileLinkNode, ReferenceQuote>();
  const resolved = ast.children.map((node) =>
    resolveDestinations(node, definitions, quotes),
  );
  const assembled = rawHtml ? assembleRawHtml(resolved) : undefined;
  const children = assembled?.children ?? resolved;
  let keys = assembled?.keys;
  if (stableBlocks && !assembled) {
    const occurrences = new Map<string, number>();
    const stableKeys = new Map<RootContent, string>();
    for (const [i, node] of resolved.entries()) {
      const original = ast.children[i]!;
      const range = blockRanges.get(original);
      if (!range)
        throw new Error(`Missing stable block range for ${original.type}`);
      // A block's identity follows its type and exact non-separator source lines.
      // Incremark can split indented code or multiline HTML comments at a blank line at EOF, then merge and remount them on append.
      const key = `${original.type}\u0000${blockLines(source, range)}`;
      const occurrence = occurrences.get(key) ?? 0;
      occurrences.set(key, occurrence + 1);
      stableKeys.set(node, `${key}\u0000${occurrence}`);
    }
    keys = stableKeys;
  }
  const suggestionBlocks = suggestions
    ? new Map(
        resolved.map((node, i): [RootContent, SuggestionRenderOptions] => {
          const original = ast.children[i]!;
          return [
            node,
            {
              isPending: pendingBlocks?.has(original) ?? false,
              decisions: suggestionsForBlock(original),
            },
          ];
        }),
      )
    : undefined;

  if (assembled) {
    for (const [copy, original] of assembled.copies) {
      if (copy.type !== "link" || original.type !== "link") continue;
      const quote = quotes.get(original);
      if (quote) quotes.set(copy, quote);
    }
  }
  const { sources, suppressed } = rootProvenance({
    originals: ast.children,
    ranges: blockRanges,
    source,
    assembly: assembled ?? { children: resolved },
    transformBlockSource: suggestions ? stripSuggestionTags : undefined,
  });

  const access = useLocalFileAccess();
  const content = (
    <ReferenceQuoteContext.Provider value={quotes}>
      <FlowMetadataContext.Provider
        value={{ markdown: sources, suppressed, keys }}
      >
        <FlowChildren items={children} suggestionBlocks={suggestionBlocks} />
      </FlowMetadataContext.Provider>
    </ReferenceQuoteContext.Provider>
  );
  return access ? (
    <GitSubjectBatchProvider>{content}</GitSubjectBatchProvider>
  ) : (
    content
  );
}

type FlowParagraph = (
  node: Paragraph,
  index: number,
  key: string | number,
) => VNode;

function FlowChildren({
  items,
  paragraph,
  suggestionBlocks,
}: {
  items: RootContent[];
  paragraph?: FlowParagraph;
  suggestionBlocks?: ReadonlyMap<RootContent, SuggestionRenderOptions>;
}): VNode {
  const { keys, suppressed } = useContext(FlowMetadataContext);
  const rendered: VNode[] = [];
  for (let i = 0; i < items.length; ) {
    const node = items[i]!;
    const key = keys?.get(node) ?? i;
    if (isPhrasingNode(node)) {
      const run: PhrasingContent[] = [node];
      while (i + 1 < items.length) {
        const next = items[i + 1]!;
        if (!isPhrasingNode(next)) break;
        run.push(next);
        i++;
      }
      rendered.push(
        <LinkHost key={key} nodes={run}>
          <InlineChildren nodes={run} />
        </LinkHost>,
      );
    } else {
      const block =
        paragraph && node.type === "paragraph" ? (
          paragraph(node, i, key)
        ) : suppressed.has(node) ? (
          <ProvenanceContext.Provider key={key} value={false}>
            <BlockNode node={node} />
          </ProvenanceContext.Provider>
        ) : (
          <BlockNode key={key} node={node} />
        );
      rendered.push(
        suggestionBlocks ? (
          <SuggestionRenderContext.Provider
            key={key}
            value={suggestionBlocks.get(node)}
          >
            {block}
          </SuggestionRenderContext.Provider>
        ) : (
          block
        ),
      );
    }
    i++;
  }
  return <>{rendered}</>;
}

function htmlAttributes(
  node: Extract<RootContent, { type: "htmlElement" }>,
  markdown: string | undefined,
) {
  const { open, reversed, ...attrs } = node.attrs;
  return {
    ...attrs,
    "data-markdown": markdown,
    open: open === undefined ? undefined : true,
    "data-message-default-open": open === undefined ? undefined : "",
    reversed: reversed === undefined ? undefined : true,
  };
}

// Type guard for nodes that have children
function isParent(
  node: RootContent | PhrasingContent,
): node is Parent & (RootContent | PhrasingContent) {
  return "children" in node;
}

// Incremark's marked engine exposes marked strings with references still encoded.
// R1: Decode inline URL references once. The parser already handles escapes.
// R2: Strip definition angle delimiters and decode raw escapes and references.
// R3: Resolve AST references by normalized label, first definition wins; unwrap inner links and keep unresolved references literal.
// R4: Reconstruct unresolved references only from AST children, alt, and label.
// A1: The definition regex truncates space-bearing angles and misses multiline definitions.
// A2: Escaped label brackets can arrive as nested reference nodes.
// A3: Whitespace-separated references can arrive merged.
// A4: Escaped and unescaped inline ampersand entities can have identical URLs.
// A5: Autolink entities decode just as they do in marked's rendered HTML.
// A6: Unresolved image alt and reference labels are plain strings with literal markup.
// A7: Prefer the outer link for nested anchors; some inner references arrive flattened as text.
// A8: htmldiff can merge block-type replacements and omit attribute-only changes.
// A10: Inline Markdown in image alt remains literal without re-parsing.
// A11: Web URLs use browser serialization, which can differ from marked's encodeURI.
// A12: Escaped entities in definitions and image alt remain literal where marked decodes them.
// A13: When quoted documents conflict on a reference label, the first definition wins.
// A14: Incremark's definition regex truncates some titles with parentheses or nested quotes.
// A15: The legacy numeric reference &#128; decodes to U+FFFD instead of the browser's euro sign.
// A16: Loose tasks put the checkbox in the first paragraph when the AST cannot distinguish placement.
// A17: Incremark treats an ordered list starting at zero as starting at one.
// A18: The definition regex can truncate titles containing nested quotes.
// A19: Incremark can extract a definition immediately after prose where marked keeps it as text.
// A20: Incremark can split a loose list at fenced code or a thematic break inside an item.
// A21: Incremark can split a list at a Setext heading inside an item.
// A22: Quoted relative destinations resolve from the session directory, as on master.
// A23: Chat displays raw HTML literally, including entity spelling and block line breaks.
// A24: Heredocs targeting multiple Markdown files stay in chat mode, as on master.
// A25: HTML tags close at their Markdown container boundary. Block tags within
//      Markdown paragraphs can stay nested until HTML is reparsed by the diff.
// A26: Raw link labels flatten Markdown blocks, and paragraphs inside HTML
//      wrappers in tight lists keep their paragraph tags.
// A27: Subtrees with overlapping top-level HTML extents, including foster
//      parenting, carry no provenance and quote from rendered content.
// A28: HTML regions are annotated only at the root and only when their HTML
//      segments match the Incremark ranges.
//      Root placeholders can retain their annotations when nested.
// A29: Source annotations use LF-normalized Markdown.
// A30: A selection within one inline HTML text node quotes plain text, as for
//      emphasis and code, because cloneContents copies only the selected text.
// A31: Browsers can separate adjacent HTML regions with paragraph breaks and
//      omit hidden comments when quoting them together. Each region on its
//      own still quotes its exact source.
// A32: The D1 drop set applies to the parsed tree. As in browsers, HTML
//      tree construction can move content out of a dropped element. CyDo
//      renders that content through the ordinary sanitizer. Examples include
//      <svg><span>x</span></svg>, <math><b>x</b></math>, a <select> closed
//      implicitly by <input> or another <select>, and a Markdown block after
//      an unclosed block-level <svg>.
function resolveDestinations(
  node: RootContent,
  definitions: ReadonlyMap<string, Definition>,
  quotes: Map<FileLinkNode, ReferenceQuote>,
  insideLink = false,
): RootContent {
  if (node.type === "text") {
    return { ...node, value: decodeCharacterReferences(node.value) };
  }
  if (
    (node.type === "image" || node.type === "imageReference") &&
    node.alt != null
  ) {
    node = { ...node, alt: decodeString(node.alt) };
  }
  if (node.type === "link" || node.type === "image") {
    node = {
      ...node,
      url: decodeCharacterReferences(node.url),
      title:
        node.title == null ? node.title : decodeCharacterReferences(node.title),
    };
  }
  let reference: LinkReference | ImageReference | undefined;
  let resolvedDefinition: Definition | undefined;
  if (
    (!insideLink && node.type === "linkReference") ||
    node.type === "imageReference"
  ) {
    const definition = definitions.get(referenceKey(node));
    if (definition) {
      reference = node;
      resolvedDefinition = definition;
      const { url } = definition;
      const title =
        definition.title == null
          ? definition.title
          : decodeString(definition.title);
      // Incremark leaves definition escapes and references raw, along
      // with the angle delimiters on explicit definitions.
      const destination = decodeString(
        url.startsWith("<") && url.endsWith(">") ? url.slice(1, -1) : url,
      );
      node =
        node.type === "linkReference"
          ? { type: "link", children: node.children, url: destination, title }
          : { type: "image", alt: node.alt, url: destination, title };
    }
  }
  node =
    "children" in node
      ? ({
          ...node,
          children: resolveChildren(
            node.children,
            definitions,
            quotes,
            insideLink || node.type === "link",
          ),
        } as RootContent)
      : node;
  if (
    reference &&
    resolvedDefinition &&
    (node.type === "link" || node.type === "image")
  ) {
    const label = reference.label ?? reference.identifier;
    const content =
      node.type === "link"
        ? node.children.map(labelMarkdown).join("")
        : encodeMarkdownText(node.alt ?? "");
    const markdown = `${node.type === "image" ? "!" : ""}[${content}][${label}]`;
    const definition = `[${resolvedDefinition.label ?? resolvedDefinition.identifier}]: ${encodeMarkdownDefinitionDestination(node.url)}${encodeMarkdownTitle(node.title)}`;
    quotes.set(node, {
      markdown,
      definition: [referenceKey(resolvedDefinition), definition],
    });
  }
  return node;
}

function resolveChildren(
  children: readonly RootContent[],
  definitions: ReadonlyMap<string, Definition>,
  quotes: Map<FileLinkNode, ReferenceQuote>,
  insideLink: boolean,
): RootContent[] {
  return children.flatMap((child) =>
    insideLink &&
    (child.type === "link" ||
      (child.type === "linkReference" && definitions.has(referenceKey(child))))
      ? resolveChildren(child.children, definitions, quotes, insideLink)
      : [resolveDestinations(child, definitions, quotes, insideLink)],
  );
}

function codeBlockText(value: string): string {
  // Match marked's final newline without adding one when the value already ends in it.
  return value.endsWith("\n") ? value : value + "\n";
}

function FootnoteMarker({
  node,
}: {
  node: FootnoteDefinition | FootnoteReference;
}) {
  const marker = `[^${node.label ?? node.identifier}]${node.type === "footnoteDefinition" ? ":" : ""}`;
  const markdown = useAnnotation(marker);
  return <span data-markdown={markdown}>{marker}</span>;
}

// Render a block-level node
function BlockNode({ node }: { node: RootContent }): VNode | null {
  const markdown = useAnnotation(
    useContext(FlowMetadataContext).markdown.get(node),
  );
  const staticRendering = useContext(StaticMarkdownContext);
  const suggestions = useContext(SuggestionRenderContext);
  switch (node.type) {
    case "paragraph":
      return <ParagraphNode nodes={node.children} markdown={markdown} />;
    case "heading": {
      const tag = `h${node.depth}` as const;
      return (
        <LinkHost nodes={node.children}>
          {h(
            tag,
            { "data-markdown": markdown },
            <InlineChildren nodes={node.children} />,
          )}
        </LinkHost>
      );
    }
    case "code":
      if (staticRendering) {
        return (
          <pre class={node.lang ? `language-${node.lang}` : undefined}>
            <code>{codeBlockText(node.value)}</code>
          </pre>
        );
      }
      if (node.lang === "mermaid") {
        return <MermaidBlock code={node.value} markdown={markdown} />;
      }
      return (
        <CodeBlock
          lang={node.lang ?? null}
          code={node.value}
          markdown={markdown}
        />
      );
    case "blockquote":
      return (
        <blockquote data-markdown={markdown}>
          <FlowChildren items={node.children} />
        </blockquote>
      );
    case "list": {
      const items = node.children;
      const isTask = items.some((li) => li.checked != null);
      const Tag = node.ordered ? "ol" : "ul";
      return (
        <Tag
          data-markdown={markdown}
          class={isTask ? "task-list" : undefined}
          start={node.ordered && node.start != null ? node.start : undefined}
        >
          {items.map((li, i) => (
            <ListItemNode key={i} node={li} loose={node.spread === true} />
          ))}
        </Tag>
      );
    }
    case "thematicBreak":
      return <hr data-markdown={markdown} />;
    case "table":
      return <TableNode node={node} markdown={markdown} />;
    case "html":
      if (suggestions?.isPending && suggestions.decisions.pending.has(node))
        return null;
      return (
        <p class="markdown-html-source" data-markdown={markdown}>
          {node.value.replace(/\n+$/, "")}
        </p>
      );
    case "htmlElement":
      return h<object>(
        node.tagName,
        htmlAttributes(node, markdown),
        <FlowChildren items={node.children} />,
      );
    case "footnoteDefinition": {
      const marker = (
        <>
          <FootnoteMarker node={node} />{" "}
        </>
      );
      return (
        <div data-markdown={markdown}>
          {node.children[0]?.type !== "paragraph" && <p>{marker}</p>}
          <FlowChildren
            items={node.children}
            paragraph={(child, i, key) => (
              <ParagraphNode
                key={key}
                nodes={child.children}
                prefix={i === 0 ? marker : undefined}
              />
            )}
          />
        </div>
      );
    }
    case "definition":
      return null; // metadata, not rendered
    default:
      // Fallback: render children if present, otherwise skip
      if (isParent(node)) return <FlowChildren items={node.children} />;
      return null;
  }
}

function ParagraphNode({
  nodes,
  markdown,
  tight = false,
  prefix,
}: {
  nodes: PhrasingContent[];
  markdown?: string;
  tight?: boolean;
  prefix?: VNode;
}): VNode {
  const lines: PhrasingContent[][] = [];
  const lineEnds: number[] = [];
  let lineStart = 0;
  // Only direct breaks split a paragraph. Breaks inside inline nodes stay
  // with those nodes, including any links and panels they contain.
  nodes.forEach((node, i) => {
    if (node.type === "break") {
      lines.push(nodes.slice(lineStart, i));
      lineEnds.push(i);
      lineStart = i + 1;
    }
  });
  lines.push(nodes.slice(lineStart));
  lineEnds.push(nodes.length);

  const { panelsByGroup, ...host } = useLinkHost(lines);
  const children: VNode[] = [];
  let start = 0;
  panelsByGroup.forEach((panels, line) => {
    const last = line === lines.length - 1;
    if (panels.length === 0 && !last) return;

    const end = lineEnds[line]!;
    const content = (
      <>
        {start === 0 && prefix}
        <InlineChildren nodes={nodes.slice(start, end)} />
      </>
    );
    children.push(
      tight ? (
        <Fragment key={start}>{content}</Fragment>
      ) : (
        <p
          key={start}
          data-markdown={start === 0 ? markdown : undefined}
          data-markdown-part={
            markdown === undefined || (start === 0 && last)
              ? undefined
              : start === 0
                ? "head"
                : last
                  ? "last"
                  : "middle"
          }
          class={
            `${start > 0 ? "paragraph-continuation" : ""} ${last ? "" : "paragraph-interrupted"}`.trim() ||
            undefined
          }
        >
          {content}
        </p>
      ),
    );
    // Keep figures as siblings so their link keys survive line regrouping.
    children.push(...panels);
    start = end + 1;
  });

  return (
    <LinkHostContext.Provider value={host}>{children}</LinkHostContext.Provider>
  );
}

// Render a list item
function ListItemNode({
  node,
  loose,
}: {
  node: MdastListItem;
  loose: boolean;
}): VNode {
  const checkbox =
    node.checked == null ? undefined : (
      <>
        <input type="checkbox" checked={node.checked} disabled />{" "}
      </>
    );
  return (
    <li class={checkbox ? "task-list-item" : undefined}>
      {node.children[0]?.type !== "paragraph" && checkbox}
      <FlowChildren
        items={node.children}
        paragraph={(child, i, key) => (
          <ParagraphNode
            key={key}
            nodes={child.children}
            tight={!loose}
            prefix={i === 0 ? checkbox : undefined}
          />
        )}
      />
    </li>
  );
}

// Render a GFM table
function TableNode({
  node,
  markdown,
}: {
  node: Table;
  markdown?: string;
}): VNode {
  const align: (string | null | undefined)[] = node.align ?? [];
  const rows: TableRow[] = node.children;
  const headerRow: TableRow | undefined = rows[0];
  const bodyRows = rows.slice(1);

  const alignStyle = (i: number) => {
    const a = align[i];
    return a ? { textAlign: a } : undefined;
  };

  return (
    <LinkHost nodes={rows.flatMap((row) => row.children)}>
      <table data-markdown={markdown}>
        {headerRow && (
          <thead>
            <tr>
              {headerRow.children.map((cell: TableCell, i: number) => (
                <th key={i} style={alignStyle(i)}>
                  <InlineChildren nodes={cell.children} />
                </th>
              ))}
            </tr>
          </thead>
        )}
        {bodyRows.length > 0 && (
          <tbody>
            {bodyRows.map((row: TableRow, ri: number) => (
              <tr key={ri}>
                {row.children.map((cell: TableCell, ci: number) => (
                  <td key={ci} style={alignStyle(ci)}>
                    <InlineChildren nodes={cell.children} />
                  </td>
                ))}
              </tr>
            ))}
          </tbody>
        )}
      </table>
    </LinkHost>
  );
}

// Render inline/phrasing content children
function InlineChildren({ nodes }: { nodes: PhrasingContent[] }): VNode {
  const { suppressed } = useContext(FlowMetadataContext);
  const suggestions = useContext(SuggestionRenderContext);
  const items: VNode[] = [];
  for (let i = 0; i < nodes.length; i++) {
    const node = nodes[i]!;
    const tag = node.type === "html" ? node : undefined;
    const pair = tag && suggestions?.decisions.pairs.get(tag);
    if (pair) {
      // Preview splits only occur at breaks. A valid body's sibling nodes
      // occupy one line and contain no breaks, links or images.
      const end = i + pair.labelLength + 1;
      items.push(
        <SuggestionChip key={i} body={pair.body}>
          <InlineChildren nodes={nodes.slice(i + 1, end)} />
        </SuggestionChip>,
      );
      i = end;
    } else if (
      !(tag && suggestions?.isPending && suggestions.decisions.pending.has(tag))
    ) {
      items.push(
        suppressed.has(node) ? (
          <ProvenanceContext.Provider key={i} value={false}>
            <InlineNode node={node} />
          </ProvenanceContext.Provider>
        ) : (
          <InlineNode key={i} node={node} />
        ),
      );
    }
  }
  return <>{items}</>;
}

// Render a single inline/phrasing node
function InlineNode({ node }: { node: PhrasingContent }): VNode | null {
  const markdown = useAnnotation(
    useContext(FlowMetadataContext).markdown.get(node),
  );
  switch (node.type) {
    case "text":
      return h(Fragment, null, node.value);
    case "strong":
      return (
        <strong>
          <InlineChildren nodes={node.children} />
        </strong>
      );
    case "emphasis":
      return (
        <em>
          <InlineChildren nodes={node.children} />
        </em>
      );
    case "delete":
      return (
        <del>
          <InlineChildren nodes={node.children} />
        </del>
      );
    case "inlineCode":
      return <code>{node.value}</code>;
    case "footnoteReference":
      return <FootnoteMarker node={node} />;
    case "link":
    case "image":
      return <AnnotatedInlineLink node={node} />;
    case "linkReference":
      return (
        <>
          [<InlineChildren nodes={node.children} />]{referenceSuffix(node)}
        </>
      );
    case "imageReference":
      return <>{`![${node.alt ?? ""}]${referenceSuffix(node)}`}</>;
    case "break":
      return <br />;
    case "html":
      return h(Fragment, null, node.value);
    case "htmlElement": {
      const attrs = {
        ...htmlAttributes(node, markdown),
        "data-markdown-html": true,
      };
      return h<object>(
        node.tagName,
        attrs,
        <InlineChildren nodes={node.children as PhrasingContent[]} />,
      );
    }
    default: {
      // Fallback for unknown inline types
      const content: RootContent = node as RootContent;
      if (isParent(content)) {
        return <InlineChildren nodes={content.children as PhrasingContent[]} />;
      }
      const value = (content as { value?: unknown }).value;
      if (typeof value === "string") {
        return h(Fragment, null, value);
      }
      return null;
    }
  }
}

type Expandable<T> = T & { expanded: boolean; toggle: () => void };
type HostedLink =
  | Exclude<LinkTarget, { kind: "local" | "git-commit" }>
  | Expandable<Extract<LinkTarget, { kind: "local" }>>
  | Expandable<Extract<LinkTarget, { kind: "git-commit" }>>;

interface LinkHostState {
  links: ReadonlyMap<FileLinkNode, HostedLink>;
  controlsByAnchor: ReadonlyMap<FileLinkNode, readonly VNode[]>;
}

const LinkHostContext = createContext<LinkHostState | null>(null);
const InsideAnchorContext = createContext(false);

function useLinkHost(
  groups: readonly (readonly (PhrasingContent | TableCell)[])[],
) {
  const access = useLocalFileAccess();
  const base = useContext(LocalFileContext);
  const [overrides, setOverrides] = useState<ReadonlyMap<string, boolean>>(
    () => new Map(),
  );
  const links = new Map<FileLinkNode, HostedLink>();
  const controlsByAnchor = new Map<FileLinkNode, VNode[]>();
  const occurrences = new Map<string, number>();
  const panelsByGroup = groups.map((nodes) => {
    const panels: VNode[] = [];
    for (const { node, target, anchor } of collectHostedLinks(
      nodes,
      base && "webUrl" in base ? base.webUrl : (access?.baseDir ?? null),
    )) {
      if (target.kind !== "local" && target.kind !== "git-commit") {
        links.set(node, target);
        continue;
      }

      const group = JSON.stringify(
        target.kind === "local"
          ? [node.type, target.path]
          : [node.type, "git", target.hash, target.repositories],
      );
      const occurrence = occurrences.get(group) ?? 0;
      occurrences.set(group, occurrence + 1);
      const key = `${group}:${occurrence}`;
      const expanded =
        overrides.get(key) ??
        (node.type === "image" &&
          (target.kind === "git-commit" ||
            !access?.ancestorPaths.includes(target.path)));
      const toggle = () => {
        setOverrides((previous) => new Map(previous).set(key, !expanded));
      };
      links.set(node, { ...target, expanded, toggle });
      if (access && anchor) {
        const controls = controlsByAnchor.get(anchor) ?? [];
        controls.push(
          target.kind === "local" ? (
            <LocalFileControls
              key={key}
              path={target.path}
              expanded={expanded}
              toggle={toggle}
            />
          ) : (
            <DetachedGitCommitToggle
              key={key}
              reference={{
                hash: target.hash,
                repositories: target.repositories,
              }}
              expanded={expanded}
              toggle={toggle}
            />
          ),
        );
        controlsByAnchor.set(anchor, controls);
      }
      if (access && expanded) {
        if (target.kind === "git-commit") {
          panels.push(
            <GitCommitCard
              key={key}
              hash={target.hash}
              repositories={target.repositories}
              showRepository={target.repositoryGiven}
            />,
          );
        } else {
          const { path } = target;
          panels.push(
            <figure key={key} class="local-file-expansion" data-markdown="">
              <figcaption class="local-file-expansion-caption" title={path}>
                <PathDisplay path={path} />
              </figcaption>
              <div class="local-file-expansion-body">
                <LiveFilePreview path={path} linkImage />
              </div>
            </figure>,
          );
        }
      }
    }
    return panels;
  });
  return { links, controlsByAnchor, panelsByGroup };
}

function LinkHost({
  nodes,
  children,
}: {
  nodes: readonly (PhrasingContent | TableCell)[];
  children: ComponentChildren;
}) {
  const {
    panelsByGroup: [panels],
    ...host
  } = useLinkHost([nodes]);
  return (
    <>
      <LinkHostContext.Provider value={host}>
        {children}
      </LinkHostContext.Provider>
      {panels!.length > 0 && (
        <div class="local-file-expansions" data-markdown="">
          {panels}
        </div>
      )}
    </>
  );
}

export function encodeLinkLabelText(value: string): string {
  // Incremark can re-tokenize backslash-escaped brackets inside a link label.
  return encodeMarkdownText(value)
    .replace(/\\([[\]])/g, (_, bracket: string) =>
      bracket === "[" ? "&#91;" : "&#93;",
    )
    .replaceAll("\r", "&#13;")
    .replaceAll("\n", "&#10;");
}

function labelMarkdown(node: PhrasingContent): string {
  switch (node.type) {
    case "text":
      return encodeLinkLabelText(node.value);
    case "html":
      return node.value;
    case "htmlElement":
      return encodeHtmlElement(
        node.tagName,
        Object.entries(node.attrs),
        (node.children as PhrasingContent[]).map(labelMarkdown).join(""),
      );
    case "strong":
    case "emphasis":
    case "delete": {
      const marker = { strong: "**", emphasis: "*", delete: "~~" }[node.type];
      return marker + node.children.map(labelMarkdown).join("") + marker;
    }
    case "inlineCode": {
      const longest = (node.value.match(/`+/g) ?? []).reduce(
        (max, run) => Math.max(max, run.length),
        0,
      );
      const fence = "`".repeat(longest + 1);
      const pad =
        /^`|`$/.test(node.value) ||
        (node.value.startsWith(" ") &&
          node.value.endsWith(" ") &&
          /[^ ]/.test(node.value))
          ? " "
          : "";
      return fence + pad + node.value + pad + fence;
    }
    case "image":
    case "link":
      return linkMarkdown(node);
    case "linkReference":
      return (
        encodeLinkLabelText("[") +
        node.children.map(labelMarkdown).join("") +
        encodeLinkLabelText("]" + referenceSuffix(node))
      );
    case "imageReference":
      return encodeLinkLabelText(
        `![${node.alt ?? ""}]${referenceSuffix(node)}`,
      );
    case "footnoteReference":
      return encodeLinkLabelText(`[^${node.label ?? node.identifier}]`);
    case "break":
      return "\\\n";
    default: {
      const content = node as RootContent;
      if (isParent(content)) {
        return (content.children as PhrasingContent[])
          .map(labelMarkdown)
          .join("");
      }
      const value = (content as { value?: unknown }).value;
      if (typeof value === "string") {
        return encodeLinkLabelText(value);
      }
      return "";
    }
  }
}

function linkMarkdown(node: FileLinkNode): string {
  if (node.type === "image") {
    const properties = node.data?.hProperties;
    return encodeImageMarkdown(
      node.url,
      properties?.alt ?? node.alt,
      properties?.title ?? node.title,
      properties,
    );
  }
  const label = node.children.map(labelMarkdown).join("");
  return `[${label}](${encodeMarkdownDestination(node.url)}${encodeMarkdownTitle(node.title)})`;
}

function AnnotatedInlineLink({ node }: { node: FileLinkNode }) {
  const quote = useContext(ReferenceQuoteContext).get(node);
  const markdown = useAnnotation(quote?.markdown);
  const definition = useAnnotation(quote && JSON.stringify(quote.definition));
  const link = <InlineLink node={node} />;
  return markdown !== undefined ? (
    <span data-markdown={markdown} data-markdown-definition={definition}>
      {link}
    </span>
  ) : (
    link
  );
}

function linkLabelText(node: RootContent | PhrasingContent): string {
  if (node.type === "text" || node.type === "inlineCode") return node.value;
  if (node.type === "image" || node.type === "imageReference") {
    return node.alt ?? "";
  }
  if (node.type === "break") return "\n";
  return isParent(node) ? node.children.map(linkLabelText).join("") : "";
}

function imageAltLabel(alt: string) {
  return imageAltParts(alt).map((part, index) =>
    index % 2 ? <code key={index}>{part}</code> : part,
  );
}

function InlineLink({ node }: { node: FileLinkNode }) {
  const source = useContext(FlowMetadataContext).markdown.get(node);
  const markdown = useAnnotation(source);
  const access = useLocalFileAccess();
  const base = useContext(LocalFileContext);
  const host = useContext(LinkHostContext);
  if (!host) throw new Error("Markdown link has no host");
  const insideAnchor = useContext(InsideAnchorContext);
  const staticRendering = useContext(StaticMarkdownContext);
  const link = host.links.get(node);
  if (!link) throw new Error("Markdown link was not classified by its host");
  const properties = node.data?.hProperties;
  const globalAttrs = {
    align: properties?.align,
    // Preact types only the standard lowercase dir keywords. Preserve the
    // authored attribute, including valid case-insensitive spellings.
    dir: properties?.dir as HTMLAttributes<HTMLElement>["dir"],
    lang: properties?.lang,
    title: properties?.title,
  };
  const dimensions = node.type === "image" ? node.data?.hProperties : undefined;
  const fallbackMarkdown = useAnnotation(source ?? linkMarkdown(node));
  if (link.kind === "task") {
    if (node.type === "image") {
      return (
        <img
          {...globalAttrs}
          width={dimensions?.width}
          height={dimensions?.height}
          data-markdown={markdown}
          src={node.url}
          data-markdown-destination={node.url}
          alt={dimensions?.alt ?? node.alt ?? ""}
          title={properties?.title ?? node.title ?? undefined}
        />
      );
    }
    if (insideAnchor || staticRendering) {
      const label = <InlineChildren nodes={node.children} />;
      return properties ? <span {...globalAttrs}>{label}</span> : label;
    }
    return (
      <TaskReference
        node={node}
        tid={link.tid}
        markdown={fallbackMarkdown}
        attrs={globalAttrs}
      />
    );
  }
  const label =
    node.type === "link" ? (
      <InlineChildren nodes={node.children} />
    ) : (
      imageAltLabel(node.alt ?? "")
    );
  if (link.kind === "web") {
    const { url } = link;
    const quoteDestination = base && "webUrl" in base ? url : node.url;
    if (node.type === "image") {
      return (
        <img
          {...globalAttrs}
          width={dimensions?.width}
          height={dimensions?.height}
          data-markdown={markdown}
          src={url}
          data-markdown-destination={quoteDestination}
          alt={dimensions?.alt ?? node.alt ?? ""}
          title={properties?.title ?? node.title ?? undefined}
        />
      );
    }
    if (insideAnchor) {
      return properties ? <span {...globalAttrs}>{label}</span> : <>{label}</>;
    }
    return (
      <>
        <a
          {...globalAttrs}
          href={url}
          data-markdown={markdown}
          data-markdown-destination={quoteDestination}
          title={properties?.title ?? node.title ?? undefined}
          target="_blank"
          rel="noopener noreferrer"
        >
          <InsideAnchorContext.Provider value={true}>
            {label}
          </InsideAnchorContext.Provider>
        </a>
        {host.controlsByAnchor.get(node)}
      </>
    );
  }
  if (!access || link.kind === "unresolved") {
    const title =
      base && "unavailableReason" in base
        ? base.unavailableReason
        : link.kind === "unresolved"
          ? link.reason
          : `${link.kind === "local" ? link.path : node.url} (not available here)`;
    return (
      <span
        {...globalAttrs}
        class="local-file-link local-file-link-inert"
        title={properties?.title ?? title}
        data-markdown={fallbackMarkdown}
      >
        {label}
      </span>
    );
  }
  if (link.kind === "git-commit") {
    return (
      <span
        class="markdown-task-reference git-commit-reference"
        data-markdown={linkMarkdown(node)}
      >
        <GitCommitChip
          reference={{ hash: link.hash, repositories: link.repositories }}
          written={{ text: linkLabelText(node), node: label }}
          title={node.title ?? node.url}
          expanded={link.expanded}
          toggle={link.toggle}
          showToggle={!insideAnchor}
        />
      </span>
    );
  }
  const { path, expanded, toggle } = link;
  const title = properties?.title ?? node.title ?? path;
  const nestedControls =
    !insideAnchor && node.type === "link"
      ? collectHostedLinks(node.children, access.baseDir).map(
          ({ node: child }, index) => {
            const nested = host.links.get(child)!;
            if (nested.kind === "git-commit") {
              return (
                <DetachedGitCommitToggle
                  key={index}
                  reference={{
                    hash: nested.hash,
                    repositories: nested.repositories,
                  }}
                  expanded={nested.expanded}
                  toggle={nested.toggle}
                />
              );
            }
            return nested.kind === "local" ? (
              <LocalFileControls
                key={index}
                path={nested.path}
                expanded={nested.expanded}
                toggle={nested.toggle}
              />
            ) : null;
          },
        )
      : null;
  return (
    <span
      class={
        insideAnchor ? "local-file-link" : "local-file-link file-reference-chip"
      }
      data-markdown={fallbackMarkdown}
    >
      {insideAnchor ? (
        <span {...globalAttrs} class="local-file-link-label" title={title}>
          {label}
        </span>
      ) : (
        <a
          {...globalAttrs}
          class="local-file-link-label"
          href={fileTabUrl(access.tid, path)}
          data-markdown-destination={node.url}
          title={title}
          target="_blank"
          rel="noopener noreferrer"
          onClick={(event) => {
            if (!isPlainLinkClick(event)) return;
            event.preventDefault();
            if (ownsLinkClick(event)) toggle();
          }}
        >
          <InsideAnchorContext.Provider value={true}>
            {label}
          </InsideAnchorContext.Provider>
        </a>
      )}
      {nestedControls}
      {!insideAnchor && (
        <LocalFileControls path={path} expanded={expanded} toggle={toggle} />
      )}
    </span>
  );
}

function TaskReference({
  node,
  tid,
  markdown,
  attrs,
}: {
  node: Link;
  attrs: Pick<HTMLAttributes<HTMLElement>, "dir" | "lang" | "title"> & {
    align?: string;
  };
  tid: number;
  markdown?: string;
}) {
  const [child] = node.children;
  const bare =
    node.children.length === 1 &&
    child?.type === "text" &&
    child.value === String(tid);
  return (
    <span {...attrs} class="markdown-task-reference" data-markdown={markdown}>
      {!bare && (
        <>
          <span class="markdown-task-reference-label">
            <InlineChildren nodes={node.children} />
          </span>{" "}
        </>
      )}
      <TaskLink
        tid={tid}
        layout="chip"
        testId="markdown-task-reference"
        markdownDestination={node.url}
      />
    </span>
  );
}

function LocalFileControls({
  path,
  expanded,
  toggle,
}: {
  path: string;
  expanded: boolean;
  toggle: () => void;
}) {
  const access = useLocalFileAccess()!;
  return (
    <LinkControls label={path} expanded={expanded} toggle={toggle}>
      <OpenInFileViewerButton path={path} access={access} />
    </LinkControls>
  );
}

// Mermaid diagram — lazy-loads the mermaid library on first use
let mermaidPromise: Promise<typeof import("mermaid")> | null = null;
let mermaidCurrentTheme: string | null = null;

async function initializeMermaid(
  m: typeof import("mermaid"),
  theme: "default" | "dark",
) {
  const initialize = m.default.initialize.bind(m.default) as unknown as (
    options: Parameters<typeof m.default.initialize>[0],
  ) => unknown;
  await Promise.resolve(
    initialize({ startOnLoad: false, suppressErrorRendering: true, theme }),
  );
  mermaidCurrentTheme = theme;
  return m;
}

function getMermaid(theme: "default" | "dark") {
  if (!mermaidPromise) {
    mermaidPromise = import("mermaid").then((m) => initializeMermaid(m, theme));
  } else if (mermaidCurrentTheme !== theme) {
    mermaidPromise = mermaidPromise.then((m) => initializeMermaid(m, theme));
  }
  return mermaidPromise;
}

function MermaidBlock({
  code,
  markdown,
}: {
  code: string;
  markdown?: string;
}): VNode {
  const containerRef = useRef<HTMLDivElement>(null);
  const cancelledRef = useRef(false);
  const [error, setError] = useState<string | null>(null);
  const appTheme = useCurrentTheme();
  const mermaidTheme = appTheme === "light" ? "default" : "dark";

  useEffect(() => {
    if (!containerRef.current || !code.trim()) return;
    cancelledRef.current = false;
    setError(null);
    const id = `mermaid-${Math.random().toString(36).slice(2, 9)}`;

    void getMermaid(mermaidTheme)
      .then(async (m) => {
        if (cancelledRef.current) return;
        try {
          const { svg } = await m.default.render(id, code);
          // eslint-disable-next-line @typescript-eslint/no-unnecessary-condition -- ref mutated by cleanup during await
          if (!cancelledRef.current && containerRef.current) {
            containerRef.current.innerHTML = svg;
            setError(null);
          }
        } catch (e) {
          // eslint-disable-next-line @typescript-eslint/no-unnecessary-condition -- ref mutated by cleanup during await
          if (!cancelledRef.current) {
            setError(e instanceof Error ? e.message : String(e));
          }
        }
      })
      .catch((e: unknown) => {
        if (!cancelledRef.current) {
          setError(e instanceof Error ? e.message : String(e));
        }
      });

    return () => {
      cancelledRef.current = true;
    };
  }, [code, mermaidTheme]);

  if (error) {
    return (
      <div class="mermaid-error" data-markdown={markdown}>
        <pre class="language-mermaid">
          <code>{code}</code>
        </pre>
        <div class="mermaid-error-msg">{error}</div>
      </div>
    );
  }

  return (
    <div class="mermaid-diagram" ref={containerRef} data-markdown={markdown} />
  );
}

// Code block with Shiki syntax highlighting
function CodeBlock({
  lang,
  code,
  markdown,
}: {
  lang: string | null;
  code: string;
  markdown?: string;
}): VNode {
  const displayCode = codeBlockText(code);
  const { tokens, pending } = useHighlight(displayCode, lang);
  return (
    <div class="code-pre-wrap" data-markdown={markdown}>
      <CopyButton text={displayCode} />
      <pre class={lang ? `language-${lang}` : undefined}>
        <code class={highlightClass(pending)}>
          {renderHighlightedSource(displayCode, tokens)}
        </code>
      </pre>
    </div>
  );
}
