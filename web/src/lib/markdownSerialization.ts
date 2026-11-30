import { decodeString } from "micromark-util-decode-string";

function encodeMarkdownEntities(value: string): string {
  return value.replaceAll("&", "&amp;").replaceAll("\u00a0", "&nbsp;");
}

export function encodeMarkdownText(value: string): string {
  return encodeMarkdownEntities(value)
    .replace(/[\\`*_~[\]<>|]/g, "\\$&")
    .replace(/^( {0,3})([#=+-])/gm, "$1\\$2")
    .replace(/^( {0,3}\d+)([.)])(?= )/gm, "$1\\$2");
}

export function encodeMarkdownDestination(value: string): string {
  const encoded = value
    .replace(
      /&(?:#(?:[0-9]{1,7}|x[0-9a-f]{1,6})|[0-9a-z]{1,31});/gi,
      (reference) =>
        decodeString(reference) === reference
          ? reference
          : "&amp;" + reference.slice(1),
    )
    .replaceAll("\u00a0", "&nbsp;")
    .replaceAll("\r", "&#13;")
    .replaceAll("\n", "&#10;");
  return /[\s()<>]/.test(encoded)
    ? "<" + encoded.replace(/[\\<>]/g, "\\$&") + ">"
    : encoded.replaceAll("\\", "\\\\");
}

export function encodeMarkdownDefinitionDestination(value: string): string {
  const encoded = encodeMarkdownEntities(value).replace(
    /[\\<>\s]/g,
    (character) => `&#${character.charCodeAt(0)};`,
  );
  return encoded || "<>";
}

export function encodeMarkdownTitle(value: string | null | undefined): string {
  if (value == null) return "";
  const encoded = encodeMarkdownEntities(value).replace(
    /[\\'"()\r\n]/g,
    (character) => `&#${character.charCodeAt(0)};`,
  );
  return ` "${encoded}"`;
}

export function encodeHtmlAttribute(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll('"', "&quot;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;");
}

export function encodeHtmlElement(
  tagName: string,
  attrs: Iterable<readonly [string, string]>,
  inner: string,
): string {
  let start = `<${tagName}`;
  for (const [name, value] of attrs) {
    start +=
      name === "open" || name === "reversed"
        ? ` ${name}`
        : ` ${name}="${encodeHtmlAttribute(value)}"`;
  }
  start += ">";
  return tagName === "br" || tagName === "wbr" || tagName === "img"
    ? start
    : `${start}${inner}</${tagName}>`;
}

export const imageQuoteExtraAttributes = [
  "align",
  "dir",
  "lang",
  "width",
  "height",
] as const;

export function encodeImageMarkdown(
  src: string,
  alt: string | null | undefined,
  title: string | null | undefined,
  attributes: Partial<
    Record<(typeof imageQuoteExtraAttributes)[number], string | null>
  > = {},
): string {
  const extra: [string, string][] = imageQuoteExtraAttributes.flatMap(
    (name) => {
      const value = attributes[name];
      return value == null ? [] : [[name, value]];
    },
  );
  if (!extra.length) {
    return `![${encodeMarkdownText(alt ?? "")}](${encodeMarkdownDestination(src)}${encodeMarkdownTitle(title)})`;
  }

  const attrs: [string, string][] = [["src", src]];
  if (alt != null) attrs.push(["alt", alt]);
  if (title != null) attrs.push(["title", title]);
  return encodeHtmlElement("img", [...attrs, ...extra], "");
}
