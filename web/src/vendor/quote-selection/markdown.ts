// Vendored from https://github.com/github/quote-selection (MIT license)
// CyDo extensions: preserve annotated source, split prose around verbatim
// regions, and serialize inline HTML in fallback quotes.

import {
  encodeHtmlElement,
  encodeImageMarkdown,
  imageQuoteExtraAttributes,
  encodeMarkdownDestination,
  encodeMarkdownText,
  encodeMarkdownTitle,
} from "../../lib/markdownSerialization";

function quoteDestination(el: HTMLElement): string | null {
  // Markdown provides its authored destination. Other DOM producers only
  // have a destination attribute, which already contains the authored value.
  return (
    el.getAttribute("data-markdown-destination") ??
    el.getAttribute(el instanceof HTMLImageElement ? "src" : "href")
  );
}

// Skip processing links that only link to the src of image within.
function skipNode(node: Node): boolean {
  if (node instanceof HTMLAnchorElement && node.childNodes.length === 1) {
    const first = node.childNodes[0];
    if (first instanceof HTMLImageElement) {
      const image = quoteDestination(first);
      const link = quoteDestination(node);
      if (image === null || link === null) return false;
      try {
        return (
          new URL(image, node.baseURI).href === new URL(link, node.baseURI).href
        );
      } catch (error) {
        if (!(error instanceof TypeError)) throw error;
      }
    }
  }
  return false;
}

function hasContent(node: Node): boolean {
  return node.nodeName === "IMG" || node.firstChild != null;
}

function isCheckbox(node: Node): boolean {
  return (
    node.nodeName === "INPUT" &&
    node instanceof HTMLInputElement &&
    node.type === "checkbox"
  );
}

const listNumberAttribute = "data-quote-list-number";
const escapedListMarkerAttribute = "data-quote-escaped-list-marker";
const continuedItemAttribute = "data-quote-continued";

function listItemMarker(li: Element): string {
  const list = li.parentElement;
  if (!(list instanceof HTMLOListElement)) return "* ";
  const number =
    li.getAttribute(listNumberAttribute) ??
    list.start + Array.from(list.children).indexOf(li);
  const period = list.hasAttribute(escapedListMarkerAttribute) ? "\\." : ".";
  return `${number}${period} `;
}

function nestedListExclusive(li: Element): boolean {
  const first = li.childNodes[0];
  const second = li.childNodes[1];
  if (first && li.childNodes.length < 3) {
    return (
      (first.nodeName === "OL" || first.nodeName === "UL") &&
      (!second ||
        (second.nodeType === Node.TEXT_NODE &&
          !(second.textContent || "").trim()))
    );
  }

  return false;
}

type Filters = {
  [key: string]: (el: HTMLElement) => string | HTMLElement;
};

