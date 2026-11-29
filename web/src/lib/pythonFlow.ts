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
  isStarredExcept,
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
type Handle = {
  readonly id: number;
  readonly path: string;
  readonly mode: OpenMode;
};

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
const unbound = Symbol("unbound");
type Binding = Value | typeof unbound | { kind: "maybe-unbound"; value: Value };

function valuePart(binding: Binding | undefined): Value | undefined {
  if (binding === undefined || binding === unbound) return undefined;
  return binding.kind === "maybe-unbound" ? binding.value : binding;
}

// Leaves group a small fixed number of slots to amortize branch visits
// during dense joins and patches. Null represents an empty subtree.
const leafWidth = 8;
type Tree<T> =
  | null
  | { values: readonly (T | undefined)[] }
  | { left: Tree<T>; right: Tree<T> };

function leftOf<T>(tree: Tree<T>): Tree<T> {
  return tree !== null && "left" in tree ? tree.left : null;
}

function rightOf<T>(tree: Tree<T>): Tree<T> {
  return tree !== null && "right" in tree ? tree.right : null;
}

function valuesOf<T>(tree: Tree<T>): readonly (T | undefined)[] {
  return tree !== null && "values" in tree ? tree.values : [];
}

class Slots<T> {
  constructor(
    readonly size: number,
    readonly step: () => void,
  ) {}

  build(values: readonly T[], start = 0, width = this.size): Tree<T> {
    if (start >= values.length) return null;
    if (width <= leafWidth)
      return { values: values.slice(start, start + width) };
    const half = width / 2;
    return {
      left: this.build(values, start, half),
      right: this.build(values, start + half, half),
    };
  }

  get(root: Tree<T>, slot: number): T | undefined {
    let width = this.size;
    while (root !== null && "left" in root) {
      this.step();
      width /= 2;
      if (slot < width) root = root.left;
      else {
        slot -= width;
        root = root.right;
      }
    }
    return valuesOf(root)[slot];
  }

  set(root: Tree<T>, slot: number, value: T, width = this.size): Tree<T> {
    this.step();
    if (width <= leafWidth) {
      const prior = valuesOf(root);
      if (prior[slot] === value) return root;
      const values = prior.slice();
      values[slot] = value;
      return { values };
    }
    const left = leftOf(root);
    const right = rightOf(root);
    const half = width / 2;
    return slot < half
      ? this.branch(root, null, this.set(left, slot, value, half), right)
      : this.branch(
          root,
          null,
          left,
          this.set(right, slot - half, value, half),
        );
  }

  update<U>(
    root: Tree<T>,
    updates: Map<number, U>,
    assign: (prior: T | undefined, value: U, slot: number) => T,
  ): Tree<T> {
    const entries = [...updates].sort(([a], [b]) => a - b);
    let next = 0;
    const visit = (tree: Tree<T>, start: number, width: number): Tree<T> => {
      this.step();
      const end = start + width;
      if (entries[next] === undefined || entries[next]![0] >= end) return tree;
      if (width <= leafWidth) {
        const prior = valuesOf(tree);
        let values: (T | undefined)[] | undefined;
        for (; next < entries.length && entries[next]![0] < end; next++) {
          this.step();
          const [slot, update] = entries[next]!;
          const index = slot - start;
          const value = assign(prior[index], update, slot);
          if (value !== prior[index]) (values ??= prior.slice())[index] = value;
        }
        return values === undefined ? tree : { values };
      }
      const half = width / 2;
      const left = visit(leftOf(tree), start, half);
      const right = visit(rightOf(tree), start + half, half);
      return this.branch(tree, null, left, right);
    };
    return visit(root, 0, this.size);
  }

