import type { Node } from "web-tree-sitter";
import {
  resolveFlowLanguage,
  sliceFlowValue,
  type FlowDocument,
  type FlowSource,
} from "./contentFlow";
import {
  decodePythonLiteral,
  pythonLiteralBounds,
  type PythonLiteral,
} from "./pythonLiteral";

import {
  buildCensus,
  captures,
  field,
  importBindings,
  modules,
  pythonName,
  semanticChildren,
  targetLeaves,
  typeAlias,
  unsupportedPython,
  unparenthesized,
  withItem,
  type Census,
  type ModeledFunction,
  type ModuleName,
  type ScopeInfo,
} from "./pythonScope";

type TextLiteral = Extract<PythonLiteral, { kind: "text" }>;
type LiteralRef = { node: Node; literal: TextLiteral };
type OpenMode = { readable: boolean; writable: boolean };
type Handle = { readonly path: string; readonly mode: OpenMode };

// Folding exists to resolve file paths. A longer path cannot be opened.
const PATH_MAX = 4096;
const utf8 = new TextEncoder();

function pathSized(text: string): string | null {
  return text.length <= PATH_MAX && utf8.encode(text).length <= PATH_MAX
    ? text
    : null;
}

function joinPaths(parts: readonly string[]): string | null {
  let start = Math.max(0, parts.length - 1);
  while (start > 0 && !parts[start]!.startsWith("/")) start--;
  let joined = "";
  for (let i = start; i < parts.length; i++) {
    const part = parts[i]!;
    joined =
      part.startsWith("/") || !joined
        ? part
        : joined.endsWith("/")
          ? joined + part
          : joined + "/" + part;
    if (pathSized(joined) === null) return null;
  }
  return joined;
}

function normalizePath(path: string): string {
  const anchor =
    path.startsWith("//") && !path.startsWith("///")
      ? "//"
      : path.startsWith("/")
        ? "/"
        : "";
  return (
    anchor +
      path
        .split("/")
        .filter((part) => part !== "" && part !== ".")
        .join("/") || "."
  );
}

const fileKeywords = ["encoding", "errors", "newline"];
const openKeywords = ["mode", ...fileKeywords];

function parseOpenMode(mode: string): OpenMode | null {
  const characters = new Set(mode);
  if (characters.size !== mode.length || !/^[rwax+t]+$/.test(mode)) return null;
  const operations = [...characters].filter((character) =>
    "rwax".includes(character),
  );
  if (operations.length !== 1) return null;
  return {
    readable: mode.includes("r") || mode.includes("+"),
    writable: !mode.includes("r") || mode.includes("+"),
  };
}

function languageAllowsEscapedBlock(language: string): boolean {
  return language === "markdown" || language === "apply-patch";
}

function literalSource(
  ref: LiteralRef,
  paths: Set<string>,
  source: string,
): FlowSource {
  const { node, literal } = ref;
  const { start: from, end } = pythonLiteralBounds(node);
  const raw = source.slice(from, end);
  const firstBreak = raw.startsWith("\r\n") ? 2 : raw.startsWith("\n") ? 1 : 0;
  const finalBreak = raw.endsWith("\r\n") ? 2 : 1;
  const sinks = [...paths].map((path) => ({
    kind: "file-fragment" as const,
    path,
  }));
  const { language } = resolveFlowLanguage(sinks);
  const block =
    language !== "text" &&
    firstBreak > 0 &&
    raw.endsWith("\n") &&
    raw.length > firstBreak + finalBreak &&
    !literal.endsWithContinuation &&
    (!literal.hasEscape || languageAllowsEscapedBlock(language));
  return {
    span: { start: from + (block ? firstBreak : 0), end },
    value: block ? sliceFlowValue(literal.value, 1) : literal.value,
    layout: block ? "block" : "inline",
    origin: {
      language: "python",
      construct: "string-literal",
      attributes: {
        prefix: literal.prefix,
        quote: literal.quote,
      },
    },
    sinks,
    child: null,
  };
}

export const pythonNodeTreatment: Readonly<
  Record<string, "statement" | "expression" | "opaque" | "syntax">
> = {
  as_pattern: "syntax",
  assert_statement: "statement",
  attribute: "expression",
  await: "expression",
  binary_operator: "expression",
  boolean_operator: "expression",
  break_statement: "statement",
  call: "expression",
  class_definition: "statement",
  comparison_operator: "expression",
  concatenated_string: "expression",
  conditional_expression: "expression",
  continue_statement: "statement",
  decorated_definition: "statement",
  delete_statement: "statement",
  dictionary: "expression",
  dictionary_comprehension: "opaque",
  dictionary_splat: "syntax",
  ellipsis: "expression",
  exec_statement: "statement",
  expression_list: "expression",
  expression_statement: "statement",
  false: "expression",
  float: "expression",
  for_statement: "statement",
  format_expression: "expression",
  function_definition: "statement",
  future_import_statement: "statement",
  generator_expression: "opaque",
  global_statement: "statement",
  identifier: "expression",
  if_statement: "statement",
  import_from_statement: "statement",
  import_statement: "statement",
  integer: "expression",
  interpolation: "expression",
  keyword_argument: "syntax",
  lambda: "expression",
  list: "expression",
  list_comprehension: "opaque",
  list_pattern: "syntax",
  list_splat: "syntax",
  list_splat_pattern: "syntax",
  match_statement: "statement",
  named_expression: "expression",
  none: "expression",
  nonlocal_statement: "statement",
  not_operator: "expression",
  pair: "syntax",
  parenthesized_expression: "expression",
  parenthesized_list_splat: "syntax",
  pass_statement: "statement",
  print_statement: "statement",
  raise_statement: "statement",
  return_statement: "statement",
  set: "expression",
  set_comprehension: "opaque",
  slice: "expression",
  string: "expression",
  subscript: "expression",
  true: "expression",
  try_statement: "statement",
  tuple: "expression",
  tuple_pattern: "syntax",
  type_alias_statement: "statement",
  unary_operator: "expression",
  while_statement: "statement",
  with_statement: "statement",
  yield: "expression",
};

