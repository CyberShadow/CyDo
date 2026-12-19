import { isHeicType } from "./imageSniff";
import { markdownBreaks, type MarkdownMode } from "./lib/markdownParser";
import {
  markdownInlineMetrics,
  markdownReferences,
  referenceDefinition,
} from "./lib/markdownInlineWidth";
import type { Block } from "./types";

export type TextStyle = {
  lineHeight: number;
  charWidth: number;
  inset: number;
  blankLine: number;
};

type MonoStyle = { lineHeight: number; chrome: number; cap?: number };
type HeightCap = number | "half-viewport";

export type Segment =
  | { kind: "fixed"; px: number }
  | ({ kind: "wrapped"; lines: readonly number[] } & TextStyle)
  | ({ kind: "pre-wrapped"; lines: readonly (readonly number[])[] } & TextStyle)
  | ({ kind: "mono"; lines: number } & MonoStyle)
  | { kind: "capped"; model: HeightModel; chrome: number; cap: HeightCap }
  | {
      kind: "label-and-chip";
      label: Segment;
      labelWidth: number;
      chipWidth: number;
      chipHeight: number;
      gap: number;
      inset: number;
    }
  | { kind: "image"; width: number; height: number }
  | {
      kind: "inline-flow";
      items: readonly { width: number; height: number }[];
      gap: number;
    };

export type HeightModel = { inset: number; segments: readonly Segment[] };

// Message padding leaves 32px less for text. The user accent border takes 3px.
export const messageInset = 32;
export const userMessageInset = 35;
export const proseStyle: TextStyle = {
  lineHeight: 24,
  charWidth: 7.3,
  inset: 0,
  blankLine: 7.5,
};
export const thinkingStyle: TextStyle = {
  lineHeight: 19.2,
  charWidth: 6,
  inset: 16,
  blankLine: 7.5,
};
// Plain users use the 15px UI font at a 1.2 line height.
export const userTextStyle: TextStyle = {
  lineHeight: 18,
  charWidth: 6.8,
  inset: 0,
  blankLine: 18,
};
export const toolMonoStyle: MonoStyle = { lineHeight: 18, chrome: 0 };
export const toolHeaderHeight = 38;
export const toolResultHeaderHeight = 26;
export const imageAllowance = 180;
export const multipartItemPadding = 24;
export const multipartItemGap = 4;
export const toolResultCap = 400;

export function imageSegment(image: Record<string, unknown>): Segment {
  const { width, height, media_type } = image;
  if (typeof media_type === "string" && isHeicType(media_type))
    return { kind: "fixed", px: 20 };
  return typeof width === "number" &&
    width > 0 &&
    typeof height === "number" &&
    height > 0
    ? { kind: "image", width, height }
    : { kind: "fixed", px: imageAllowance };
}

