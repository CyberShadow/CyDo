import { Parser, type Node } from "web-tree-sitter";
import { loadTreeSitterLanguage } from "./treeSitterRuntime";

type Grammar = "javascript" | "python";

const initialization: Partial<Record<Grammar, Promise<Parser>>> = {};

async function initializeParser(grammar: Grammar): Promise<Parser> {
  const language = await loadTreeSitterLanguage(grammar);
  const parser = new Parser();
  parser.setLanguage(language);
  return parser;
}

export async function withTreeSitterTree<T>(
  grammar: Grammar,
  source: string,
  analyze: (root: Node) => T,
): Promise<T> {
  const parser = await (initialization[grammar] ??= initializeParser(grammar));
  const tree = parser.parse(source);
  if (tree === null) throw new Error(`${grammar} parser returned no tree`);
  try {
    return analyze(tree.rootNode);
  } finally {
    tree.delete();
  }
}