const builtinNames = new Set(
  "ArithmeticError AssertionError AttributeError BaseException BaseExceptionGroup BlockingIOError BrokenPipeError BufferError BytesWarning ChildProcessError ConnectionAbortedError ConnectionError ConnectionRefusedError ConnectionResetError DeprecationWarning EOFError Ellipsis EncodingWarning EnvironmentError Exception ExceptionGroup False FileExistsError FileNotFoundError FloatingPointError FutureWarning GeneratorExit IOError ImportError ImportWarning IndentationError IndexError InterruptedError IsADirectoryError KeyError KeyboardInterrupt LookupError MemoryError ModuleNotFoundError NameError None NotADirectoryError NotImplemented NotImplementedError OSError OverflowError PendingDeprecationWarning PermissionError ProcessLookupError PythonFinalizationError RecursionError ReferenceError ResourceWarning RuntimeError RuntimeWarning StopAsyncIteration StopIteration SyntaxError SyntaxWarning SystemError SystemExit TabError TimeoutError True TypeError UnboundLocalError UnicodeDecodeError UnicodeEncodeError UnicodeError UnicodeTranslateError UnicodeWarning UserWarning ValueError Warning ZeroDivisionError _IncompleteInputError __build_class__ __debug__ __doc__ __import__ __loader__ __name__ __package__ __spec__ abs aiter all anext any ascii bin bool breakpoint bytearray bytes callable chr classmethod compile complex copyright credits delattr dict dir divmod enumerate eval exec exit filter float format frozenset getattr globals hasattr hash help hex id input int isinstance issubclass iter len license list locals map max memoryview min next object oct open ord pow print property quit range repr reversed round set setattr slice sorted staticmethod str sum super tuple type vars zip".split(
    " ",
  ),
);

type Prov = ProvNode | null;
type ProvNode = (
  | { kind: "literal"; ref: LiteralRef }
  | { kind: "union"; a: ProvNode; b: ProvNode }
  | { kind: "summary"; children: ProvNode[] }
) & { marks: Set<string>; poisoned: boolean };

type Value =
  | { kind: "text"; exact: Prov; taint: Prov; constant: string | null }
  | { kind: "other"; taint: Prov }
  | { kind: "path"; path: string }
  | { kind: "handle"; handle: Handle }
  | { kind: "module"; name: ModuleName }
  | { kind: "function"; name: ModeledFunction }
  | { kind: "method"; receiver: Value; name: string };

const unknown: Value = { kind: "other", taint: null };
const hole: Extract<Value, { kind: "text" }> = {
  kind: "text",
  exact: null,
  taint: null,
  constant: null,
};
const budgetExhausted = new Error("Python analysis work budget exhausted");
const poisonKey = Symbol("poison");

function union(a: Prov, b: Prov): Prov {
  if (a === null || a === b) return b;
  if (b === null) return a;
  return { kind: "union", a, b, marks: new Set(), poisoned: false };
}

function provenance(value: Value): Prov {
  while (value.kind === "method") value = value.receiver;
  return value.kind === "other"
    ? value.taint
    : value.kind === "text"
      ? union(value.exact, value.taint)
      : null;
}

function constant(value: Value): string | null {
  return value.kind === "text" ? value.constant : null;
}

function pathValue(value: Value): string | null {
  return value.kind === "path" ? value.path : constant(value);
}

function treatment(node: Node): string {
  return Object.hasOwn(pythonNodeTreatment, node.type)
    ? pythonNodeTreatment[node.type]!
    : "unsupported";
}

type Summary = Extract<ProvNode, { kind: "summary" }>;
type Entry = { value: Value | undefined; ever: Value | undefined };

class State {
  readonly names = new Map<string, Entry>();
  readonly closed = new Set<Handle>();
  constructor(
    readonly analysis: PythonAnalysis,
    readonly scope: ScopeInfo,
    readonly parent: State | null = null,
    readonly loop: ReadonlyMap<string, Summary> | null = null,
    readonly classGlobals: State | null = null,
    readonly classExecution: State | null = null,
  ) {}

  private *layers(start: State = this): Generator<State> {
    for (
      let layer: State | null = start;
      layer !== null;
      layer = layer.parent
    ) {
      this.analysis.step();
      yield layer;
    }
  }

  get(name: string): Value | undefined {
    for (const state of this.layers()) {
      const entry = state.names.get(name);
      if (entry !== undefined) return entry.value;
    }
    return undefined;
  }

  isClosed(handle: Handle): boolean {
    for (const state of this.layers()) {
      if (state.closed.has(handle)) return true;
    }
    return this.classExecution?.isClosed(handle) ?? false;
  }