function modelHeight(
  model: HeightModel,
  listWidth: number,
  viewportHeight: number,
): number {
  const width = Math.max(1, listWidth - model.inset);
  let height = 0;
  for (const segment of model.segments) {
    switch (segment.kind) {
      case "fixed":
        height += segment.px;
        break;
      case "wrapped": {
        const available = Math.max(1, width - segment.inset);
        for (const chars of segment.lines) {
          height += chars
            ? Math.max(1, Math.ceil((chars * segment.charWidth) / available)) *
              segment.lineHeight
            : segment.blankLine;
        }
        break;
      }
      case "pre-wrapped": {
        const columns = Math.max(
          1,
          Math.floor((width - segment.inset) / segment.charWidth),
        );
        for (const words of segment.lines) {
          let lines = 1;
          let used = 0;
          for (let i = 0; i < words.length; i += 2) {
            const gap = words[i]!;
            const word = words[i + 1]!;
            if (used > 0 && used + gap + word > columns) {
              lines++;
              used = 0;
            } else {
              used += gap;
            }
            const overflow = Math.max(
              0,
              Math.ceil((used + word) / columns) - 1,
            );
            lines += overflow;
            used += word - overflow * columns;
          }
          height += words.length
            ? lines * segment.lineHeight
            : segment.blankLine;
        }
        break;
      }
      case "mono":
        height +=
          segment.chrome +
          Math.min(segment.lines * segment.lineHeight, segment.cap ?? Infinity);
        break;
      case "capped":
        height +=
          segment.chrome +
          Math.min(
            modelHeight(segment.model, width, viewportHeight),
            segment.cap === "half-viewport" ? viewportHeight / 2 : segment.cap,
          );
        break;
      case "label-and-chip": {
        const available = width - segment.inset;
        const besideChip = available - segment.chipWidth - segment.gap;
        const stacked = segment.labelWidth > besideChip;
        const labelHeight = modelHeight(
          { inset: 0, segments: [segment.label] },
          stacked ? available : besideChip,
          viewportHeight,
        );
        height += stacked
          ? labelHeight + segment.gap + segment.chipHeight
          : Math.max(labelHeight, segment.chipHeight);
        break;
      }
      case "inline-flow": {
        let used = 0;
        let rowHeight = 0;
        for (const item of segment.items) {
          const itemWidth = Math.min(item.width, width);
          if (used && used + segment.gap + itemWidth > width) {
            height += rowHeight + segment.gap;
            used = 0;
            rowHeight = 0;
          }
          used += (used ? segment.gap : 0) + itemWidth;
          rowHeight = Math.max(rowHeight, item.height);
        }
        height += rowHeight;
        break;
      }
      case "image":
        height += Math.min(
          400,
          segment.height * Math.min(1, width / segment.width),
        );
        break;
    }
  }
  return height;
}

export function estimateHeight(
  model: HeightModel,
  listWidth: number,
  viewportHeight = Infinity,
): number {
  return Math.round(modelHeight(model, listWidth, viewportHeight));
}

export function plainSegments(
  text: string,
  style: TextStyle,
  cap?: number,
): Segment[] {
  // Even an infinitely wide pane needs one display line per source line.
  const limit =
    cap === undefined
      ? undefined
      : Math.ceil(cap / Math.min(style.lineHeight, style.blankLine));
  return [
    {
      ...style,
      kind: "wrapped",
      lines: text.split("\n", limit).map((line) => line.length),
    },
  ];
}

// A pre-wrapped command prefers whitespace breaks before splitting a long word.
export function preWrappedSegment(text: string, style: TextStyle): Segment {
  return {
    ...style,
    kind: "pre-wrapped",
    lines: text
      .split("\n")
      .map((line) =>
        Array.from(line.matchAll(/([ \t]*)([^ \t]+)/g), ([, gap, word]) => [
          gap!.replaceAll("\t", "        ").length,
          word!.length,
        ]).flat(),
      ),
  };
}

const tableDelimiter = /^\|?\s*:?-+:?\s*(?:\|\s*:?-+:?\s*)*\|?$/;
const listMarker = /^(?:[-+*]|\d+[.)])\s+/;

