import {
  treeSitterBash,
  treeSitterJavaScript,
  treeSitterPython,
  treeSitterRuntime,
} from "virtual:cydo-export-cdn";
import { fetchBytesWithFallback } from "./export/cdnLoader";
import type { TreeSitterAssets } from "./lib/treeSitterRuntime";

export const exportTreeSitterAssets: TreeSitterAssets = {
  kind: "bytes",
  loadRuntime: () =>
    fetchBytesWithFallback(treeSitterRuntime, "web-tree-sitter.wasm"),
  loadLanguage: (grammar) =>
    fetchBytesWithFallback(
      grammarCandidates[grammar],
      `tree-sitter-${grammar}.wasm`,
    ),
};

const grammarCandidates = {
  bash: treeSitterBash,
  javascript: treeSitterJavaScript,
  python: treeSitterPython,
};
