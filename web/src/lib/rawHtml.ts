import { defaultTreeAdapter, html, parseFragment } from "parse5";
import type { DefaultTreeAdapterTypes } from "parse5";
import type { PhrasingContent, RootContent } from "mdast";

interface HtmlGlobalProperties {
  align?: string;
  dir?: string;
  lang?: string;
  title?: string;
}

declare module "mdast" {
  interface LinkData {
    hProperties?: HtmlGlobalProperties;
  }

  interface ImageData {
    hProperties?: HtmlGlobalProperties & {
      alt?: string;
      width?: string;
      height?: string;
    };
  }
}

const phrasingHtmlTags = new Set([
  "span",
  "br",
  "wbr",
  "b",
  "i",
  "strong",
  "em",
  "s",
  "strike",
  "del",
  "ins",
  "u",
  "sup",
  "sub",
  "kbd",
  "code",
  "samp",
  "var",
  "tt",
  "q",
  "mark",
  "small",
  "abbr",
  "cite",
  "dfn",
  "time",
  "bdo",
  "ruby",
  "rt",
  "rp",
]);
const flowTags = new Set([
  "h1",
  "h2",
  "h3",
  "h4",
  "h5",
  "h6",
  "p",
  "div",
  "blockquote",
  "pre",
  "hr",
  "details",
  "summary",
  "figure",
  "figcaption",
  "ol",
  "ul",
  "li",
  "dl",
  "dt",
  "dd",
  "table",
  "caption",
  "thead",
  "tbody",
  "tfoot",
  "tr",
  "th",
  "td",
]);
const dropTags = new Set([
  "script",
  "style",
  "title",
  "textarea",
  "xmp",
  "noembed",
  "noframes",
  "noscript",
  "plaintext",
  "template",
  "iframe",
  "object",
  "embed",
  "svg",
  "math",
  "select",
  "source",
  "input",
]);
const globalAttrs = new Set(["align", "title", "lang", "dir"]);
const cellAttrs = ["colspan", "rowspan", "valign", "width", "height"];
const elementAttrs = new Map<string, readonly string[]>([
  ["details", ["open"]],
  ["ol", ["start", "reversed", "type"]],
  ["li", ["value"]],
  ["th", [...cellAttrs, "scope"]],
  ["td", cellAttrs],
  ["table", ["width"]],
  ["time", ["datetime"]],
]);

const phrasingTypes: ReadonlySet<string> = new Set<PhrasingContent["type"]>([
  "text",
  "strong",
  "emphasis",
  "delete",
  "inlineCode",
  "footnoteReference",
  "link",
  "image",
  "linkReference",
  "imageReference",
  "break",
  "html",
]);

export function isPhrasingNode(node: RootContent): node is PhrasingContent {
  if (node.type === "htmlElement") {
    return (
      phrasingHtmlTags.has(node.tagName) && node.children.every(isPhrasingNode)
    );
  }
  return node.type !== "html" && phrasingTypes.has(node.type);
}

function placeholderTag(node: RootContent): string {
  switch (node.type) {
    case "paragraph":
      return "p";
    case "heading":
      return `h${node.depth}`;
    case "code":
      return "pre";
    case "blockquote":
    case "table":
      return node.type;
    case "list":
      return node.ordered ? "ol" : "ul";
    case "thematicBreak":
      return "hr";
    default:
      // Phrasing placeholders must stay inside foreign content until it is
      // sanitized. A custom tag cannot trigger a foreign-content breakout.
      return phrasingTypes.has(node.type) ? "cydo-phrasing" : "div";
  }
}

interface Span {
  start: number;
  end: number;
}

interface Boundary {
  index: number;
  htmlOffset?: number;
}

interface Coverage {
  start: Boundary;
  end: Boundary;
}

interface Assembly {
  children: RootContent[];
  coverage?: (Coverage | undefined)[];
  placeholderIndices?: ReadonlyMap<RootContent, number>;
}

type HtmlNode = DefaultTreeAdapterTypes.ChildNode;
const adapter = defaultTreeAdapter;
const divContext = adapter.createElement("div", html.NS.HTML, []);

function extent(
  node: HtmlNode,
  cache: Map<HtmlNode, Span | undefined>,
): Span | undefined {
  if (cache.has(node)) return cache.get(node);
  const location = node.sourceCodeLocation;
  let start = location?.startOffset ?? Infinity;
  let end = location?.endOffset ?? -Infinity;
  if (adapter.isElementNode(node)) {
    for (const child of node.childNodes) {
      const span = extent(child, cache);
      if (!span) continue;
      start = Math.min(start, span.start);
      end = Math.max(end, span.end);
    }
  }
  const span = start < end ? { start, end } : undefined;
  cache.set(node, span);
  return span;
}

function lowerBound(length: number, before: (i: number) => boolean): number {
  let lo = 0;
  let hi = length;
  while (lo < hi) {
    const mid = Math.floor((lo + hi) / 2);
    if (before(mid)) lo = mid + 1;
    else hi = mid;
  }
  return lo;
}