const filters: Filters = {
  INPUT(el) {
    const marker = el instanceof HTMLInputElement && el.checked ? "[x]" : "[ ]";
    const next = el.nextSibling;
    return next instanceof Text && next.data.startsWith(" ")
      ? marker
      : marker + " ";
  },
  CODE(el) {
    const text = el.textContent || "";

    if (el.parentNode && el.parentNode.nodeName === "PRE") {
      el.textContent = `\`\`\`\n${text.replace(/\n+$/, "")}\n\`\`\`\n\n`;
      return el;
    }
    if (text.indexOf("`") >= 0) {
      return `\`\` ${text} \`\``;
    }
    return `\`${text}\``;
  },
  P(el) {
    const pElement = document.createElement("p");
    const text = el.textContent || "";
    pElement.textContent = text;
    return pElement;
  },
  STRONG(el) {
    return `**${el.textContent || ""}**`;
  },
  EM(el) {
    return `_${el.textContent || ""}_`;
  },
  DEL(el) {
    return `~${el.textContent || ""}~`;
  },
  BLOCKQUOTE(el) {
    const text = (el.textContent || "").trim().replace(/^/gm, "> ");
    const pre = document.createElement("pre");
    pre.textContent = `${text}\n\n`;
    return pre;
  },
  A(el) {
    const text = el.textContent || "";
    const href = quoteDestination(el);

    const title = el.getAttribute("title");
    if (!href || (text === href && /^https?:/.test(href) && title === null))
      return text;
    return `[${text}](${encodeMarkdownDestination(href)}${encodeMarkdownTitle(title)})`;
  },
  IMG(el) {
    const src = quoteDestination(el);
    if (!src) throw new Error();

    return encodeImageMarkdown(
      src,
      el.getAttribute("alt"),
      el.getAttribute("title"),
      Object.fromEntries(
        imageQuoteExtraAttributes.map((name) => [name, el.getAttribute(name)]),
      ),
    );
  },
  LI(el) {
    const continuation = el.getAttribute(continuedItemAttribute);
    const bullet =
      continuation ?? (nestedListExclusive(el) ? "" : listItemMarker(el));
    const indent = bullet.replace(/\S/g, " ");
    const content = el.textContent;
    const trimmed =
      continuation === null ? content.trim() : trimBlankLines(content);
    const text = trimmed.replace(/^/gm, indent);
    const pre = document.createElement("pre");
    pre.textContent = text.replace(indent, bullet);
    return pre;
  },
  OL(el) {
    const li = document.createElement("li");
    li.appendChild(document.createElement("br"));
    el.append(li);
    return el;
  },
  H1(el) {
    const level = parseInt(el.nodeName.slice(1));
    el.prepend(`${Array(level + 1).join("#")} `);
    return el;
  },
  UL(el) {
    return el;
  },
};
filters.UL = filters.OL!;
for (let level = 2; level <= 6; ++level) {
  filters[`H${level}`] = filters.H1!;
}

const htmlAttribute = "data-markdown-html";
const sourceAttribute = "data-markdown";
const definitionAttribute = "data-markdown-definition";
const partAttribute = "data-markdown-part";

// File previews sit between paragraph segments. The last segment must
// survive cloning with its annotation before the head can stand for all.
function completeParagraphParts(head: Element): Element[] {
  const parts: Element[] = [];
  for (let el = head.nextElementSibling; el; el = el.nextElementSibling) {
    if (el.getAttribute(sourceAttribute) === "") continue;
    const part = el.getAttribute(partAttribute);
    if (part !== "middle" && part !== "last") break;
    parts.push(el);
    if (part === "last") return parts;
  }
  return [];
}

// Legacy filters flatten ancestors to text and prefix their lines. Carry
// each source line through them as one private code point.
function replaceMarkdownSource(root: DocumentFragment): Map<string, string[]> {
  const occupied = new Set(new XMLSerializer().serializeToString(root));
  const sources = new Map<string, string[]>();
  let code = 0xe000;
  for (const el of root.querySelectorAll<HTMLElement>(`[${sourceAttribute}]`)) {
    if (!root.contains(el)) continue; // An outer annotation already won.
    if (el.getAttribute(partAttribute) === "head") {
      const parts = completeParagraphParts(el);
      if (parts.length === 0) continue;
      parts.forEach((part) => part.remove());
    }
    const source = el.getAttribute(sourceAttribute)!;
    if (!source) {
      el.remove();
      continue;
    }

    let marker: string;
    do {
      if (code === 0xf900) code = 0xf0000;
      if (code === 0xffffe) code = 0x100000;
      if (code > 0x10fffd) throw new Error("No private code point is free");
      marker = String.fromCodePoint(code++);
    } while (occupied.has(marker));

    const lines = source.split("\n");
    sources.set(marker, lines);
    const text = lines.map(() => marker).join("\n");
    if (el.tagName === "SPAN") {
      el.replaceWith(text);
    } else {
      const block = document.createElement("p");
      block.textContent = text;
      el.replaceWith(block);
    }
  }
  return sources;
}