  bind(name: string, value: Value | undefined): void {
    const prior = this.names.get(name);
    this.names.set(name, {
      value,
      ever: this.joinHistory(prior?.ever, value),
    });
    if (value === undefined) return;
    if (this.scope.escaping.has(name)) this.analysis.poison(value);
    for (const state of this.layers()) {
      const summary = state.loop?.get(name);
      if (summary === undefined) continue;
      const prov = provenance(value);
      if (prov === null || prov === summary) continue;
      if (summary.poisoned) this.analysis.mark(prov, poisonKey);
      else summary.children.push(prov);
    }
  }

  fork(loop: ReadonlyMap<string, Summary> | null = null): State {
    return new State(
      this.analysis,
      this.scope,
      this,
      loop,
      this.classGlobals,
      this.classExecution,
    );
  }

  joinValue(
    name: string,
    a: Value | undefined,
    b: Value | undefined,
  ): Value | undefined {
    if (a !== undefined && b !== undefined)
      return this.analysis.joinValue(a, b);
    if (a === b) return undefined;
    if (
      this.scope.kind === "function" ||
      (this.scope.kind === "module" && !builtinNames.has(name))
    )
      return a ?? b;
    const fallback =
      this.scope.kind === "class"
        ? this.analysis.classFallback(this, name, true)
        : unknown;
    return fallback === undefined
      ? (a ?? b)
      : this.analysis.joinValue(a ?? fallback, b ?? fallback);
  }

  private joinHistory(
    a: Value | undefined,
    b: Value | undefined,
  ): Value | undefined {
    if (a === undefined || b === undefined) return a ?? b;
    return this.analysis.joinValue(a, b, false);
  }

  join(branches: readonly State[], ancestor: State = this): void {
    const names = new Set<string>();
    const closed = new Set<Handle>();
    for (const branch of branches) {
      for (
        let layer: State | null = branch;
        layer !== null && layer !== ancestor;
        layer = layer.parent
      ) {
        this.analysis.step();
        for (const name of layer.names.keys()) {
          this.analysis.step();
          names.add(name);
        }
        for (const handle of layer.closed) {
          this.analysis.step();
          closed.add(handle);
        }
      }
    }
    const values = new Map<string, Entry>();
    for (const name of names) {
      this.analysis.step();
      let value = branches[0]!.get(name);
      let ever = this.names.get(name)?.ever;
      for (const [index, branch] of branches.entries()) {
        if (index > 0) value = this.joinValue(name, value, branch.get(name));
        for (
          let layer: State | null = branch;
          layer !== null && layer !== ancestor;
          layer = layer.parent
        ) {
          this.analysis.step();
          const entry = layer.names.get(name);
          if (entry !== undefined) ever = this.joinHistory(ever, entry.ever);
        }
      }
      values.set(name, { value, ever: ever ?? value });
    }
    for (const [name, entry] of values) this.names.set(name, entry);
    for (const handle of closed) {
      if (branches.every((branch) => branch.isClosed(handle)))
        this.closed.add(handle);
    }
  }
}

type Arguments = {
  positional: Value[];
  keywords: Map<string, Value>;
  valid: boolean;
};
const queryMethods = new Set([
  "index",
  "find",
  "rfind",
  "rindex",
  "count",
  "startswith",
  "endswith",
]);
const stripMethods = new Set(["strip", "lstrip", "rstrip"]);
const postfix = new Set(["attribute", "call", "subscript"]);

class PythonAnalysis {
  private readonly literals: Extract<ProvNode, { kind: "literal" }>[] = [];
  private remaining: number;
  constructor(private readonly census: Census) {
    this.remaining = 64 * census.size + 4096;
  }

  step(): void {
    if (--this.remaining < 0) throw budgetExhausted;
  }

  mark(node: Prov, key: string | typeof poisonKey): void {
    const pending = node === null ? [] : [node];
    while (pending.length > 0) {
      const current = pending.pop()!;
      this.step();
      if (key === poisonKey) {
        if (current.poisoned) continue;
        current.poisoned = true;
      } else {
        if (current.kind === "summary")
          throw new Error("Loop summary used as exact provenance");
        if (current.marks.has(key)) continue;
        current.marks.add(key);
      }
      if (current.kind === "union") pending.push(current.a, current.b);
      if (current.kind === "summary") {
        for (const child of current.children) pending.push(child);
      }
    }
  }

  poison(value: Value): void {
    this.mark(provenance(value), poisonKey);
  }

  joinValue(a: Value, b: Value, poisonMixed = true): Value {
    if (a === b) return a;
    if (a.kind === "text" && b.kind === "text")
      return {
        kind: "text",
        exact: union(a.exact, b.exact),
        taint: union(a.taint, b.taint),
        constant: a.constant === b.constant ? a.constant : null,
      };
    if (a.kind === "path" && b.kind === "path" && a.path === b.path) return a;
    if (a.kind === "handle" && b.kind === "handle" && a.handle === b.handle)
      return a;
    if (
      (a.kind === "module" || a.kind === "function") &&
      b.kind === a.kind &&
      a.name === b.name
    )
      return a;
    const taint = union(provenance(a), provenance(b));
    if (poisonMixed && (a.kind === "text" || b.kind === "text"))
      this.mark(taint, poisonKey);
    return { kind: "other", taint };
  }

  run(root: Node, source: string): FlowSource[] {
    this.block(root, new State(this, this.census.scopes.get(root.id)!));
    return this.literals
      .filter((literal) => !literal.poisoned && literal.marks.size > 0)
      .map(({ ref, marks }) => literalSource(ref, marks, source))
      .sort((a, b) => a.span.start - b.span.start);
  }

  private name(node: Node, state: State): string {
    return pythonName(node, state.scope.classContext);
  }

