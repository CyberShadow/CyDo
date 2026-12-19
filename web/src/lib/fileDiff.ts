import { isMarkdownPath, isSvgPath, looksLikeSvg } from "./fileFormats";
import type { DiffHunk, HunkList, PatchHunk } from "./patches";

export type FileDiffSource =
  | { kind: "content"; content: string }
  | { kind: "texts"; oldText: string; newText: string; hunks?: PatchHunk[] }
  // A pair of edit fragments. Never treated as a whole document.
  | { kind: "fragments"; oldText: string; newText: string }
  | { kind: "hunks"; hunks: HunkList }
  | { kind: "patch"; patchText: string; hunks: HunkList | null };

export function fileDiffSourcePreview(
  source: Exclude<FileDiffSource, { kind: "content" }>,
): Exclude<FileDiffSource, { kind: "content" | "texts" }> {
  if (source.kind !== "texts") return source;
  const { hunks, oldText, newText } = source;
  return hunks
    ? { kind: "hunks", hunks }
    : { kind: "fragments", oldText, newText };
}

export type RenderedSpec =
  | { kind: "markdown-hunks"; hunks: readonly DiffHunk[] }
  | { kind: "markdown-fragments"; oldText: string; newText: string }
  | {
      kind: "diff";
      format: "markdown" | "svg";
      oldText: string;
      newText: string;
    };

export function selectFileDiffViews(
  path: string | undefined,
  source: Exclude<FileDiffSource, { kind: "content" }>,
): RenderedSpec | null {
  let rendered: RenderedSpec | null = null;
  if (source.kind === "hunks" || source.kind === "patch") {
    if (isMarkdownPath(path) && source.hunks?.length) {
      rendered = { kind: "markdown-hunks", hunks: source.hunks };
    }
  } else {
    const { oldText, newText } = source;
    if (isMarkdownPath(path)) {
      rendered =
        source.kind === "texts"
          ? { kind: "diff", format: "markdown", oldText, newText }
          : { kind: "markdown-fragments", oldText, newText };
    } else if (
      source.kind === "texts" &&
      isSvgPath(path) &&
      (oldText !== "" || newText !== "") &&
      (oldText === "" || looksLikeSvg(oldText)) &&
      (newText === "" || looksLikeSvg(newText))
    ) {
      rendered = { kind: "diff", format: "svg", oldText, newText };
    }
  }
  return rendered;
}