// The renderer treats open as a boolean HTML attribute, regardless of its value.
const detailsTag = /^\s*<details(?=[\s>])((?:[^>"']|"[^"]*"|'[^']*')*)>/i;
const detailsAttribute = /([^\s=/>]+)(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?/g;

export function markdownSegments(
  text: string,
  style: TextStyle,
  mode: MarkdownMode,
  cap?: number,
): Segment[] {
  const segments: Segment[] = [];
  let prose: number[] = [];
  let run = 0;
  let inset = style.inset;
  let minimum = 0;
  let fence: string | undefined;
  let mermaid = false;
  let topDown = false;
  let longestChain = 0;
  let codeLines = 0;
  let table = false;
  let list = false;
  let blankLines = 0;
  let definitionGap = false;
  let references: ReadonlySet<string> | undefined;
  const getReferences = () => (references ??= markdownReferences(text));
  const breaks = markdownBreaks(mode);
  const em = style.lineHeight / 1.6;
  const inlineMetrics = (source: string) =>
    markdownInlineMetrics(source, mode, getReferences, style.charWidth, em);

  function addChrome(px: number) {
    segments.push({ kind: "fixed", px });
    minimum += px;
  }
  function line(length: number) {
    prose.push(length);
    minimum += length === 0 ? style.blankLine : style.lineHeight;
  }
  function flushRun() {
    if (run > 0) line(run);
    run = 0;
  }
  function flushProse() {
    flushRun();
    if (prose.length)
      segments.push({ ...style, inset, kind: "wrapped", lines: prose });
    prose = [];
  }
  function useInset(next: number) {
    if (inset === next) return;
    flushProse();
    inset = next;
  }
  // A directed chain is a cheap height proxy for vertical flowcharts.
  // Other diagrams use the same allowance as an image of unknown dimensions.
  const diagramHeight = () => imageAllowance + 90 * longestChain;

  function flushFence() {
    if (mermaid) {
      addChrome(diagramHeight());
    } else {
      segments.push({
        kind: "mono",
        lines: codeLines,
        lineHeight: 22.5,
        chrome: 24,
      });
      minimum += codeLines * 22.5 + 24;
    }
    fence = undefined;
    codeLines = 0;
    longestChain = 0;
    topDown = false;
  }

  // This scan approximates multiline HTML comments, document <br> outside
  // tables, multiline link destinations and titles, footnotes, nested or
  // complex HTML, Mermaid height beyond the allowance, table column widths
  // (max-content), and bidi or wide characters.
  for (let start = 0; start <= text.length; ) {
    const lineStart = start;
    const newline = text.indexOf("\n", start);
    const raw = text
      .slice(start, newline < 0 ? text.length : newline)
      .replace(/\r$/, "");
    start = newline < 0 ? text.length + 1 : newline + 1;
    const trimmed = raw.trim();
    if (fence !== undefined) {
      if (trimmed.startsWith(fence) && /^(`+|~+)$/.test(trimmed)) {
        flushFence();
      } else if (mermaid) {
        if (/^(?:flowchart|graph)[ \t]+(?:TD|TB)\b/.test(trimmed))
          topDown = true;
        if (topDown) {
          const edges = trimmed.match(/--+>|==+>|-\.+->/g);
          longestChain = Math.max(longestChain, edges?.length ?? 0);
        }
        if (cap !== undefined && minimum + diagramHeight() >= cap) break;
      } else {
        codeLines++;
        if (cap !== undefined && minimum + codeLines * 22.5 + 24 >= cap) break;
      }
    } else {
      if (referenceDefinition.test(raw)) {
        flushRun();
        definitionGap = true;
        continue;
      }
      if (trimmed === "") {
        flushRun();
        list = table = false;
        blankLines++;
        continue;
      }
      if (definitionGap) blankLines = minimum && blankLines ? 1 : 0;
      for (; blankLines > 0; blankLines--) line(0);
      definitionGap = false;
      const details = mode === "document" ? detailsTag.exec(raw) : null;
      if (
        details &&
        !Array.from(details[1]!.matchAll(detailsAttribute)).some(
          ([, name]) => name?.toLowerCase() === "open",
        )
      ) {
        flushRun();
        const bodyStart = lineStart + details[0].length;
        const remaining = text.slice(bodyStart);
        const close = /<\/details\s*>/i.exec(remaining);
        const body = close ? remaining.slice(0, close.index) : remaining;
        const summary =
          /^\s*<summary(?:\s[^>]*)?>([\s\S]*?)<\/summary\s*>/i.exec(body);
        line(inlineMetrics((summary?.[1] ?? "Details").trim()).chars || 1);
        start = close
          ? bodyStart + close.index + close[0].length
          : text.length + 1;
        list = table = false;
        if (cap !== undefined && minimum >= cap) break;
        continue;
      }
      const delimiter = /^(`{3,}|~{3,})[ \t]*(\S*)/.exec(trimmed);
      const nextEnd = trimmed.includes("|") ? text.indexOf("\n", start) : -1;
      const tableHeader: boolean =
        !table &&
        trimmed.includes("|") &&
        tableDelimiter.test(
          text.slice(start, nextEnd < 0 ? text.length : nextEnd).trim(),
        );
      const tableRule: boolean = table && tableDelimiter.test(trimmed);
      const marker = listMarker.exec(trimmed);
      const quote = /^>\s?/.exec(trimmed);
      const listContinuation: boolean =
        list && /^[ \t]/.test(raw) && trimmed !== "";
      if (delimiter) {
        flushProse();
        fence = delimiter[1]!;
        mermaid = delimiter[2] === "mermaid";
      } else if (
        tableHeader ||
        (table && !tableRule && trimmed.includes("|"))
      ) {
        flushProse();
        // The max-content table scrolls horizontally. Its tallest cell sets
        // the text height, plus two 6px paddings and one collapsed border.
        let lines = 1;
        if (mode === "document" && /<br[\s/>]/i.test(trimmed)) {
          for (const cell of trimmed.split(/(?<!\\)(?:\\\\)*\|/)) {
            lines = Math.max(lines, 1 + inlineMetrics(cell).breaks);
          }
        }
        addChrome(lines * style.lineHeight + 13);
      } else if (tableRule) {
        // The delimiter controls alignment and has no rendered row.
      } else if (/^#{1,6}(?:\s|$)/.test(trimmed)) {
        useInset(style.inset);
        flushRun();
        line(inlineMetrics(trimmed).chars);
      } else if (run > 0 && /^(?:=+|-+)$/.test(trimmed)) {
        flushRun();
      } else {
        useInset(
          style.inset +
            (marker || listContinuation ? 1.5 * em : quote ? 15 : 0),
        );
        if (marker) {
          flushProse();
          // Adjacent list-item margins collapse to a single quarter em.
          if (list) addChrome(0.25 * em);
        }
        const body = trimmed.slice(
          marker?.[0].length ?? quote?.[0].length ?? 0,
        );
        const explicitBreak = /(?: {2,}|(?:^|[^\\])(?:\\\\)*\\)$/.test(raw);
        const inline =
          explicitBreak && body.endsWith("\\") ? body.slice(0, -1) : body;
        run += (run ? 1 : 0) + inlineMetrics(inline).chars;
        if (breaks || explicitBreak) flushRun();
      }
      list = marker !== null || listContinuation;
      table = tableHeader || (table && (tableRule || trimmed.includes("|")));
    }
    if (cap !== undefined && minimum >= cap) break;
  }
  if (fence !== undefined) flushFence();
  if (!definitionGap) for (; blankLines > 0; blankLines--) line(0);
  flushProse();
  return segments;
}

export function monoSegment(text: string, style: MonoStyle): Segment {
  const maxLines = Math.ceil((style.cap ?? Infinity) / style.lineHeight);
  let lines = 1;
  let index = 0;
  while (lines < maxLines) {
    const newline = text.indexOf("\n", index);
    if (newline === -1) break;
    lines++;
    index = newline + 1;
  }
  return { ...style, kind: "mono", lines };
}

const blockModels = new WeakMap<Block, Segment[]>();
const devBlockModels = new WeakMap<Block, Segment[]>();

export function blockSegments(
  block: Block,
  toolSegments: (block: Block) => Segment[] | null,
  devMode = false,
): Segment[] | null {
  if (block.type === "tool_use") return toolSegments(block);
  const memo =
    block.type === "unrecognized" && devMode ? devBlockModels : blockModels;
  const cached = memo.get(block);
  if (cached !== undefined) return cached;
  let segments: Segment[];
  switch (block.type) {
    case "text":
      segments = block.text
        ? markdownSegments(block.text, proseStyle, "chat")
        : [];
      break;
    case "thinking":
      segments = [
        { kind: "fixed", px: 16 },
        ...markdownSegments(
          block.text,
          block.narration ? proseStyle : thinkingStyle,
          "chat",
        ),
      ];
      break;
    case "command_output":
      segments = [monoSegment(block.text, { lineHeight: 24, chrome: 0 })];
      break;
    case "diagnostic":
      segments = [
        { kind: "fixed", px: 24 },
        ...markdownSegments(block.text, proseStyle, "chat"),
      ];
      break;
    case "unrecognized":
      segments = devMode
        ? [
            { kind: "fixed", px: 24 },
            ...plainSegments(block.text, {
              ...userTextStyle,
              charWidth: 7.3,
              inset: 16,
            }),
          ]
        : [];
      break;
    default:
      segments = [];
  }
  memo.set(block, segments);
  return segments;
}