  private opaque(node: Node, state: State, invalidate = false): void {
    const pending = [node];
    while (pending.length > 0) {
      this.step();
      const part = pending.pop()!;
      if (part.type === "identifier") {
        const name = this.name(part, state);
        this.poison(
          state.get(name) ??
            (state.scope.kind === "class"
              ? this.classFallback(state, name)
              : unknown),
        );
        if (invalidate) state.bind(name, unknown);
      }
      for (const child of semanticChildren(part)) pending.push(child);
    }
  }

  private canonical(name: string): Value {
    for (const prefix of this.census.clobbered) {
      this.step();
      if (name === prefix || name.startsWith(prefix + ".")) return unknown;
    }
    if (modules.has(name)) return { kind: "module", name: name as ModuleName };
    if (
      name === "open" ||
      name === "len" ||
      name === "pathlib.Path" ||
      name === "os.path.join"
    )
      return { kind: "function", name };
    return unknown;
  }

  classFallback(
    state: State,
    name: string,
    preserveUnbound: true,
  ): Value | undefined;
  classFallback(state: State, name: string, preserveUnbound?: false): Value;
  classFallback(
    state: State,
    name: string,
    preserveUnbound = false,
  ): Value | undefined {
    if (state.scope.kind === "class") {
      const owner = state.scope.freeOwners.get(name);
      if (owner?.kind === "function") {
        for (
          let defining = state.classExecution;
          defining !== null;
          defining = defining.classExecution
        ) {
          if (defining.scope === owner) return this.loadName(defining, name);
        }
        return unknown;
      }
      if (state.classGlobals !== null) {
        let deferred = false;
        for (
          let defining = state.classExecution;
          defining !== null;
          defining = defining.classExecution
        ) {
          if (defining.scope.kind === "function") deferred = true;
        }
        const globals = state.classGlobals;
        const count = globals.scope.counts.get(name) ?? 0;
        if (deferred && count > 1) return unknown;
        if (
          preserveUnbound &&
          !builtinNames.has(name) &&
          !globals.scope.unstable.has(name) &&
          globals.get(name) === undefined &&
          (!deferred || count === 0)
        )
          return undefined;
        return this.loadName(state.classGlobals, name, true);
      }
    }
    const known = this.census.canonical(name);
    return known === null ? unknown : this.canonical(known);
  }

  private load(node: Node, state: State): Value {
    return this.loadName(state, this.name(node, state));
  }

  private loadName(state: State, name: string, moduleOnly = false): Value {
    if (state.scope.unstable.has(name)) return unknown;
    const found = state.get(name);
    if (found === undefined) {
      if (!moduleOnly) return this.classFallback(state, name);
      const known = this.census.canonical(name, true);
      return known === null ? unknown : this.canonical(known);
    }
    if (state.scope.counts.get(name) === 1) return found;
    return found.kind === "text"
      ? { ...found, constant: null }
      : found.kind === "path"
        ? unknown
        : found;
  }

  private add(a: Value, b: Value): Value {
    if (a.kind !== "text" && b.kind !== "text")
      return this.tainted([a, b], false);
    const left = a.kind === "text" ? a : hole;
    const right = b.kind === "text" ? b : hole;
    return {
      kind: "text",
      exact: union(left.exact, right.exact),
      taint: union(
        a.kind === "text" ? a.taint : provenance(a),
        b.kind === "text" ? b.taint : provenance(b),
      ),
      constant:
        left.constant === null || right.constant === null
          ? null
          : pathSized(left.constant + right.constant),
    };
  }

  private tainted(values: Iterable<Value>, text: boolean): Value {
    let taint: Prov = null;
    for (const value of values) taint = union(taint, provenance(value));
    return text
      ? { kind: "text", exact: null, taint, constant: null }
      : { kind: "other", taint };
  }

  private used(values: Iterable<Value>): Value {
    const result = this.tainted(values, false);
    this.poison(result);
    return result;
  }

  private arguments(node: Node, state: State, depth: number): Arguments {
    if (node.type !== "argument_list") {
      return {
        positional: [this.evaluate(node, state, depth)],
        keywords: new Map(),
        valid: false,
      };
    }
    this.step();
    const parts = semanticChildren(node);
    const positional: Value[] = [];
    const keywords = new Map<string, Value>();
    let valid = true;
    for (const child of parts) {
      if (
        child.type === "keyword_argument" ||
        child.type === "dictionary_splat"
      )
        continue;
      if (child.type === "list_splat") valid = false;
      positional.push(this.evaluate(child, state, depth));
    }
    for (const child of parts) {
      if (child.type === "dictionary_splat") {
        positional.push(this.evaluate(child, state, depth));
        valid = false;
      } else if (child.type === "keyword_argument") {
        const name = this.name(field(child, "name"), state);
        const value = this.evaluate(child, state, depth);
        if (keywords.has(name)) {
          this.poison(value);
          valid = false;
        } else keywords.set(name, value);
      }
    }
    return { positional, keywords, valid };
  }