// Each source run lies in one text node: filters flatten a whole subtree.
function restoreMarkdownSource(
  root: DocumentFragment,
  sources: Map<string, string[]>,
): void {
  if (sources.size === 0) return;
  const markers = new RegExp(`[${[...sources.keys()].join("")}]`, "u");
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  const texts: Text[] = [];
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    texts.push(node as Text);
  }
  for (const text of texts) {
    const nodes: (string | Node)[] = [];
    let rest = text.data;
    for (let match = markers.exec(rest); match; match = markers.exec(rest)) {
      const marker = match[0];
      const lines = sources.get(marker);
      if (!lines) throw new Error("A quote source was split");
      sources.delete(marker);
      const end = rest.lastIndexOf(marker) + marker.length;
      const separators = rest.slice(match.index, end).split(marker);
      if (separators.length !== lines.length + 1) {
        throw new Error("A quote source lost its line structure");
      }
      const span = document.createElement("span");
      span.style.whiteSpace = "pre-wrap";
      span.textContent = lines.map((line, i) => separators[i] + line).join("");
      nodes.push(rest.slice(0, match.index), span);
      rest = rest.slice(end);
    }
    if (nodes.length > 0) text.replaceWith(...nodes, rest);
  }
  if (sources.size > 0) throw new Error("A quote source was dropped");
}

// A browser selection of all the visible text of an element usually ends
// inside text nodes. Extend coincident edges so cloneContents includes the
// annotation even when both selection endpoints are inside that element.
// Excluded renderer UI and task checkboxes do not block a text edge.
function markdownAncestorsAtEdge(
  node: Node,
  offset: number,
  start: boolean,
): HTMLElement[] {
  const length =
    node instanceof CharacterData ? node.length : node.childNodes.length;
  if (offset !== (start ? 0 : length)) return [];

  const ancestors: HTMLElement[] = [];
  for (
    let current: Node | null = node;
    current?.parentNode;
    current = current.parentNode
  ) {
    if (
      current instanceof HTMLElement &&
      (current.hasAttribute(sourceAttribute) ||
        current.hasAttribute(partAttribute))
    ) {
      ancestors.push(current);
    }
    let sibling = start ? current.previousSibling : current.nextSibling;
    while (
      (sibling instanceof Element &&
        (sibling.getAttribute(sourceAttribute) === "" ||
          isCheckbox(sibling))) ||
      (start &&
        sibling instanceof Text &&
        sibling.data === " " &&
        sibling.previousSibling !== null &&
        isCheckbox(sibling.previousSibling))
    ) {
      sibling = start ? sibling.previousSibling : sibling.nextSibling;
    }
    if (sibling) break;
  }
  return ancestors.reverse();
}

function includeMarkdownAncestors(range: Range): void {
  const { startContainer, startOffset, endContainer, endOffset } = range;
  const starts = markdownAncestorsAtEdge(startContainer, startOffset, true);
  const ends = markdownAncestorsAtEdge(endContainer, endOffset, false);
  const first = starts.find(
    (el) => !el.contains(endContainer) || ends.includes(el),
  );
  const last = ends.find(
    (el) => !el.contains(startContainer) || starts.includes(el),
  );
  if (first) range.setStartBefore(first);
  if (last) range.setEndAfter(last);
}

// cloneContents copies attributes even on the ancestors it only partly
// selected. Follow the original and cloned boundary paths to clear those.
function partialCloneAncestors(
  range: Range,
  clone: DocumentFragment,
  start: boolean,
): Element[] {
  const common = range.commonAncestorContainer;
  let node: Node | null = start ? range.startContainer : range.endContainer;
  const path: Node[] = [];
  while (node && node !== common) {
    path.push(node);
    node = node.parentNode;
  }
  const ancestors: Element[] = [];
  let copy: Node = clone;
  for (const original of path.reverse()) {
    copy = (start ? copy.firstChild : copy.lastChild)!;
    if (
      original instanceof Element &&
      (original.hasAttribute(sourceAttribute) ||
        original.hasAttribute(partAttribute)) &&
      copy instanceof Element
    ) {
      ancestors.push(copy);
    }
  }
  return ancestors;
}