  merge(
    a: Tree<T>,
    b: Tree<T>,
    combine: (a: T | undefined, b: T | undefined) => T | undefined,
    width = this.size,
    intersection = false,
  ): Tree<T> {
    this.step();
    if (a === b) return a;
    if (intersection && (a === null || b === null)) return null;
    if (width <= leafWidth) {
      const left = valuesOf(a);
      const right = valuesOf(b);
      const values = [];
      let sameA = true;
      let sameB = true;
      let empty = true;
      for (let i = 0; i < Math.max(left.length, right.length); i++) {
        this.step();
        const x = left[i];
        const y = right[i];
        const value =
          x === y
            ? x
            : intersection && (x === undefined || y === undefined)
              ? undefined
              : combine(x, y);
        sameA &&= value === x;
        sameB &&= value === y;
        empty &&= value === undefined;
        values.push(value);
      }
      if (sameA) return a;
      if (sameB) return b;
      return empty ? null : { values };
    }
    const half = width / 2;
    const left = this.merge(leftOf(a), leftOf(b), combine, half, intersection);
    const right = this.merge(
      rightOf(a),
      rightOf(b),
      combine,
      half,
      intersection,
    );
    return this.branch(a, b, left, right);
  }

  private branch(
    a: Tree<T>,
    b: Tree<T>,
    left: Tree<T>,
    right: Tree<T>,
  ): Tree<T> {
    if (left === null && right === null) return null;
    if (a !== null && "left" in a && a.left === left && a.right === right)
      return a;
    if (b !== null && "left" in b && b.left === left && b.right === right)
      return b;
    return { left, right };
  }
}

function capacity(size: number): number {
  return 2 ** Math.ceil(Math.log2(Math.max(1, size)));
}

class Frame {
  readonly slots = new Map<string, number>();
  readonly tree: Slots<Binding>;
  readonly log: { slot: number; binding: Binding }[] = [];
  readonly summaries = new Map<number, Summary>();
  readonly initial: Tree<Binding>;

  constructor(
    readonly analysis: PythonAnalysis,
    readonly scope: ScopeInfo,
  ) {
    const names = new Set([...scope.counts.keys(), ...scope.implicit]);
    this.tree = new Slots(capacity(names.size), () => {
      analysis.step();
    });
    const initial: Binding[] = [];
    for (const name of names) {
      this.slots.set(name, initial.length);
      initial.push(
        scope.implicit.has(name) ||
          scope.parameters.has(name) ||
          scope.declarations.has(name) ||
          (scope.kind === "module" && /^__.*__$/.test(name))
          ? unknown
          : unbound,
      );
    }
    this.initial = this.tree.build(initial);
  }

  slot(name: string): number {
    const index = this.slots.get(name);
    if (index === undefined)
      throw new Error(`Python census missing slot for ${name}`);
    return index;
  }

  combine = (a: Binding, b: Binding): Binding => {
    if (a === b) return a;
    const left = valuePart(a);
    const right = valuePart(b);
    const value =
      left === undefined
        ? right!
        : right === undefined
          ? left
          : this.analysis.joinValue(left, right);
    if (left !== a || right !== b) {
      if (left === value && a !== unbound && a.kind === "maybe-unbound")
        return a;
      if (right === value && b !== unbound && b.kind === "maybe-unbound")
        return b;
      return { kind: "maybe-unbound", value };
    }
    return value;
  };
}

class State {
  readonly deferred: boolean;

  constructor(
    readonly frame: Frame,
    readonly classGlobals: State | null = null,
    readonly classExecution: State | null = null,
    public env = frame.initial,
    public closed: Tree<true> = null,
  ) {
    this.deferred =
      classExecution !== null &&
      (classExecution.scope.kind === "function" || classExecution.deferred);
  }

  get scope(): ScopeInfo {
    return this.frame.scope;
  }

  get(name: string): Binding | undefined {
    const slot = this.frame.slots.get(name);
    return slot === undefined ? undefined : this.binding(slot);
  }

  binding(slot: number): Binding {
    const binding = this.frame.tree.get(this.env, slot);
    if (binding === undefined)
      throw new Error("Python flow slot has no binding");
    return binding;
  }