  private dispatch(callee: Value, args: Arguments, state: State): Value {
    const { positional, keywords, valid } = args;
    const all = [...positional, ...keywords.values()];
    const accepts = (
      min: number,
      max: number,
      allowed: readonly string[] = [],
    ) =>
      valid &&
      positional.length >= min &&
      positional.length <= max &&
      [...keywords.keys()].every((key) => allowed.includes(key));
    const open = (receiver: string | null, offset: number): Value => {
      this.used(all);
      if (!accepts(offset, offset + 1, openKeywords)) return unknown;
      const path = receiver ?? pathValue(positional[0] ?? unknown);
      const pos = positional[offset];
      const key = keywords.get("mode");
      if (path === null || (pos !== undefined && key !== undefined))
        return unknown;
      const modeValue = pos ?? key;
      const spelling = modeValue === undefined ? "r" : constant(modeValue);
      const mode = spelling === null ? null : parseOpenMode(spelling);
      return mode === null
        ? unknown
        : { kind: "handle", handle: { path, mode } };
    };
    if (callee.kind === "function") {
      if (callee.name === "len")
        return accepts(1, 1) ? unknown : this.used(all);
      if (callee.name === "open") return open(null, 1);
      this.used(all);
      if (!accepts(callee.name === "os.path.join" ? 1 : 0, Infinity))
        return unknown;
      const parts = positional.map(pathValue);
      if (parts.some((part) => part === null)) return unknown;
      const path = joinPaths(parts as string[]);
      if (path === null) return unknown;
      return callee.name === "pathlib.Path"
        ? { kind: "path", path: normalizePath(path) }
        : { ...hole, constant: path };
    }
    if (callee.kind !== "method") return this.used([callee, ...all]);
    const { receiver, name } = callee;
    if (receiver.kind === "text") {
      if (valid && queryMethods.has(name)) return unknown;
      if (stripMethods.has(name) && accepts(0, 1))
        return { ...receiver, constant: null };
      if (name === "replace" && accepts(2, 3)) {
        const value = this.add(receiver, positional[1]!);
        if (value.kind !== "text")
          throw new Error("Text replacement lost its receiver");
        return { ...value, constant: null };
      }
      if (name === "format" || name === "join")
        return this.tainted([receiver, ...all], true);
      return this.tainted([receiver, ...all], false);
    }
    if (receiver.kind === "path" && name === "open")
      return open(receiver.path, 0);
    if (
      receiver.kind === "path" &&
      name === "read_text" &&
      accepts(0, 0, fileKeywords)
    ) {
      this.used(all);
      return hole;
    }
    if (receiver.kind === "handle") {
      if (name === "close" && accepts(0, 0)) {
        state.closed.add(receiver.handle);
        return unknown;
      }
      if (name === "read" && accepts(0, 0) && receiver.handle.mode.readable)
        return hole;
    }
    if (
      (receiver.kind === "handle" && name === "write" && accepts(1, 1)) ||
      (receiver.kind === "path" &&
        name === "write_text" &&
        accepts(1, 1, fileKeywords))
    ) {
      if (
        receiver.kind === "handle" &&
        (!receiver.handle.mode.writable || state.isClosed(receiver.handle))
      )
        return unknown;
      const value = positional[0]!;
      this.used(keywords.values());
      if (value.kind !== "text") return this.used([value]);
      this.mark(
        value.exact,
        receiver.kind === "handle" ? receiver.handle.path : receiver.path,
      );
      this.mark(value.taint, poisonKey);
      return unknown;
    }
    return this.used([receiver, ...all]);
  }

