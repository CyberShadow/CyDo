import { describe, expect, it } from "vitest";
import {
  detectRenderableFormat,
  isContentDocumentPath,
  isMarkdownPath,
  isSvgPath,
  looksLikeSvg,
} from "./fileFormats";

describe("fileFormats", () => {
  it("detects markdown paths", () => {
    expect(isMarkdownPath("README.md")).toBe(true);
    expect(isMarkdownPath("docs/page.mdx")).toBe(true);
    expect(isMarkdownPath("docs/page.txt")).toBe(false);
  });

  it("detects svg paths", () => {
    expect(isSvgPath("icons/logo.svg")).toBe(true);
    expect(isSvgPath("icons/logo.SVG")).toBe(true);
    expect(isSvgPath("icons/logo.png")).toBe(false);
  });

  it.each([
    ["docs/page.html", true],
    ["docs/page.HTM", true],
    ["icons/logo.SVG", true],
    [".html", true],
    [".HTM", true],
    [".svg", true],
    ["docs/.html", true],
    ["docs/page.xhtml", false],
    ["docs/page.md", false],
    ["icons/logo.png", false],
    ["docs/page.html.bak", false],
    ["docs.svg/README", false],
  ])("classifies content document path %s as %s", (path, expected) => {
    expect(isContentDocumentPath(path)).toBe(expected);
  });

  it("does not infer SVG from numbered content", () => {
    const input = "   1\t<svg>\n   2\t</svg>\n";
    expect(detectRenderableFormat(undefined, input)).toBeNull();
  });

  it("sniffs svg content", () => {
    expect(looksLikeSvg("<svg><rect /></svg>")).toBe(true);
    expect(looksLikeSvg('<?xml version="1.0"?><svg></svg>')).toBe(true);
    expect(looksLikeSvg("<div></div>")).toBe(false);
  });

  it("detects renderable format from path or content", () => {
    expect(detectRenderableFormat("README.md")).toBe("markdown");
    expect(detectRenderableFormat("icons/logo.svg")).toBe("svg");
    expect(detectRenderableFormat(undefined, "  <svg></svg>")).toBe("svg");
    expect(detectRenderableFormat("notes.txt", "plain text")).toBeNull();
  });
});
