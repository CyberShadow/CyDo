// Vendored from https://github.com/github/quote-selection (MIT license)
// CyDo extensions: preserve annotated source and serialize inline HTML in fallback quotes.

import {
  encodeHtmlElement,
  encodeImageMarkdown,
  imageQuoteExtraAttributes,
  encodeMarkdownDestination,
  encodeMarkdownText,
  encodeMarkdownTitle,
} from "../../lib/markdownSerialization";

function indexInList(li: Element): number {
  const parent = li.parentNode;

  if (parent === null || !(parent instanceof HTMLElement)) throw new Error();

  let start = 0;
  if (parent instanceof HTMLOListElement && parent.start !== 1) {
    start = parent.start - 1;
  }

  const ref = parent.children;
  for (let i = 0; i < ref.length; ++i) {
    if (ref[i] === li) {
      return start + i;
    }
  }
  return start;
}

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

let listIndexOffset = 0;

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
    const list = el.parentNode;
    if (!list) throw new Error();

    let bullet = "";
    if (!nestedListExclusive(el)) {
      if (list.nodeName === "OL") {
        if (listIndexOffset > 0 && !list.previousSibling) {
          const num = indexInList(el) + listIndexOffset + 1;
          bullet = `${num}\\. `;
        } else {
          bullet = `${indexInList(el) + 1}. `;
        }
      } else {
        bullet = "* ";
      }
    }

    const indent = bullet.replace(/\S/g, " ");
    const text = (el.textContent || "").trim().replace(/^/gm, indent);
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

// Legacy filters flatten ancestors to text and prefix its lines. Carry each
// source through them as one private code point per source line, chosen
// absent from the fragment so no text join can form one. The filters still
// see the line breaks, so they add their prefixes between the lines.
function replaceMarkdownSource(root: DocumentFragment): Map<string, string[]> {
  const markup = new XMLSerializer().serializeToString(root);
  const occupied = new Set<string>();
  for (const character of markup) occupied.add(character);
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

export function insertMarkdownSyntax(root: DocumentFragment): void {
  const definitions = new Map<string, string>();
  for (const el of root.querySelectorAll(`[${definitionAttribute}]`)) {
    if (el.closest(`[${sourceAttribute}=""]`)) continue;
    const [key, source] = JSON.parse(el.getAttribute(definitionAttribute)!) as [
      string,
      string,
    ];
    if (!definitions.has(key)) definitions.set(key, source);
  }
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
  if (definitions.size > 0) {
    const block = document.createElement("span");
    block.style.whiteSpace = "pre-wrap";
    block.textContent = "\n\n" + [...definitions.values()].join("\n");
    root.append(block);
  }
}

export function extractFragment(
  range: Range,
  selector: string,
): DocumentFragment {
  range = range.cloneRange();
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

  let fragment = range.cloneContents();
  const partialAncestors = new Set([
    ...partialCloneAncestors(range, fragment, true),
    ...partialCloneAncestors(range, fragment, false),
  ]);
  for (const ancestor of partialAncestors) {
    ancestor.removeAttribute(sourceAttribute);
    ancestor.removeAttribute(partAttribute);
    ancestor.removeAttribute(definitionAttribute);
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

  listIndexOffset = 0;
  const li = parent.closest("li");
  const codeBlock = parent.closest("pre");
  if (codeBlock) {
    const pre = document.createElement("pre");
    pre.appendChild(fragment);
    fragment = document.createDocumentFragment();
    fragment.appendChild(pre);
  } else if (li && li.parentNode) {
    if (li.parentNode.nodeName === "OL") {
      listIndexOffset = indexInList(li);
    }
    if (!fragment.querySelector("li")) {
      const item = document.createElement("li");

      if (!li.parentNode) throw new Error();
      const list = document.createElement(li.parentNode.nodeName);

      item.appendChild(fragment);
      list.appendChild(item);
      fragment = document.createDocumentFragment();
      fragment.appendChild(list);
    }
  }

  return fragment;
}