function collectDefinitions(root: DocumentFragment): Map<string, string> {
  const definitions = new Map<string, string>();
  for (const el of root.querySelectorAll(`[${definitionAttribute}]`)) {
    if (el.closest(`[${sourceAttribute}=""]`)) continue;
    const [key, source] = JSON.parse(el.getAttribute(definitionAttribute)!) as [
      string,
      string,
    ];
    if (!definitions.has(key)) definitions.set(key, source);
  }
  return definitions;
}

export function insertMarkdownSyntax(root: DocumentFragment): void {
  convertMarkdownSyntax(root, collectDefinitions(root));
}

function convertMarkdownSyntax(
  root: DocumentFragment,
  definitions?: ReadonlyMap<string, string>,
): void {
  const sources = replaceMarkdownSource(root);
  root.normalize();
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const text = node as Text;
    if (!text.parentElement?.closest("code, pre")) {
      text.data = encodeMarkdownText(text.data);
    }
  }
  const nodeIterator = document.createNodeIterator(
    root,
    NodeFilter.SHOW_ELEMENT,
    {
      acceptNode(node: Node) {
        if (
          node instanceof HTMLElement &&
          (node.nodeName in filters
            ? !skipNode(node) && (hasContent(node) || isCheckbox(node))
            : node.hasAttribute(htmlAttribute))
        ) {
          return NodeFilter.FILTER_ACCEPT;
        }

        return NodeFilter.FILTER_SKIP;
      },
    },
  );
  const results: HTMLElement[] = [];
  let node = nodeIterator.nextNode();

  while (node) {
    if (node instanceof HTMLElement) {
      results.push(node);
    }
    node = nodeIterator.nextNode();
  }

  // process deepest matches first
  results.reverse();

  for (const el of results) {
    const filter = filters[el.nodeName];
    el.replaceWith(
      filter
        ? filter(el)
        : encodeHtmlElement(
            el.localName,
            Array.from(el.attributes)
              .filter(({ name }) => !name.startsWith("data-"))
              .map(({ name, value }) => [name, value] as const),
            el.textContent,
          ),
    );
  }

  restoreMarkdownSource(root, sources);
  if (definitions?.size) {
    const block = document.createElement("span");
    block.style.whiteSpace = "pre-wrap";
    block.textContent = "\n\n" + [...definitions.values()].join("\n");
    root.append(block);
  }
}

const verbatimAttribute = "data-markdown-verbatim";
const citationAttribute = "data-markdown-citation";
const pathAttribute = "data-markdown-path";
const oldLineAttribute = "data-markdown-old-line";
const newLineAttribute = "data-markdown-new-line";

function selectsCode(range: Range, code: Element): boolean {
  if (!range.intersectsNode(code)) return false;

  const intersection = document.createRange();
  intersection.selectNodeContents(code);
  if (range.compareBoundaryPoints(Range.START_TO_START, intersection) > 0) {
    intersection.setStart(range.startContainer, range.startOffset);
  }
  if (range.compareBoundaryPoints(Range.END_TO_END, intersection) < 0) {
    intersection.setEnd(range.endContainer, range.endOffset);
  }
  return intersection.toString() !== "";
}

function formatLineRuns(lines: Set<number>): string {
  const sorted = [...lines].sort((a, b) => a - b);
  const runs: string[] = [];
  for (let index = 0; index < sorted.length; index++) {
    const first = sorted[index]!;
    let last = first;
    while (sorted[index + 1] === last + 1) last = sorted[++index]!;
    runs.push(first === last ? String(first) : `${first}-${last}`);
  }
  return runs.join(",");
}