  private evaluate(node: Node, state: State, depth = 0): Value {
    this.step();
    if (treatment(node) === "unsupported") throw unsupportedPython;
    if (depth > 64) {
      this.opaque(node, state);
      return unknown;
    }
    const next = (part: Node, frame = state) =>
      this.evaluate(part, frame, depth + 1);
    if (postfix.has(node.type)) {
      const chain: Node[] = [];
      let base = node;
      while (postfix.has(base.type)) {
        this.step();
        chain.push(base);
        base = field(
          base,
          base.type === "attribute"
            ? "object"
            : base.type === "call"
              ? "function"
              : "value",
        );
      }
      let value = next(base);
      for (let i = chain.length - 1; i >= 0; i--) {
        const part = chain[i]!;
        if (part.type === "attribute") {
          const name = this.name(field(part, "attribute"), state);
          value =
            value.kind === "module"
              ? this.canonical(value.name + "." + name)
              : value.kind === "text" ||
                  value.kind === "path" ||
                  value.kind === "handle"
                ? { kind: "method", receiver: value, name }
                : this.tainted([value], false);
        } else if (part.type === "call") {
          value = this.dispatch(
            value,
            this.arguments(field(part, "arguments"), state, depth + 1),
            state,
          );
        } else {
          const indices = part
            .childrenForFieldName("subscript")
            .map((child) => next(child));
          if (value.kind === "text")
            value = this.tainted([value, ...indices], true);
          else {
            this.used(indices);
            value = this.tainted([value], false);
          }
        }
      }
      return value;
    }
    switch (node.type) {
      case "identifier":
        return this.load(node, state);
      case "parenthesized_expression":
        return next(semanticChildren(node)[0]!);
      case "string": {
        const literal = decodePythonLiteral(node);
        if (literal.kind !== "text") {
          const operands = semanticChildren(node)
            .filter((part) => part.type === "interpolation")
            .map((part) => next(part));
          return this.tainted(operands, literal.kind === "f-string");
        }
        const spelling = literal.value.text;
        if (spelling === "")
          return {
            ...hole,
            constant: "",
          };
        const leaf = {
          kind: "literal" as const,
          ref: { node, literal },
          marks: new Set<string>(),
          poisoned: false,
        };
        this.literals.push(leaf);
        return {
          kind: "text",
          exact: leaf,
          taint: null,
          constant: pathSized(spelling),
        };
      }
      case "concatenated_string": {
        let exact: Prov = null;
        let taint: Prov = null;
        let folded: string | null = "";
        let text = false;
        for (const child of semanticChildren(node)) {
          const value = next(child);
          if (value.kind === "text") {
            text = true;
            exact = union(exact, value.exact);
            taint = union(taint, value.taint);
          } else taint = union(taint, provenance(value));
          const part = constant(value);
          folded =
            folded === null || part === null ? null : pathSized(folded + part);
        }
        return text
          ? { kind: "text", constant: folded, exact, taint }
          : { kind: "other", taint };
      }
      case "binary_operator": {
        const op = field(node, "operator").type;
        const rights: Node[] = [];
        let base = node;
        while (
          base.type === "binary_operator" &&
          field(base, "operator").type === op
        ) {
          this.step();
          rights.push(field(base, "right"));
          base = field(base, "left");
        }
        let value = next(base);
        for (let index = rights.length - 1; index >= 0; index--) {
          const rhs = next(rights[index]!);
          if (op === "+") value = this.add(value, rhs);
          else if (op === "/" && value.kind === "path") {
            const right = pathValue(rhs);
            this.poison(rhs);
            const path = right === null ? null : joinPaths([value.path, right]);
            value =
              path === null
                ? unknown
                : { kind: "path", path: normalizePath(path) };
          } else if (
            (op === "%" && value.kind === "text") ||
            (op === "*" && (value.kind === "text" || rhs.kind === "text"))
          ) {
            value = this.tainted([value, rhs], true);
          } else value = this.used([value, rhs]);
        }
        return value;
      }
      case "boolean_operator": {
        const op = field(node, "operator").type;
        const rights: Node[] = [];
        let base = node;
        while (
          base.type === "boolean_operator" &&
          field(base, "operator").type === op
        ) {
          this.step();
          rights.push(field(base, "right"));
          base = field(base, "left");
        }
        let result = next(base);
        let continued = state.fork();
        const ends = [continued];
        for (let i = rights.length - 1; i >= 0; i--) {
          continued = continued.fork();
          const value = next(rights[i]!, continued);
          result = this.joinValue(result, value);
          ends.push(continued);
        }
        state.join(ends);
        return result;
      }
      case "conditional_expression": {
        const [yes, test, no] = semanticChildren(node);
        next(test!);
        const a = state.fork();
        const b = state.fork();
        const left = next(yes!, a);
        const right = next(no!, b);
        state.join([a, b]);
        return this.joinValue(left, right);
      }
      case "comparison_operator": {
        const operands = semanticChildren(node);
        next(operands[0]!);
        next(operands[1]!);
        let continued = state.fork();
        const ends = [continued];
        for (const operand of operands.slice(2)) {
          continued = continued.fork();
          next(operand, continued);
          ends.push(continued);
        }
        state.join(ends);
        return unknown;
      }
      case "not_operator":
        next(semanticChildren(node)[0]!);
        return unknown;
      case "keyword_argument":
        return next(field(node, "value"));
      case "interpolation":
      case "format_expression": {
        const value = next(field(node, "expression"));
        const spec = node.childForFieldName("format_specifier");
        const parts =
          spec === null ? [] : semanticChildren(spec).map((part) => next(part));
        return this.tainted([value, ...parts], true);
      }
      case "slice":
        return this.tainted(
          semanticChildren(node).map((part) => next(part)),
          false,
        );
      case "named_expression": {
        const value = next(field(node, "value"));
        const name = this.name(field(node, "name"), state);
        state.bind(name, value);
        return value;
      }
      case "lambda": {
        const parameters = node.childForFieldName("parameters");
        if (parameters !== null) this.defaults(parameters, state, depth + 1);
        const body = field(node, "body");
        next(body, new State(this, this.census.scopes.get(body.id)!));
        return unknown;
      }
      case "list_comprehension":
      case "set_comprehension":
      case "dictionary_comprehension":
      case "generator_expression": {
        const clause = semanticChildren(node).find(
          (part) => part.type === "for_in_clause",
        )!;
        return this.used(
          clause
            .childrenForFieldName("right")
            .filter((part) => part.isNamed)
            .map((part) => next(part)),
        );
      }
      case "list":
      case "tuple":
      case "set":
      case "dictionary":
      case "pair":
      case "unary_operator":
      case "await":
      case "yield":
      case "list_splat":
      case "dictionary_splat":
      case "parenthesized_list_splat":
      case "expression_list":
        return this.used(semanticChildren(node).map((part) => next(part)));
      case "false":
      case "true":
      case "none":
      case "integer":
      case "float":
      case "ellipsis":
        return unknown;
      default:
        throw unsupportedPython;
    }
  }

  private defaults(parameters: Node, state: State, depth = 0): void {
    for (const child of semanticChildren(parameters)) {
      const value = child.childForFieldName("value");
      if (value !== null) this.poison(this.evaluate(value, state, depth));
    }
  }

  private invalidateStore(target: Node, state: State): void {
    let root = target;
    while (root.type === "attribute" || root.type === "subscript") {
      root = unparenthesized(
        field(root, root.type === "attribute" ? "object" : "value"),
      );
    }
    if (root.type === "identifier") {
      const name = this.name(root, state);
      if (state.get(name)?.kind === "path") state.bind(name, unknown);
    }
  }

  private store(target: Node, value: Value | undefined, state: State): void {
    target = unparenthesized(target);
    if (target.type === "identifier") {
      state.bind(this.name(target, state), value);
      return;
    }
    if (value !== undefined) this.poison(value);
    for (const leaf of targetLeaves(target)) {
      this.step();
      if (leaf.type === "identifier")
        state.bind(
          this.name(leaf, state),
          value === undefined ? undefined : unknown,
        );
      else {
        this.poison(this.evaluate(leaf, state));
        this.invalidateStore(leaf, state);
      }
    }
  }

