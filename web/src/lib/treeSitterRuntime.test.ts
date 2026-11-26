import { afterEach, expect, it, vi } from "vitest";
import { Parser } from "web-tree-sitter";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import {
  configureTreeSitterAssets,
  loadTreeSitterLanguage,
} from "./treeSitterRuntime";

afterEach(() => vi.restoreAllMocks());

it("shares one runtime initialization across concurrent grammar loads", async () => {
  const init = vi.spyOn(Parser, "init");
  const loadRuntime = vi.fn(installedTreeSitterBytes.loadRuntime);
  const loadLanguage = vi.fn(installedTreeSitterBytes.loadLanguage);
  configureTreeSitterAssets({ kind: "bytes", loadRuntime, loadLanguage });

  const [bash, javascript, python, bashAgain, javascriptAgain, pythonAgain] =
    await Promise.all([
      loadTreeSitterLanguage("bash"),
      loadTreeSitterLanguage("javascript"),
      loadTreeSitterLanguage("python"),
      loadTreeSitterLanguage("bash"),
      loadTreeSitterLanguage("javascript"),
      loadTreeSitterLanguage("python"),
    ]);

  expect(bash).not.toBe(javascript);
  expect(python).not.toBe(bash);
  expect(python).not.toBe(javascript);
  expect(pythonAgain).toBe(python);
  expect(bashAgain).toBe(bash);
  expect(javascriptAgain).toBe(javascript);
  expect(loadLanguage.mock.calls).toEqual([
    ["bash"],
    ["javascript"],
    ["python"],
  ]);
  expect(loadRuntime).toHaveBeenCalledTimes(1);
  expect(init).toHaveBeenCalledTimes(1);
});