function diffCitation(region: Element, range: Range): string | undefined {
  const diff = region.closest(`[${pathAttribute}]`);
  if (!diff) return undefined;

  const oldLines = new Set<number>();
  const newLines = new Set<number>();
  for (const code of diff.querySelectorAll(
    `[${oldLineAttribute}], [${newLineAttribute}]`,
  )) {
    if (!selectsCode(range, code)) continue;
    const newLine = code.getAttribute(newLineAttribute);
    if (newLine !== null) newLines.add(Number(newLine));
    else oldLines.add(Number(code.getAttribute(oldLineAttribute)!));
  }

  let citation = `In ${diff.getAttribute(pathAttribute)!}`;
  if (newLines.size) citation += `:${formatLineRuns(newLines)}`;
  else if (oldLines.size) citation += `:${formatLineRuns(oldLines)} (old)`;

  const commit = diff
    .closest("[data-markdown-commit]")
    ?.getAttribute("data-markdown-commit");
  if (commit !== undefined) citation += ` from commit ${commit}`;
  return citation + ":";
}

interface VerbatimRegionLayout {
  root: Element;
  display: string;
  whiteSpace: string;
}

function markVerbatim(
  clone: HTMLElement,
  layout: VerbatimRegionLayout,
  range: Range,
): void {
  clone.setAttribute(verbatimAttribute, "");
  clone.style.display = layout.display;
  clone.style.whiteSpace = layout.whiteSpace;
  const citation = diffCitation(layout.root, range);
  if (citation !== undefined) clone.setAttribute(citationAttribute, citation);
}

function preservesNewlines(whiteSpace: string): boolean {
  return ["pre", "pre-wrap", "pre-line", "break-spaces"].includes(whiteSpace);
}

function verbatimRegionFinder() {
  const validSubtrees = new Map<Element, boolean>();
  const styles = new Map<Element, CSSStyleDeclaration>();
  function styleOf(element: Element): CSSStyleDeclaration {
    const cached = styles.get(element);
    if (cached) return cached;
    const style = getComputedStyle(element);
    styles.set(element, style);
    return style;
  }

  function isVerbatimSubtree(element: Element): boolean {
    const cached = validSubtrees.get(element);
    if (cached !== undefined) return cached;
    const valid =
      styleOf(element).whiteSpace !== "normal" &&
      Array.from(element.children).every(
        (child) =>
          !child.hasAttribute(pathAttribute) && isVerbatimSubtree(child),
      );
    validSubtrees.set(element, valid);
    return valid;
  }

  return (element: Element): VerbatimRegionLayout | undefined => {
    const { display, whiteSpace } = styleOf(element);
    let root: Element | undefined;
    for (
      let node: Element | null = element;
      node &&
      preservesNewlines(styleOf(node).whiteSpace) &&
      isVerbatimSubtree(node);
      node = node.parentElement
    ) {
      if (styleOf(node).display !== "inline") root = node;
    }
    if (root) return { root, display, whiteSpace };
  };
}

function annotateFragment(
  range: Range,
  fragment: DocumentFragment,
  findVerbatimRegion: ReturnType<typeof verbatimRegionFinder>,
  escapedList: Element | undefined,
): void {
  const live = document.createTreeWalker(
    range.commonAncestorContainer,
    NodeFilter.SHOW_ALL,
    {
      acceptNode: (node) =>
        range.intersectsNode(node)
          ? NodeFilter.FILTER_ACCEPT
          : NodeFilter.FILTER_REJECT,
    },
  );
  const clones = document.createTreeWalker(fragment, NodeFilter.SHOW_ALL);
  const listNumbers = new Map<Element, number>();
  let regionOrAnnotation: Element | undefined;
  for (let node = live.nextNode(); node; node = live.nextNode()) {
    const clone = clones.nextNode();
    if (!clone) throw new Error("The quote clone diverged from the selection");
    if (!(node instanceof Element)) continue;
    const element = clone as HTMLElement;
    if (node === escapedList && !element.previousSibling)
      element.setAttribute(escapedListMarkerAttribute, "");
    // Each copied item keeps its live number through cuts and shell removal.
    if (node instanceof HTMLOListElement) {
      for (const [index, item] of Array.from(node.children).entries())
        listNumbers.set(item, node.start + index);
    }
    const number = listNumbers.get(node);
    if (number !== undefined)
      element.setAttribute(listNumberAttribute, String(number));
    if (regionOrAnnotation?.contains(node)) continue;
    if (element.hasAttribute(sourceAttribute)) {
      regionOrAnnotation = node;
      continue;
    }
    const region = findVerbatimRegion(node);
    if (region?.root === node) {
      markVerbatim(element, region, range);
      regionOrAnnotation = node;
    }
  }
  if (clones.nextNode())
    throw new Error("The quote clone diverged from the selection");
}