  private assignment(node: Node, state: State): void {
    if (node.type === "augmented_assignment") {
      const target = unparenthesized(field(node, "left"));
      const left = this.evaluate(target, state);
      const right = this.evaluate(field(node, "right"), state);
      const value =
        field(node, "operator").type === "+="
          ? this.add(left, right)
          : this.used([left, right]);
      if (target.type === "identifier")
        state.bind(this.name(target, state), value);
      else {
        this.poison(value);
        this.invalidateStore(target, state);
      }
      return;
    }
    const targets = [];
    let cursor = node;
    while (cursor.type === "assignment") {
      this.step();
      targets.push(field(cursor, "left"));
      const right = cursor.childForFieldName("right");
      if (right === null) return;
      cursor = right;
    }
    const value = this.evaluate(cursor, state);
    for (const target of targets) this.store(target, value, state);
  }

  private definition(node: Node, state: State): void {
    if (node.type === "decorated_definition") {
      for (const child of semanticChildren(node)) {
        if (child.type === "decorator")
          this.poison(this.evaluate(semanticChildren(child)[0]!, state));
      }
      node = field(node, "definition");
    }
    const parameters = node.childForFieldName("parameters");
    if (parameters !== null) this.defaults(parameters, state);
    const bases = node.childForFieldName("superclasses");
    if (bases !== null) {
      const args = this.arguments(bases, state, 0);
      this.used([...args.positional, ...args.keywords.values()]);
    }
    const body = field(node, "body");
    const scope = this.census.scopes.get(body.id)!;
    const frame =
      scope.kind === "class"
        ? new State(
            this,
            scope,
            null,
            null,
            state.scope.kind === "module" ? state : state.classGlobals,
            state,
          )
        : new State(
            this,
            scope,
            null,
            null,
            state.scope.kind === "module" ? state : state.classGlobals,
          );
    this.block(body, frame);
    if (scope.kind === "class") {
      for (const handle of frame.closed) state.closed.add(handle);
    }
    state.bind(this.name(field(node, "name"), state), unknown);
  }

  private conditional(node: Node, state: State): void {
    const ends = [];
    let reached = state.fork();
    this.evaluate(field(node, "condition"), reached);
    const first = reached.fork();
    this.block(field(node, "consequence"), first);
    ends.push(first);
    let alternative = false;
    for (const clause of node.childrenForFieldName("alternative")) {
      if (clause.type === "elif_clause") {
        reached = reached.fork();
        this.evaluate(field(clause, "condition"), reached);
        const arm = reached.fork();
        this.block(field(clause, "consequence"), arm);
        ends.push(arm);
      } else {
        const arm = reached.fork();
        this.block(field(clause, "body"), arm);
        ends.push(arm);
        alternative = true;
      }
    }
    if (!alternative) ends.push(reached);
    state.join(ends);
  }

  private exceptionEdge(before: State, after: State): State {
    const edge = before.fork();
    for (const [name, entry] of after.names) {
      this.step();
      edge.bind(name, edge.joinValue(name, before.get(name), entry.ever));
    }
    return edge;
  }

  private tryStatement(node: Node, state: State): void {
    const body = state.fork();
    this.block(field(node, "body"), body);
    const handlerEntry = this.exceptionEdge(state, body);
    const ends: State[] = [];
    const exceptional = [handlerEntry];
    let normal = body;
    let finallyBody: Node | undefined;
    for (const clause of semanticChildren(node)) {
      if (clause.type === "except_clause") {
        const handler = handlerEntry.fork();
        const aliases: Node[] = [];
        for (const value of clause.childrenForFieldName("value")) {
          if (value.type === "as_pattern") {
            const [expression] = semanticChildren(value);
            this.poison(this.evaluate(expression!, handler));
            aliases.push(field(value, "alias"));
          } else this.poison(this.evaluate(value, handler));
        }
        const alias = clause.childForFieldName("alias");
        if (alias !== null) aliases.push(alias);
        for (const target of aliases) this.store(target, unknown, handler);
        const block = semanticChildren(clause).find(
          (part) => part.type === "block",
        );
        if (block === undefined) throw unsupportedPython;
        this.block(block, handler);
        const edge = this.exceptionEdge(handlerEntry, handler);
        // CPython clears exception aliases on both normal and exceptional exit.
        for (const target of aliases) {
          this.store(target, undefined, handler);
          this.store(target, undefined, edge);
        }
        ends.push(handler);
        exceptional.push(edge);
      } else if (clause.type === "else_clause") {
        normal = body.fork();
        this.block(field(clause, "body"), normal);
        exceptional.push(this.exceptionEdge(body, normal));
      } else if (clause.type === "finally_clause") {
        finallyBody = semanticChildren(clause)[0]!;
      }
    }
    if (finallyBody === undefined) state.join([normal, ...ends]);
    else {
      const finalizer = state.fork();
      finalizer.join([body, normal, ...ends, ...exceptional], state);
      this.block(finallyBody, finalizer);
      state.join([finalizer]);
    }
  }

