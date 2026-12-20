import { afterEach, describe, expect, it, vi } from "vitest";

const shiki = vi.hoisted(() => ({
  createHighlighter: vi.fn(),
}));

vi.mock("shiki", () => ({
  createHighlighter: shiki.createHighlighter,
}));

async function importEngine() {
  vi.resetModules();
  return import("./highlightEngine");
}

afterEach(() => {
  shiki.createHighlighter.mockReset();
  vi.restoreAllMocks();
});

describe("highlighting failures", () => {
  it("returns null when highlighter creation rejects", async () => {
    const failure = new Error("Shiki could not initialize");
    shiki.createHighlighter.mockRejectedValueOnce(failure);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const { tokenizeInProcess } = await importEngine();

    await expect(
      tokenizeInProcess("const value = 1", "typescript"),
    ).resolves.toBe(null);
    expect(shiki.createHighlighter).toHaveBeenCalledTimes(1);
    expect(warn).toHaveBeenCalledWith(
      "Shiki: failed to create highlighter",
      failure,
    );
  });

  it("returns null when language loading rejects", async () => {
    const failure = new Error("typescript module unavailable");
    const highlighter = {
      loadLanguage: vi.fn().mockRejectedValueOnce(failure),
      codeToTokens: vi.fn(),
    };
    shiki.createHighlighter.mockResolvedValueOnce(highlighter);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const { tokenizeInProcess } = await importEngine();

    await expect(
      tokenizeInProcess("const value = 1", "typescript"),
    ).resolves.toBe(null);
    expect(highlighter.loadLanguage).toHaveBeenCalledWith("typescript");
    expect(highlighter.codeToTokens).not.toHaveBeenCalled();
    expect(warn).toHaveBeenCalledWith(
      'Shiki: failed to load language "typescript"',
      failure,
    );
  });

  it("leaves tokenization errors observable", async () => {
    const failure = new Error("invalid Shiki token stream");
    const highlighter = {
      loadLanguage: vi.fn().mockResolvedValue(undefined),
      codeToTokens: vi.fn(() => {
        throw failure;
      }),
    };
    shiki.createHighlighter.mockResolvedValueOnce(highlighter);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const { tokenizeInProcess } = await importEngine();

    await expect(
      tokenizeInProcess("const value = 1", "typescript"),
    ).rejects.toBe(failure);
    expect(warn).not.toHaveBeenCalled();
  });
});