export function extractFragment(
  selectionRange: Range,
  selector: string,
): DocumentFragment {
  // Firefox can clone an incomplete fragment from a range copied with
  // cloneRange() after Selection.setBaseAndExtent().
  const range = document.createRange();
  range.setStart(selectionRange.startContainer, selectionRange.startOffset);
  range.setEnd(selectionRange.endContainer, selectionRange.endOffset);
  includeMarkdownAncestors(range);
  const startNode = range.startContainer;
  if (
    !startNode ||
    !startNode.parentNode ||
    !(startNode.parentNode instanceof Element)
  ) {
    throw new Error("the range must start within an Element");
  }
  const parent = startNode.parentNode;
  const li = parent.closest("li");
  const originalList = li?.parentElement;
  const startingNumber =
    li && originalList instanceof HTMLOListElement
      ? originalList.start + Array.from(originalList.children).indexOf(li)
      : undefined;
  // The legacy escape depends on the starting item's number, including start.
  const escapedList =
    startingNumber !== undefined && startingNumber > 1
      ? originalList!
      : undefined;

  let fragment = range.cloneContents();
  const partialAncestors = new Set([
    ...partialCloneAncestors(range, fragment, true),
    ...partialCloneAncestors(range, fragment, false),
  ]);
  for (const ancestor of partialAncestors) {
    ancestor.removeAttribute(sourceAttribute);
    ancestor.removeAttribute(partAttribute);
    ancestor.removeAttribute(definitionAttribute);
  }

  const common = range.commonAncestorContainer;
  const commonElement =
    common instanceof Element ? common : common.parentElement!;
  const findVerbatimRegion = verbatimRegionFinder();
  const verbatim = findVerbatimRegion(commonElement);
  // A range within one text node cannot contain a mixed region.
  if (!verbatim && common instanceof Element)
    annotateFragment(range, fragment, findVerbatimRegion, escapedList);

  for (const ancestor of partialAncestors) {
    // Keep a partial draggable label's content in the quote without the
    // interactive wrapper that Chromium treats as a separate flex line.
    if (ancestor.getAttribute("draggable") === "true")
      ancestor.replaceWith(...ancestor.childNodes);
  }
  if (selector) {
    const contentElement = fragment.querySelector(selector);
    if (contentElement) {
      fragment = document.createDocumentFragment();
      fragment.appendChild(contentElement);
    }
  }

  if (verbatim) {
    const region = commonElement.cloneNode(false) as HTMLElement;
    markVerbatim(region, verbatim, range);
    region.appendChild(fragment);
    fragment.appendChild(region);
    return fragment;
  }

  if (li && originalList && !fragment.querySelector("li")) {
    const item = document.createElement("li");
    const list = document.createElement(originalList.nodeName);
    if (startingNumber !== undefined)
      (list as HTMLOListElement).start = startingNumber;
    if (escapedList) list.setAttribute(escapedListMarkerAttribute, "");
    item.appendChild(fragment);
    list.appendChild(item);
    fragment.appendChild(list);
  }
  return fragment;
}

function trimBlankLines(text: string): string {
  return text.replace(/^(?:[^\S\n]*\n)+/, "").trimEnd();
}

type QuotePiece = { text: string; citation?: string };

