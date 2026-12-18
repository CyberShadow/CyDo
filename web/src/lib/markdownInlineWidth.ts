import type { MarkdownMode } from "./markdownParser";

// Reference definitions are metadata, except inside fenced code.
export const referenceDefinition =
  /^ {0,3}\[((?!\^)(?:\\.|[^\]\\])+)]\s*:[ \t]*\S/;
const fenceDelimiter = /^\s*(`{3,}|~{3,})/;

function referenceLabel(label: string): string {
  return label.trim().toLowerCase().replace(/\s+/g, " ");
}

export function markdownReferences(text: string): ReadonlySet<string> {
  const labels = new Set<string>();
  let fence: string | undefined;
  for (const [line] of text.matchAll(/[^\n]+/g)) {
    const delimiter = fenceDelimiter.exec(line)?.[1];
    if (fence) {
      if (delimiter?.startsWith(fence) && /^(?:`+|~+)$/.test(line.trim()))
        fence = undefined;
    } else if (delimiter) {
      fence = delimiter;
    } else {
      const match = referenceDefinition.exec(line);
      if (match) labels.add(referenceLabel(match[1]!));
    }
  }
  return labels;
}

const inlineToken = /[\\`[*_~<!]|(?:https?:\/\/|www\.)[^\s<>]+/g;
const punctuation = /^[!-/:-@[-`{-~]$/;
const htmlTag = /<\/?[a-z][\w:-]*(?:\s+(?:"[^"]*"|'[^']*'|[^"'<>])*)?\s*\/?>/iy;
const angleLink = /<(?:[a-z][\w+.-]*:[^<>\s]+|[^<>\s@]+@[^<>\s@]+)>/iy;
const linkTitle =
  /[ \t]+(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\((?:\\.|[^()\\])*\))[ \t]*\)/y;

function bracketEnd(text: string, start: number): number {
  let depth = 1;
  for (let i = start + 1; i < text.length; i++) {
    if (text[i] === "\\") i++;
    else if (text[i] === "[") depth++;
    else if (text[i] === "]" && --depth === 0) return i;
  }
  return -1;
}

function destinationEnd(text: string, start: number): number {
  let depth = 0;
  let i = start + 1;
  while (text[i] === " " || text[i] === "\t") i++;
  if (text[i] === "<") {
    const end = text.indexOf(">", i + 1);
    if (end < 0) return -1;
    i = end + 1;
  }
  for (; i < text.length; i++) {
    const char = text[i]!;
    if (char === "\\") i++;
    else if (char === "(") depth++;
    else if (char === ")") {
      if (depth === 0) return i + 1;
      depth--;
    } else if (/\s/.test(char)) {
      if (depth !== 0) return -1;
      linkTitle.lastIndex = i;
      const title = linkTitle.exec(text);
      if (title) return linkTitle.lastIndex;
      while (text[i] === " " || text[i] === "\t") i++;
      return text[i] === ")" ? i + 1 : -1;
    }
  }
  return -1;
}

// This estimates inline width. It recognizes presentation delimiters on a
// source line without constructing an AST or resolving link destinations.
export function markdownInlineMetrics(
  text: string,
  mode: MarkdownMode,
  references: () => ReadonlySet<string>,
  charWidth: number,
  fontSize: number,
): { chars: number; breaks: number } {
  // controls.css uses a 0.9em monospace face and 5px padding on each side.
  // The monospace glyph advance is approximately 0.602em.
  const mono = 0.602 * fontSize;
  let extraWidth = 0;
  let breaks = 0;

  function measureMono(
    body: string,
    width: number,
    padding: number,
    code: boolean,
  ) {
    const collapsed = body.replace(/\s+/g, " ").length;
    // Document inline code preserves spaces via white-space: pre-wrap.
    const length = mode === "document" && code ? body.length : collapsed;
    extraWidth += length * width - collapsed * charWidth + padding;
  }

  function visible(source: string): string {
    let result = "";
    let start = 0;
    while (start < source.length) {
      inlineToken.lastIndex = start;
      const token = inlineToken.exec(source);
      if (!token) return result + source.slice(start);
      const i = token.index;
      const char = token[0];
      result += source.slice(start, i);
      start = i + char.length;
      if (char === "\\" && punctuation.test(source[start] ?? "")) {
        result += source[start++]!;
        continue;
      }
      if (char === "<") {
        if (source.startsWith("<!--", i)) {
          const end = source.indexOf("-->", i + 4);
          if (end >= 0) {
            start = end + 3;
            if (mode === "chat") result += source.slice(i, start);
            continue;
          }
        }
        angleLink.lastIndex = htmlTag.lastIndex = i;
        const link = angleLink.exec(source);
        const tag = link ? undefined : htmlTag.exec(source);
        if (link || tag) {
          start = link ? angleLink.lastIndex : htmlTag.lastIndex;
          if (link) result += link[0].slice(1, -1);
          else if (mode === "chat") result += tag![0];
          else {
            const markup = tag![0];
            if (/^<br(?:[\s/>])/i.test(markup)) breaks++;
            const inlineMono = /^<(kbd|samp|code)(?:[\s>])/i
              .exec(markup)?.[1]
              ?.toLowerCase();
            if (inlineMono) {
              const endTag = `</${inlineMono}>`;
              const end = source.toLowerCase().indexOf(endTag, start);
              const body = end < 0 ? "" : source.slice(start, end);
              if (end >= 0 && !body.includes("<")) {
                const code = inlineMono === "code";
                const padding = code
                  ? 10
                  : inlineMono === "kbd"
                    ? 0.4 * fontSize + 2
                    : 0;
                measureMono(body, code ? 0.9 * mono : mono, padding, code);
                result += body;
                start = end + endTag.length;
              }
            }
          }
          continue;
        }
      }
      if (char === "[" || (char === "!" && source[start] === "[")) {
        const image = char === "!";
        const opening = image ? i + 1 : i;
        const close = bracketEnd(source, opening);
        if (close >= 0) {
          const label = source.slice(opening + 1, close);
          const suffix = close + 1;
          let end = -1;
          if (source[suffix] === "(") {
            end = destinationEnd(source, suffix);
          } else {
            const ref =
              source[suffix] === "[" ? bracketEnd(source, suffix) : -1;
            const key =
              ref < 0 ? label : source.slice(suffix + 1, ref) || label;
            if (references().has(referenceLabel(key)))
              end = (ref < 0 ? close : ref) + 1;
          }
          if (end >= 0) {
            result += image ? label : visible(label);
            start = end;
            continue;
          }
        }
      }
      if (char === "`" || char === "*" || char === "_" || char === "~") {
        while (source[start] === char) start++;
        const marker = source.slice(i, start);
        const code = char === "`";
        const wordUnderscore =
          char === "_" &&
          /\w/.test(source[i - 1] ?? "") &&
          /\w/.test(source[start] ?? "");
        if (
          code ||
          (!wordUnderscore &&
            (char === "~" ? marker.length <= 2 : marker.length <= 3) &&
            /\S/.test(source[start] ?? ""))
        ) {
          let close = source.indexOf(marker, start);
          while (
            close >= 0 &&
            (source[close - 1] === char ||
              source[close + marker.length] === char ||
              (!code &&
                (/\s/.test(source[close - 1] ?? "") ||
                  source[close - 1] === "\\")))
          )
            close = source.indexOf(marker, close + 1);
          if (close >= 0) {
            const body = source.slice(start, close);
            if (code) {
              const displayed =
                /^ .* $/.test(body) && /\S/.test(body)
                  ? body.slice(1, -1)
                  : body;
              measureMono(displayed, 0.9 * mono, 10, true);
              result += displayed;
            } else {
              result += visible(body);
            }
            start = close + marker.length;
            continue;
          }
        }
        result += marker;
        continue;
      }
      result += char;
    }
    return result;
  }

  const chars = visible(text).replace(/\s+/g, " ").length;
  return { chars: chars + extraWidth / charWidth, breaks };
}