  preset(slot: number, binding: Binding): void {
    this.env = this.frame.tree.set(this.env, slot, binding);
  }

  isClosed(handle: Handle): boolean {
    return this.frame.analysis.handles.get(this.closed, handle.id) === true;
  }

  close(handle: Handle): void {
    this.closed = this.frame.analysis.handles.set(this.closed, handle.id, true);
  }

  bind(name: string, input: Binding | undefined): void {
    const slot = this.frame.slot(name);
    const binding = input ?? unbound;
    this.preset(slot, binding);
    this.frame.log.push({ slot, binding });
    const value = valuePart(binding);
    if (value === undefined) return;
    if (this.scope.escaping.has(name)) this.frame.analysis.poison(value);
    const summary = this.frame.summaries.get(slot);
    if (summary !== undefined) {
      const prov = provenance(value);
      if (prov !== null && prov !== summary) summary.children.push(prov);
    }
  }

  fork(): State {
    return new State(
      this.frame,
      this.classGlobals,
      this.classExecution,
      this.env,
      this.closed,
    );
  }

  join(branches: readonly State[]): void {
    const merge = (start: number, end: number): [Tree<Binding>, Tree<true>] => {
      if (end - start === 1)
        return [branches[start]!.env, branches[start]!.closed];
      const mid = start + Math.floor((end - start) / 2);
      const [left, leftClosed] = merge(start, mid);
      const [right, rightClosed] = merge(mid, end);
      return [
        this.frame.tree.merge(left, right, (a, b) =>
          this.frame.combine(a!, b!),
        ),
        this.frame.analysis.handles.merge(
          leftClosed,
          rightClosed,
          () => true,
          undefined,
          true,
        ),
      ];
    };
    [this.env, this.closed] = merge(0, branches.length);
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
  private spent = 0;
  private deadline = Infinity;
  private readonly marks: { node: ProvNode; key: string | typeof poisonKey }[] =
    [];
  private nextHandle = 0;
  readonly handles: Slots<true>;

  constructor(private readonly census: Census) {
    this.handles = new Slots(capacity(census.size + 1), () => {
      this.step();
    });
  }

  step(): void {
    if (this.deadline !== Infinity && ++this.spent > this.deadline)
      throw budgetExhausted;
  }

  mark(node: Prov, key: string | typeof poisonKey): void {
    if (node !== null) this.marks.push({ node, key });
  }

  private flushMarks(): void {
    const apply = (node: ProvNode, key: string | typeof poisonKey) => {
      const pending = [node];
      while (pending.length > 0) {
        const current = pending.pop()!;
        if (key !== poisonKey && current.kind === "summary")
          throw new Error("Loop summary used as exact provenance");
        if (current.poisoned) continue;
        if (key !== poisonKey) {
          if (current.marks.has(key)) continue;
          current.marks.add(key);
          if (current.marks.size <= 64) {
            if (current.kind === "union") pending.push(current.a, current.b);
            continue;
          }
          // Every descendant is reachable from all 65 keys as well.
          apply(current, poisonKey);
          continue;
        }
        current.poisoned = true;
        current.marks.clear();
        if (current.kind === "union") pending.push(current.a, current.b);
        if (current.kind === "summary")
          for (const child of current.children) pending.push(child);
      }
    };
    for (const { node, key } of this.marks)
      if (key === poisonKey) apply(node, key);
    for (const { node, key } of this.marks)
      if (key !== poisonKey) apply(node, key);
  }

  poison(value: Value): void {
    this.mark(provenance(value), poisonKey);
  }

  joinValue(a: Value, b: Value): Value {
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
    const left = provenance(a);
    const right = provenance(b);
    // Only the text alternative loses exact provenance in a mixed join.
    if (a.kind === "text") this.mark(left, poisonKey);
    if (b.kind === "text") this.mark(right, poisonKey);
    return { kind: "other", taint: union(left, right) };
  }

  run(root: Node, source: string): FlowSource[] {
    this.block(
      root,
      new State(new Frame(this, this.census.scopes.get(root.id)!)),
    );
    this.flushMarks();
    return this.literals
      .filter((literal) => !literal.poisoned && literal.marks.size > 0)
      .map(({ ref, marks }) => literalSource(ref, marks, source))
      .sort((a, b) => a.span.start - b.span.start);
  }

  private name(node: Node, state: State): string {
    return pythonName(node, state.scope.classContext);
  }

  private opaque(
    node: Node,
    state: State,
    mayClear?: ReadonlySet<string>,
  ): void {
    const pending: { part: Node; parent: Node | null }[] = [
      { part: node, parent: null },
    ];
    while (pending.length > 0) {
      this.step();
      const { part, parent } = pending.pop()!;
      if (part.type === "identifier") {
        const occurrence = this.census.identifierOccurrence(part, parent);
        if (occurrence === "load" || occurrence === "load-store") {
          const name = this.name(part, state);
          this.poison(this.read(state, name));
          if (mayClear?.has(name)) {
            const fallback = this.classFallback(state, name);
            if (fallback !== undefined) this.poison(fallback);
          }
        }
      }
      for (const child of semanticChildren(part))
        pending.push({ part: child, parent: part });
    }
  }

  private canonical(name: string): Value {
    for (
      let end = name.indexOf(".");
      end !== -1;
      end = name.indexOf(".", end + 1)
    ) {
      this.step();
      if (this.census.clobbered.has(name.slice(0, end))) return unknown;
    }
    if (this.census.clobbered.has(name)) return unknown;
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

  private classFallback(state: State, name: string): Value | undefined {
    const owner = state.scope.freeOwners.get(name);
    if (owner?.kind === "function") {
      for (
        let defining = state.classExecution;
        defining !== null;
        defining = defining.classExecution
      ) {
        if (defining.scope === owner) return this.read(defining, name);
      }
      return unknown;
    }
    const globals = state.classGlobals;
    if (globals === null) return this.canonicalName(name);
    const count = globals.scope.counts.get(name) ?? 0;
    // A deferred class body reads globals at call time.
    if (state.deferred && count > 1) return unknown;
    const binding = globals.get(name);
    if (
      !builtinNames.has(name) &&
      !globals.scope.unstable.has(name) &&
      (binding === undefined || binding === unbound) &&
      (!state.deferred || count === 0)
    )
      return undefined;
    return this.read(globals, name, true);
  }

  private load(node: Node, state: State): Value {
    return this.read(state, this.name(node, state));
  }

  private canonicalName(name: string, moduleOnly = false): Value {
    const known = builtinNames.has(name)
      ? this.census.builtin(name)
      : this.census.canonical(name, moduleOnly);
    return known === null ? unknown : this.canonical(known);
  }

  private read(
    state: State,
    name: string,
    moduleOnly = false,
    binding = state.get(name),
  ): Value {
    if (state.scope.unstable.has(name)) return unknown;
    if (
      binding !== undefined &&
      binding !== unbound &&
      binding.kind !== "maybe-unbound"
    )
      return binding;
    const value = valuePart(binding);
    let fallback: Value | undefined;
    switch (state.scope.kind) {
      case "class":
        fallback = this.classFallback(state, name);
        break;
      case "module":
        if (builtinNames.has(name) || binding === undefined)
          fallback = this.canonicalName(name, moduleOnly);
        break;
      case "function":
        if (binding === undefined)
          fallback = this.canonicalName(name, moduleOnly);
        break;
    }
    if (value === undefined) return fallback ?? unknown;
    return fallback === undefined ? value : this.joinValue(value, fallback);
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
        : { kind: "handle", handle: { id: this.nextHandle++, path, mode } };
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
        state.close(receiver.handle);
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
        next(
          body,
          new State(new Frame(this, this.census.scopes.get(body.id)!)),
        );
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
      if (this.read(state, name).kind === "path" && state.frame.slots.has(name))
        state.bind(name, unknown);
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
    const frame = new State(
      new Frame(this, scope),
      state.scope.kind === "module" ? state : state.classGlobals,
      scope.kind === "class" ? state : null,
    );
    if (scope.kind === "class") frame.closed = state.closed;
    this.block(body, frame);
    if (scope.kind === "class") state.closed = frame.closed;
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

  private exceptionEdge(before: State, since: number): State {
    const { log, combine, tree } = before.frame;
    const values = new Map<number, Binding>();
    const edge = before.fork();
    for (let i = since; i < log.length; i++) {
      this.step();
      const { slot, binding } = log[i]!;
      const prior = values.get(slot);
      values.set(slot, prior === undefined ? binding : combine(prior, binding));
    }
    edge.env = tree.update(before.env, values, (prior, history) =>
      combine(prior!, history),
    );
    return edge;
  }

  private exceptionHandler(clause: Node, entry: State): [State, State] {
    const since = entry.frame.log.length;
    const handler = entry.fork();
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
    const edge = this.exceptionEdge(entry, since);
    // CPython clears exception aliases on both normal and exceptional exit.
    for (const target of aliases) {
      this.store(target, undefined, handler);
      this.store(target, undefined, edge);
    }
    return [handler, edge];
  }

  private tryStatement(node: Node, state: State): void {
    const since = state.frame.log.length;
    const body = state.fork();
    this.block(field(node, "body"), body);
    const handlerEntry = this.exceptionEdge(state, since);
    const ends: State[] = [];
    const exceptional: State[] = [];
    let starredExit: State | undefined;
    let normal = body;
    let finallyBody: Node | undefined;
    for (const clause of semanticChildren(node)) {
      if (clause.type === "except_clause") {
        const entry = starredExit ?? handlerEntry;
        const [handler, edge] = this.exceptionHandler(clause, entry);
        if (isStarredExcept(clause)) {
          starredExit = entry.fork();
          starredExit.join([entry, handler, edge]);
        } else {
          ends.push(handler);
          exceptional.push(edge);
        }
      } else if (clause.type === "else_clause") {
        const elseSince = state.frame.log.length;
        normal = body.fork();
        this.block(field(clause, "body"), normal);
        exceptional.push(this.exceptionEdge(body, elseSince));
      } else if (clause.type === "finally_clause") {
        finallyBody = semanticChildren(clause)[0]!;
      }
    }
    if (starredExit !== undefined) ends.push(starredExit);
    else exceptional.unshift(handlerEntry);
    if (finallyBody === undefined) state.join([normal, ...ends]);
    else {
      const finalizer = state.fork();
      finalizer.join([body, normal, ...ends, ...exceptional]);
      this.block(finallyBody, finalizer);
      state.join([finalizer]);
    }
  }

  private loopStatement(node: Node, state: State): void {
    const isFor = node.type === "for_statement";
    if (isFor) this.poison(this.evaluate(field(node, "right"), state));
    const repeated = [
      field(node, isFor ? "left" : "condition"),
      field(node, "body"),
    ];
    const body = state.fork();
    const { summaries, log } = state.frame;
    const previous = new Map<number, Summary | undefined>();
    const bound = new Map<number, string>();
    const clears = new Set<string>();
    const since = log.length;
    try {
      for (const part of repeated) {
        for (const name of state.scope.boundIn(part)) {
          this.step();
          bound.set(state.frame.slot(name), name);
        }
        for (const name of state.scope.boundIn(part, true)) clears.add(name);
      }
      body.env = state.frame.tree.update(
        state.env,
        bound,
        (prior, name, slot) => {
          const initial = provenance(this.read(state, name, false, prior));
          const summary: Summary = {
            kind: "summary",
            children: initial === null ? [] : [initial],
            marks: new Set(),
            poisoned: false,
          };
          const outer = summaries.get(slot);
          previous.set(slot, outer);
          outer?.children.push(summary);
          summaries.set(slot, summary);
          const preset: Value = { kind: "other", taint: summary };
          return clears.has(name) || prior !== valuePart(prior)
            ? state.frame.combine(unbound, preset)
            : preset;
        },
      );
      if (isFor) this.store(field(node, "left"), unknown, body);
      else this.evaluate(field(node, "condition"), body);
      this.block(field(node, "body"), body);
    } finally {
      for (const [slot, outer] of previous) {
        if (outer === undefined) summaries.delete(slot);
        else summaries.set(slot, outer);
      }
    }
    const exit = this.exceptionEdge(state, since);
    const alternative = node.childForFieldName("alternative");
    if (alternative === null) {
      state.join([exit]);
    } else {
      const afterElse = exit.fork();
      this.block(field(alternative, "body"), afterElse);
      state.join(
        this.census.loopBreaks.has(node.id) ? [exit, afterElse] : [afterElse],
      );
    }
  }

  private withStatement(node: Node, state: State): void {
    const closing: Handle[] = [];
    let definiteCloses = 0;
    let body = state;
    let since = 0;
    const isAsync = node.children.some((child) => child.type === "async");
    const clause = semanticChildren(node).find(
      (child) => child.type === "with_clause",
    )!;
    const items = semanticChildren(clause);
    const singletonList = items.length === 1 && clause.firstChild?.type !== "(";
    for (const item of items) {
      const { expression, target } = withItem(item, singletonList);

      const value = this.evaluate(expression, body);
      if (value.kind === "handle" && !isAsync) closing.push(value.handle);
      else {
        this.poison(value);
        if (body === state) {
          // This manager may suppress failures in its target, later managers or the body.
          definiteCloses = closing.length;
          since = state.frame.log.length;
          body = state.fork();
        }
      }
      if (target !== null) this.store(target, isAsync ? unknown : value, body);
    }
    this.block(field(node, "body"), body);
    for (const handle of closing) body.close(handle);
    if (body !== state) {
      const edge = this.exceptionEdge(state, since);
      for (let i = 0; i < definiteCloses; i++) edge.close(closing[i]!);
      state.join([body, edge]);
    }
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
    const entry = state.fork();
    for (const name of names) entry.bind(name, unknown);
    for (const clause of cases) {
      const arm = entry.fork();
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
    const parent = this.deadline;
    const start = this.spent;
    const allowance = 64 * node.descendantCount;
    const snapshot = state.fork();
    const since = state.frame.log.length;
    const literalStart = this.literals.length;
    const markStart = this.marks.length;
    this.deadline = Math.min(parent, this.spent + allowance);
    try {
      this.walkStatement(node, state);
    } catch (error) {
      if (error !== budgetExhausted || this.spent > parent) throw error;
      this.deadline = Infinity;
      // Discarded work must not charge the enclosing statements' allowances.
      this.spent = start;
      state.env = snapshot.env;
      state.closed = snapshot.closed;
      state.frame.log.length = since;
      for (let i = markStart; i < this.marks.length; i++)
        this.marks[i]!.key = poisonKey;
      for (let i = literalStart; i < this.literals.length; i++)
        this.mark(this.literals[i]!, poisonKey);
      this.invalidateStatement(node, state, {
        kind: "maybe-unbound",
        value: unknown,
      });
    } finally {
      this.deadline = parent;
    }
  }

  private invalidateStatement(
    node: Node,
    state: State,
    binding: Binding = unknown,
  ): void {
    const mayClear =
      binding !== unbound &&
      binding.kind === "maybe-unbound" &&
      state.scope.kind === "class"
        ? new Set(state.scope.boundIn(node, true))
        : undefined;
    this.opaque(node, state, mayClear);
    for (const name of new Set(state.scope.boundIn(node)))
      state.bind(name, binding);
  }

  private walkStatement(node: Node, state: State): void {
    this.step();
    if (node.type === "ERROR" || node.hasError) {
      this.invalidateStatement(node, state);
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
    if (error !== unsupportedPython) throw error;
  }
  return { language: "python", text: source, sources };
}