export function assembleRawHtml(children: RootContent[]): Assembly & {
  copies: ReadonlyMap<RootContent, RootContent>;
  keys: ReadonlyMap<RootContent, string | number>;
} {
  const copies = new Map<RootContent, RootContent>();
  const keys = new Map<RootContent, string | number>();
  return { ...assemble(children, copies, keys, true), copies, keys };
}

function assemble(
  children: RootContent[],
  copies: Map<RootContent, RootContent>,
  keys: Map<RootContent, string | number>,
  root: boolean,
): Assembly {
  let prepared = children;
  const raw: string[] = [];
  for (const [i, node] of children.entries()) {
    if (node.type === "html") {
      raw.push(node.value);
    } else if ("children" in node) {
      const nested = assemble(node.children, copies, keys, false).children;
      if (nested === node.children) continue;
      if (prepared === children) prepared = children.slice();
      const copy = { ...node, children: nested } as RootContent;
      copies.set(copy, node);
      prepared[i] = copy;
    }
  }
  if (!raw.length) return { children: prepared };

  const authorHtml = raw.join("").toLowerCase();
  const prefix = "data-cydo-md";
  let marker = prefix;
  for (let suffix = 1; authorHtml.includes(marker); suffix++) {
    marker = `${prefix}-${suffix}`;
  }

  let source = "";
  const segments: (Span & { index: number })[] = [];
  const starts = new Map<number, number>();
  for (const [index, node] of prepared.entries()) {
    if (node.type === "definition") continue;
    const start = source.length;
    if (node.type === "html") {
      source += node.value;
    } else {
      starts.set(index, start);
      const tag = placeholderTag(node);
      source += `<${tag} ${marker}="${index}">`;
      if (tag !== "hr") source += `</${tag}>`;
    }
    if (start < source.length)
      segments.push({ start, end: source.length, index });
  }

  const fragment = parseFragment(divContext, source, {
    sourceCodeLocationInfo: true,
  });
  const coverage = root ? new Array<Coverage | undefined>() : undefined;
  const placeholderIndices = root ? new Map<RootContent, number>() : undefined;
  const seen = new Set<number>();

  const extents = new Map<HtmlNode, Span | undefined>();

  function boundary(
    segment: Span & { index: number },
    offset: number,
  ): Boundary {
    return {
      index: segment.index,
      htmlOffset:
        prepared[segment.index]!.type === "html"
          ? offset - segment.start
          : undefined,
    };
  }

  function convertChildren(
    nodes: HtmlNode[],
    coverage?: (Coverage | undefined)[],
  ): RootContent[] {
    const occurrences = new Map<number, number>();
    return nodes.flatMap(convert).map(({ result, node, originalIndex }, i) => {
      const span = extent(node, extents);
      if (!span) {
        coverage?.push(undefined);
        keys.set(result, `implied-${i}`);
        return result;
      }
      const first = lowerBound(
        segments.length,
        (index) => segments[index]!.end <= span.start,
      );
      const firstIndex = segments[first]!.index;
      if (coverage) {
        const end = lowerBound(
          segments.length,
          (index) => segments[index]!.start < span.end,
        );
        coverage.push({
          start: boundary(segments[first]!, span.start),
          end: boundary(segments[end - 1]!, span.end),
        });
      }
      if (originalIndex !== undefined) {
        keys.set(result, originalIndex);
      } else {
        const occurrence = occurrences.get(firstIndex) ?? 0;
        occurrences.set(firstIndex, occurrence + 1);
        keys.set(result, `html-${firstIndex}-${occurrence}`);
      }
      return result;
    });
  }

  interface Converted {
    result: RootContent;
    node: HtmlNode;
    originalIndex?: number;
  }

  function convert(node: HtmlNode): Converted[] {
    function emit(result: RootContent, originalIndex?: number): Converted[] {
      return [{ result, node, originalIndex }];
    }

    if (adapter.isTextNode(node))
      return emit({ type: "text", value: node.value });
    if (!adapter.isElementNode(node)) return [];
    const { tagName } = node;
    if (dropTags.has(tagName)) return [];

    const attrs = new Map(node.attrs.map(({ name, value }) => [name, value]));
    const markerValue = attrs.get(marker);
    if (markerValue !== undefined) {
      const index = Number(markerValue);
      const start = starts.get(index);
      if (
        start !== undefined &&
        node.sourceCodeLocation?.startOffset === start
      ) {
        if (seen.has(index))
          throw new Error("Duplicate Markdown HTML placeholder");
        seen.add(index);
        const original = prepared[index]!;
        placeholderIndices?.set(original, index);
        return emit(original, index);
      }
    }

    const href = attrs.get("href");
    const src = attrs.get("src");
    const htmlProperties = (extra: readonly string[]) =>
      Object.fromEntries(
        [...attrs].filter(
          ([name]) => globalAttrs.has(name) || extra.includes(name),
        ),
      );
    if (tagName === "a" && href !== undefined) {
      return emit({
        type: "link",
        url: href,
        title: attrs.get("title"),
        data: { hProperties: htmlProperties([]) },
        // Block placeholders can be present. The link renderer flattens them.
        children: convertChildren(node.childNodes) as PhrasingContent[],
      });
    }
    if (tagName === "img" && src !== undefined) {
      return emit({
        type: "image",
        url: src,
        alt: attrs.get("alt"),
        title: attrs.get("title"),
        data: { hProperties: htmlProperties(["alt", "width", "height"]) },
      });
    }
    if (flowTags.has(tagName) || phrasingHtmlTags.has(tagName)) {
      return emit({
        type: "htmlElement",
        tagName,
        attrs: htmlProperties(elementAttrs.get(tagName) ?? []),
        children: convertChildren(node.childNodes),
      });
    }
    return node.childNodes.flatMap(convert);
  }

  return {
    children: convertChildren(fragment.childNodes, coverage),
    coverage,
    placeholderIndices,
  };
}