  private loopStatement(node: Node, state: State): void {
    const summaries = new Map<string, Summary>();
    const isFor = node.type === "for_statement";
    if (isFor) this.poison(this.evaluate(field(node, "right"), state));
    const repeated = [
      field(node, isFor ? "left" : "condition"),
      field(node, "body"),
    ];
    for (const name of repeated.flatMap((part) => [
      ...state.scope.boundIn(part),
    ])) {
      this.step();
      if (summaries.has(name)) continue;
      const initial = provenance(state.get(name) ?? unknown);
      summaries.set(name, {
        kind: "summary",
        children: initial === null ? [] : [initial],
        marks: new Set(),
        poisoned: false,
      });
    }
    const body = state.fork(summaries);
    for (const [name, taint] of summaries)
      body.names.set(name, {
        value: { kind: "other", taint },
        ever: undefined,
      });
    if (isFor) this.store(field(node, "left"), unknown, body);
    else this.evaluate(field(node, "condition"), body);
    this.block(field(node, "body"), body);
    const exit = state.fork();
    for (const [name, entry] of body.names) {
      this.step();
      if (entry.ever !== undefined)
        exit.bind(name, exit.joinValue(name, state.get(name), entry.ever));
    }
    const alternative = node.childForFieldName("alternative");
    const afterElse = exit.fork();
    if (alternative !== null) this.block(field(alternative, "body"), afterElse);
    state.join([state, exit, afterElse]);
  }

  private withStatement(node: Node, state: State): void {
    const closing = [];
    const isAsync = node.children.some((child) => child.type === "async");
    const clause = semanticChildren(node).find(
      (child) => child.type === "with_clause",
    )!;
    const items = semanticChildren(clause);
    const singletonList = items.length === 1 && clause.firstChild?.type !== "(";
    for (const item of items) {
      const { expression, target } = withItem(item, singletonList);

      const value = this.evaluate(expression, state);
      if (value.kind === "handle" && !isAsync) closing.push(value.handle);
      else this.poison(value);
      if (target !== null) this.store(target, isAsync ? unknown : value, state);
    }
    this.block(field(node, "body"), state);
    for (let i = closing.length - 1; i >= 0; i--) state.closed.add(closing[i]!);
  }

  private matchStatement(node: Node, state: State): void {
    for (const subject of node.childrenForFieldName("subject"))
      this.poison(this.evaluate(subject, state));
    const cases = field(node, "body").childrenForFieldName("alternative");
    const names = new Set<string>();
    for (const clause of cases) {
      for (const name of captures(clause)) names.add(this.name(name, state));
    }
    const ends = [state];
    for (const clause of cases) {
      const arm = state.fork();
      for (const name of names) arm.bind(name, unknown);
      const guard = clause.childForFieldName("guard");
      if (guard !== null) this.evaluate(semanticChildren(guard)[0]!, arm);
      this.block(field(clause, "consequence"), arm);
      ends.push(arm);
    }
    state.join(ends);
  }

  private block(node: Node, state: State): void {
    for (const child of semanticChildren(node)) this.statement(child, state);
  }

  private statement(node: Node, state: State): void {
    this.step();
    if (node.type === "ERROR" || node.hasError) {
      this.opaque(node, state, true);
      return;
    }
    if (treatment(node) !== "statement") throw unsupportedPython;
    switch (node.type) {
      case "function_definition":
      case "class_definition":
      case "decorated_definition":
        this.definition(node, state);
        break;
      case "if_statement":
        this.conditional(node, state);
        break;
      case "try_statement":
        this.tryStatement(node, state);
        break;
      case "for_statement":
      case "while_statement":
        this.loopStatement(node, state);
        break;
      case "with_statement":
        this.withStatement(node, state);
        break;
      case "match_statement":
        this.matchStatement(node, state);
        break;
      case "expression_statement": {
        const expression = semanticChildren(node)[0]!;
        if (
          expression.type === "assignment" ||
          expression.type === "augmented_assignment"
        )
          this.assignment(expression, state);
        else this.evaluate(expression, state);
        break;
      }
      case "delete_statement":
        this.store(semanticChildren(node)[0]!, undefined, state);
        break;
      case "assert_statement": {
        const [test, message] = semanticChildren(node);
        this.evaluate(test!, state);
        if (message !== undefined) {
          const fork = state.fork();
          this.poison(this.evaluate(message, fork));
          state.join([state, fork]);
        }
        break;
      }
      case "return_statement":
      case "raise_statement":
        for (const expression of semanticChildren(node))
          this.poison(this.evaluate(expression, state));
        break;
      case "type_alias_statement": {
        const { target } = typeAlias(node);
        if (target === null) throw unsupportedPython;
        state.bind(this.name(target, state), unknown);
        break;
      }
      case "import_statement":
      case "import_from_statement":
      case "future_import_statement":
        for (const { name } of importBindings(node, state.scope.classContext)) {
          const canonical = this.census.modeledImports.get(node.id)?.get(name);
          state.bind(
            name,
            canonical !== undefined && this.census.canonical(name) === canonical
              ? this.canonical(canonical)
              : unknown,
          );
        }
        break;
      case "break_statement":
      case "continue_statement":
      case "pass_statement":
      case "global_statement":
      case "nonlocal_statement":
        break;
      default:
        throw unsupportedPython;
    }
  }
}

export function analyzePythonScript(root: Node, source: string): FlowDocument {
  let sources: FlowSource[] = [];
  try {
    if (root.type !== "module" && root.type !== "ERROR")
      throw unsupportedPython;
    const census = buildCensus(root);
    if (census.gate === "ok")
      sources = new PythonAnalysis(census).run(root, source);
  } catch (error) {
    if (error !== budgetExhausted && error !== unsupportedPython) throw error;
  }
  return { language: "python", text: source, sources };
}