function hasSelectedContent(root: Node): boolean {
  const walker = document.createTreeWalker(
    root,
    NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT,
    {
      acceptNode(node) {
        if (node instanceof Element) {
          const source = node.getAttribute(sourceAttribute);
          if (source === "") return NodeFilter.FILTER_REJECT;
          if (source || node.tagName === "IMG" || isCheckbox(node))
            return NodeFilter.FILTER_ACCEPT;
        }
        if (node instanceof Text && node.data.trim())
          return NodeFilter.FILTER_ACCEPT;
        return NodeFilter.FILTER_SKIP;
      },
    },
  );
  return walker.nextNode() !== null;
}

function regionAncestors(region?: Element): Element[] {
  const ancestors: Element[] = [];
  for (let node = region?.parentElement; node; node = node.parentElement)
    ancestors.push(node);
  return ancestors.reverse();
}

function cloneProse(
  fragment: DocumentFragment,
  before?: Element,
  after?: Element,
): DocumentFragment {
  const range = document.createRange();
  range.selectNodeContents(fragment);
  if (before) range.setStartAfter(before);
  if (after) range.setEndBefore(after);

  const startShells = regionAncestors(before);
  const endShells = regionAncestors(after);
  const continuedItems = startShells.filter((node) => node.tagName === "LI");
  for (const item of continuedItems) {
    item.setAttribute(
      continuedItemAttribute,
      listItemMarker(item).replace(/\S/g, " "),
    );
  }

  const prose = range.cloneContents();
  // cloneContents leaves out the shared ancestors. Restore their filter context.
  for (
    let node = range.commonAncestorContainer;
    node !== fragment;
    node = node.parentNode!
  ) {
    const wrapper = node.cloneNode(false) as Element;
    wrapper.append(prose);
    prose.append(wrapper);
  }
  for (const item of continuedItems)
    item.removeAttribute(continuedItemAttribute);

  const shells = new Set<Element>();
  let startCopy: Node = prose;
  for (const _original of startShells) {
    const copy = startCopy.firstChild as Element;
    shells.add(copy);
    startCopy = copy;
  }
  let endCopy: Node = prose;
  for (const _original of endShells) {
    const copy = endCopy.lastChild as Element;
    shells.add(copy);
    endCopy = copy;
  }
  // Leave the shell childless so the Markdown filters skip it.
  for (const shell of shells) {
    if (!hasSelectedContent(shell)) shell.replaceChildren();
  }
  return prose;
}

export function* quotePieces(
  fragment: DocumentFragment,
  render: (node: Node) => string,
): Iterable<QuotePiece> {
  const definitions = collectDefinitions(fragment);
  const regions: { boundary: Element; piece: QuotePiece }[] = [];
  for (const boundary of fragment.querySelectorAll(`[${verbatimAttribute}]`)) {
    // Measure a clone so the boundary stays attached until the cuts are made.
    const region = boundary.cloneNode(true) as Element;
    for (const annotation of region.querySelectorAll(`[${sourceAttribute}]`)) {
      if (region.contains(annotation))
        annotation.replaceWith(annotation.getAttribute(sourceAttribute)!);
    }
    const text = trimBlankLines(render(region));
    if (text) {
      regions.push({
        boundary,
        piece: {
          text,
          citation: boundary.getAttribute(citationAttribute) ?? undefined,
        },
      });
    } else {
      let shell = boundary.parentElement;
      boundary.remove();
      while (shell && !hasSelectedContent(shell)) {
        const parent = shell.parentElement;
        shell.remove();
        shell = parent;
      }
    }
  }

  for (let index = 0; index <= regions.length; index++) {
    const region = regions[index];
    const segment = regions.length
      ? cloneProse(fragment, regions[index - 1]?.boundary, region?.boundary)
      : fragment;
    convertMarkdownSyntax(
      segment,
      index === regions.length ? definitions : undefined,
    );
    const rendered = render(segment);
    const prose = index === 0 ? rendered.trim() : trimBlankLines(rendered);
    if (prose) yield { text: prose };
    if (region) yield region.piece;
  }
}