export interface BlockRange {
  start: number;
  end: number;
}

export function blockLines(source: string, { start, end }: BlockRange): string {
  if (start >= end) throw new Error("Expected a nonempty block range");
  const lineStart = start === 0 ? 0 : source.lastIndexOf("\n", start - 1) + 1;
  const lineEnd = source.indexOf("\n", end - 1);
  return blockMarkdown(
    source.slice(lineStart, lineEnd < 0 ? source.length : lineEnd),
  ).replace(/^[ \t]+$/, "");
}

function blockMarkdown(source: string): string {
  // Treat trailing blank lines as separators, including in an unclosed fence.
  return source.replace(/^(?:[ \t]*\n)+/, "").replace(/(?:\n[ \t]*)+$/, "");
}

function anchored(value: string, slice: string): boolean {
  // Incremark's parse() substitutes these characters one-for-one. Marked
  // can also fold trailing whitespace into raw without extending text.
  return slice.replace(/[\u00a0\u200b\u202f]/g, " ").startsWith(value);
}

export function rootProvenance({
  originals,
  ranges,
  source,
  assembly,
  transformBlockSource,
}: {
  originals: RootContent[];
  ranges: ReadonlyMap<RootContent, BlockRange>;
  source: string;
  assembly?: Assembly;
  transformBlockSource?: (source: string) => string;
}) {
  const sources = new Map<RootContent, string>();
  const suppressed = new Set<RootContent>();
  if (!ranges.size) return { sources, suppressed };

  const originalRanges = originals.map((node) => ranges.get(node));
  function annotateBlock(node: RootContent, index: number) {
    const range = originalRanges[index];
    if (range) {
      const blockSource = source.slice(range.start, range.end);
      sources.set(
        node,
        blockMarkdown(transformBlockSource?.(blockSource) ?? blockSource),
      );
    }
  }

  const children = assembly?.children ?? originals;
  const coverage = assembly?.coverage;
  const placeholderIndices = assembly?.placeholderIndices;
  if (!coverage || !placeholderIndices) {
    children.forEach(annotateBlock);
    return { sources, suppressed };
  }

  const unanchored = [0];
  for (const [i, node] of originals.entries()) {
    const range = originalRanges[i];
    const invalid =
      node.type === "html" &&
      (!range || !anchored(node.value, source.slice(range.start, range.end)));
    unanchored.push(unanchored[i]! + Number(invalid));
  }

  for (const [node, index] of placeholderIndices) annotateBlock(node, index);
  const regions = children.flatMap((node, i) => {
    const extent = coverage[i];
    if (!extent) return [];
    const { start, end } = extent;
    if (unanchored[start.index] !== unanchored[end.index + 1]) return [];
    const first = originalRanges[start.index];
    const last = originalRanges[end.index];
    if (!first || !last) return [];
    const from = first.start + (start.htmlOffset ?? 0);
    const to =
      end.htmlOffset === undefined ? last.end : last.start + end.htmlOffset;
    return from < to ? [{ node, start: from, end: to }] : [];
  });
  regions.sort((a, b) => a.start - b.start);

  for (let i = 0; i < regions.length; ) {
    const region = regions[i]!;
    let end = region.end;
    let next = i + 1;
    while (next < regions.length && regions[next]!.start < end) {
      end = Math.max(end, regions[next]!.end);
      next++;
    }
    if (next === i + 1) {
      if (!placeholderIndices.has(region.node)) {
        sources.set(region.node, source.slice(region.start, region.end));
      }
    } else {
      for (let j = i; j < next; j++) {
        const { node } = regions[j]!;
        sources.delete(node);
        suppressed.add(node);
      }
    }
    i = next;
  }
  return { sources, suppressed };
}
