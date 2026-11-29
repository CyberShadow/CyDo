import type { Node } from "web-tree-sitter";
import { supportsPythonField } from "./pythonGrammarShapes";

const dynamicBuiltins = new Set(["exec", "eval", "globals", "locals", "vars"]);
const targetPatterns = new Set([
  "pattern_list",
  "expression_list",
  "tuple_pattern",
  "list_pattern",
  "tuple",
  "list",
  "parenthesized_expression",
  "list_splat_pattern",
  "list_splat",
  "parenthesized_list_splat",
  "dictionary_splat_pattern",
  "as_pattern_target",
]);
export const unsupportedPython = new Error("Unsupported Python grammar shape");

export function field(node: Node, name: string): Node {
  const child = node.childForFieldName(name);
  if (
    child === null ||
    !supportsPythonField(node.type, name, {
      type: child.type,
      named: child.isNamed,
    })
  )
    throw unsupportedPython;
  return child;
}

export function semanticChildren(node: Node): Node[] {
  return node.namedChildren.filter((child) => child.type !== "comment");
}

export function isStarredExcept(clause: Node): boolean {
  return clause.children.some((child) => child.type === "*");
}

export function unparenthesized(node: Node): Node {
  while (node.type === "parenthesized_expression") {
    node = semanticChildren(node)[0]!;
  }
  return node;
}

export function withItem(item: Node, singletonList: boolean) {
  let value = field(item, "value");
  // A singleton with_clause can be parsed as an expression wrapper instead
  // of the parenthesized list alternative in the grammar.
  const parts = semanticChildren(value);
  if (
    singletonList &&
    parts.length === 1 &&
    (value.type === "tuple" ||
      (value.type === "parenthesized_expression" &&
        parts[0]!.type === "as_pattern"))
  )
    value = parts[0]!;
  const expression =
    value.type === "as_pattern" ? semanticChildren(value)[0]! : value;
  const target =
    value.type === "as_pattern"
      ? semanticChildren(field(value, "alias"))[0]!
      : null;
  return { expression, target };
}

export function typeAlias(node: Node) {
  const left = semanticChildren(field(node, "left"))[0];
  const [target, parameters] =
    left?.type === "generic_type" ? semanticChildren(left) : [left];
  return {
    target: target?.type === "identifier" ? target : null,
    parameters: parameters ?? null,
  };
}

export function captures(clause: Node): Node[] {
  const names: Node[] = [];
  const pending = semanticChildren(clause).filter(
    (part) => part.type === "case_pattern",
  );
  while (pending.length > 0) {
    const node = pending.pop()!;
    switch (node.type) {
      case "dotted_name":
        if (semanticChildren(node).length === 1) names.push(node);
        break;
      case "identifier":
        if (pythonName(node, null) !== "_") names.push(node);
        break;
      case "class_pattern":
      case "keyword_pattern":
        for (const child of semanticChildren(node).slice(1))
          pending.push(child);
        break;
      case "dict_pattern":
        for (const value of node.childrenForFieldName("value"))
          pending.push(value);
        for (const child of semanticChildren(node)) {
          if (child.type === "splat_pattern") pending.push(child);
        }
        break;
      case "case_pattern":
      case "union_pattern":
      case "tuple_pattern":
      case "list_pattern":
      case "splat_pattern":
      case "as_pattern":
        for (const child of semanticChildren(node)) pending.push(child);
        break;
    }
  }
  return names;
}

export function parameterNames(node: Node): Node[] {
  const names: Node[] = [];
  for (const child of semanticChildren(node)) {
    if (
      child.type === "default_parameter" ||
      child.type === "typed_default_parameter"
    ) {
      names.push(...targetLeaves(field(child, "name")));
    } else if (child.type === "typed_parameter") {
      names.push(...targetLeaves(semanticChildren(child)[0]!));
    } else {
      names.push(...targetLeaves(child));
    }
  }
  return names;
}

function isReference(node: Node, parent: Node): boolean {
  return (
    parent.type !== "dotted_name" &&
    parent.type !== "global_statement" &&
    parent.type !== "nonlocal_statement" &&
    parent.type !== "parameters" &&
    parent.type !== "lambda_parameters" &&
    !(
      parent.type === "typed_parameter" &&
      semanticChildren(parent)[0]?.id === node.id
    ) &&
    !(
      (parent.type === "default_parameter" ||
        parent.type === "typed_default_parameter") &&
      parent.childForFieldName("name")?.id === node.id
    ) &&
    parent.type !== "list_splat_pattern" &&
    parent.type !== "dictionary_splat_pattern" &&
    !(
      parent.type === "attribute" &&
      parent.childForFieldName("attribute")?.id === node.id
    ) &&
    !(
      parent.type === "keyword_argument" &&
      parent.childForFieldName("name")?.id === node.id
    )
  );
}

export function pythonName(node: Node, classContext: string | null): string {
  const name = node.text.normalize("NFKC");
  if (
    classContext !== null &&
    name.startsWith("__") &&
    !name.endsWith("__") &&
    !name.includes(".")
  ) {
    const owner = classContext.replace(/^_+/, "");
    if (owner) return "_" + owner + name;
  }
  return name;
}

export function* targetLeaves(target: Node): Generator<Node> {
  const pending = [target];
  while (pending.length) {
    const node = unparenthesized(pending.pop()!);
    if (targetPatterns.has(node.type)) {
      const children = semanticChildren(node);
      for (let i = children.length - 1; i >= 0; i--) pending.push(children[i]!);
    } else {
      yield node;
    }
  }
}

export type ModuleName = "os" | "os.path" | "pathlib";
export type ModeledFunction = "open" | "len" | "pathlib.Path" | "os.path.join";
type Canonical = ModuleName | ModeledFunction;
export const modules: ReadonlySet<string> = new Set<ModuleName>([
  "os",
  "os.path",
  "pathlib",
]);
const modeled: ReadonlySet<string> = new Set<Canonical>([
  ...(modules as ReadonlySet<ModuleName>),
  "open",
  "len",
  "pathlib.Path",
  "os.path.join",
]);

const comprehensions = new Set([
  "list_comprehension",
  "set_comprehension",
  "dictionary_comprehension",
  "generator_expression",
]);

const bindingNodes = {
  assignment: "assignment",
  augmented_assignment: "augmented-assignment",
  import_statement: "import",
  import_from_statement: "from-import",
  future_import_statement: "from-import",
  for_statement: "for",
  for_in_clause: "comprehension",
  with_item: "with",
  except_clause: "except",
  function_definition: "function",
  class_definition: "class",
  named_expression: "walrus",
  case_clause: "match",
  type_alias_statement: "type-alias",
} as const;

export const pythonBindingKinds = [...new Set(Object.values(bindingNodes))];
function bindingKind(node: Node): string | undefined {
  return bindingNodes[node.type as keyof typeof bindingNodes];
}

export class ScopeInfo {
  readonly implicit = new Set<string>();
  readonly parameters = new Set<string>();
  readonly counts = new Map<string, number>();
  readonly children: ScopeInfo[] = [];
  readonly freeOwners = new Map<string, ScopeInfo>();
  readonly escaping = new Set<string>();
  readonly unstable = new Set<string>();
  readonly declarations = new Map<string, "global" | "nonlocal">();
  readonly bindings: { start: number; name: string; clears: boolean }[] = [];

  constructor(
    readonly kind: "module" | "class" | "function",
    readonly classContext: string | null,
    readonly parent: ScopeInfo | null,
  ) {
    parent?.children.push(this);
    if (kind === "class") {
      for (const name of ["__module__", "__qualname__", "__firstlineno__"])
        this.implicit.add(name);
    }
  }

  *boundIn(node: Node, clearingOnly = false): Generator<string> {
    const bindings = this.bindings;
    let lo = 0;
    let hi = bindings.length;
    while (lo < hi) {
      const mid = Math.floor((lo + hi) / 2);
      if (bindings[mid]!.start < node.startIndex) lo = mid + 1;
      else hi = mid;
    }
    for (let i = lo; i < bindings.length; i++) {
      const binding = bindings[i]!;
      if (binding.start >= node.endIndex) break;
      if (!clearingOnly || binding.clears) yield binding.name;
    }
  }
}

function legacySyntax(
  node: Node,
):
  | "backtick-repr"
  | "legacy-comparison"
  | "long-integer"
  | "legacy-raise"
  | "classic-octal"
  | "unicode-raw"
  | "invalid-string-prefix"
  | "tuple-parameter"
  | null {
  switch (node.type) {
    case "string": {
      // Prefixes are recognized by the pinned external scanner, outside grammar.json.
      const opening = node.firstNamedChild?.text ?? "";
      if (opening.endsWith("`")) return "backtick-repr";
      const prefix = /^[a-z]*/i.exec(opening)![0].toLowerCase();
      if (prefix === "ur" || prefix === "ru") return "unicode-raw";
      return /^(?:r|u|b|br|rb|f|fr|rf|t|tr|rt)?$/.test(prefix)
        ? null
        : "invalid-string-prefix";
    }
    case "comparison_operator":
      return node
        .childrenForFieldName("operators")
        .some((op) => op.type === "<>")
        ? "legacy-comparison"
        : null;
    case "integer":
      if (/[Ll]$/.test(node.text)) return "long-integer";
      return /^0[0-9_]*[1-9][0-9_]*$/.test(node.text) ? "classic-octal" : null;
    case "parameters":
    case "lambda_parameters":
      return semanticChildren(node).some(
        (child) =>
          child.type === "tuple_pattern" ||
          child.childForFieldName("name")?.type === "tuple_pattern",
      )
        ? "tuple-parameter"
        : null;
    case "raise_statement":
      return semanticChildren(node)[0]?.type === "expression_list"
        ? "legacy-raise"
        : null;
    default:
      return null;
  }
}

type BindingOccurrence = "bind" | "clear" | "load-store";
type IdentifierOccurrence = BindingOccurrence | "load" | "other";

export type Census = {
  gate: "ok" | "disabled" | NonNullable<ReturnType<typeof legacySyntax>>;
  scopes: ReadonlyMap<number, ScopeInfo>;
  builtin(name: string): "open" | "len" | null;
  canonical(name: string, moduleOnly?: boolean): Canonical | null;
  modeledImports: ReadonlyMap<number, ReadonlyMap<string, Canonical>>;
  clobbered: ReadonlySet<string>;
  size: number;
  loopBreaks: ReadonlySet<number>;
  identifierOccurrence(node: Node, parent: Node | null): IdentifierOccurrence;
};

function importedName(node: Node, context: string | null): string {
  if (node.type !== "dotted_name") return pythonName(node, context);
  return semanticChildren(node)
    .map((child) => pythonName(child, null))
    .join(".");
}

export function* importBindings(node: Node, context: string | null) {
  const from = node.childForFieldName("module_name");
  const prefix =
    node.type === "future_import_statement"
      ? "__future__."
      : from === null
        ? ""
        : importedName(from, null) + ".";
  for (const item of node.childrenForFieldName("name")) {
    const nominal = item.childForFieldName("name") ?? item;
    const alias = item.childForFieldName("alias");
    const imported = importedName(nominal, null);
    const head =
      nominal.type === "dotted_name" ? semanticChildren(nominal)[0]! : nominal;
    const name = pythonName(alias ?? head, context);
    const canonical =
      prefix +
      (from === null && alias === null ? imported.split(".")[0]! : imported);
    yield {
      name,
      alias,
      canonical:
        modeled.has(canonical) && (from !== null || modeled.has(imported))
          ? (canonical as Canonical)
          : null,
    };
  }
}

function mutationRoute(node: Node, context: string | null): string[] {
  const route: string[] = [];
  let base = node;
  while (base.type === "attribute" || base.type === "subscript") {
    if (base.type === "attribute") {
      route.push(pythonName(field(base, "attribute"), context));
      base = unparenthesized(field(base, "object"));
    } else {
      route.length = 0;
      base = unparenthesized(field(base, "value"));
    }
  }
  return base.type === "identifier"
    ? [pythonName(base, context), ...route.reverse()]
    : [];
}

export function buildCensus(root: Node): Census {
  const module = new ScopeInfo("module", null, null);
  const scopes = new Map([[root.id, module]]);
  const globalCounts = new Map<string, number>();
  const imports = new Map<string, Canonical>();
  const modeledImports = new Map<number, Map<string, Canonical>>();
  const clobbers: string[][] = [];
  const refs = new Map<ScopeInfo, Set<string>>();
  const targets = new Map<number, BindingOccurrence>();
  const identifierOccurrence = (
    node: Node,
    parent: Node | null,
  ): IdentifierOccurrence =>
    targets.get(node.id) ??
    (parent === null || isReference(node, parent) ? "load" : "other");
  const clearedAliases = new Set<number>();
  const loopBreaks = new Set<number>();
  let disabled = root.type === "ERROR";
  let legacy: ReturnType<typeof legacySyntax> = null;
  let size = 0;
  type Visit = {
    node: Node;
    parent: Node | null;
    scope: ScopeInfo;
    walrusOwner: ScopeInfo;
    annotations: ScopeInfo;
    level: number;
    loop: number | null;
    error: boolean;
  };
  const pending: Visit[] = [
    {
      node: root,
      parent: null,
      scope: module,
      walrusOwner: module,
      annotations: module,
      level: 0,
      loop: null,
      error: false,
    },
  ];

  while (pending.length) {
    const {
      node,
      parent,
      scope,
      walrusOwner,
      annotations,
      level,
      loop,
      error: inherited,
    } = pending.pop()!;
    size++;
    if (node.type === "break_statement" && loop !== null) loopBreaks.add(loop);
    if (node.type === "try_statement") {
      const clauses = semanticChildren(node).filter(
        (clause) => clause.type === "except_clause",
      );
      const starred = clauses.filter(isStarredExcept);
      if (
        starred.length > 0 &&
        (starred.length !== clauses.length ||
          starred.some((clause) => clause.childForFieldName("value") === null))
      )
        throw unsupportedPython;
    }
    legacy ??= legacySyntax(node);
    const error =
      inherited ||
      node.type === "ERROR" ||
      ((parent?.type === "block" || parent?.type === "module") &&
        node.hasError);
    const context = scope.classContext;
    const regions = new Map<number, ScopeInfo>();
    const newFrames = new Set<number>();
    let annotationOwner = annotations;
    const at = node.startIndex;
    const bind = (name: string, into = scope, start = at, clears = false) => {
      into.counts.set(name, (into.counts.get(name) ?? 0) + 1);
      globalCounts.set(name, (globalCounts.get(name) ?? 0) + 1);
      into.bindings.push({ start, name, clears });
      if (into.kind === "class") {
        into.escaping.add(name);
        if (/^__.*__$/.test(name) && name !== "__init__") disabled = true;
      }
    };
    const bindTargets = (
      target: Node,
      occurrence: BindingOccurrence = "bind",
    ) => {
      for (const leaf of targetLeaves(target)) {
        if (leaf.type === "identifier") {
          targets.set(leaf.id, occurrence);
          bind(
            pythonName(leaf, context),
            scope,
            leaf.startIndex,
            occurrence === "clear",
          );
        } else {
          clobbers.push(mutationRoute(leaf, context));
        }
      }
    };
    const declareTypeParameters = (parameters: Node, owner: ScopeInfo) => {
      for (const parameter of semanticChildren(parameters)) {
        let name = semanticChildren(parameter)[0];
        if (name?.type === "constrained_type")
          name = semanticChildren(semanticChildren(name)[0]!)[0];
        if (name?.type === "splat_type") name = semanticChildren(name)[0];
        if (name?.type === "identifier") {
          targets.set(name.id, "bind");
          bind(pythonName(name, context), owner);
        }
      }
    };
    const region = (child: Node, nested: ScopeInfo) => {
      regions.set(child.id, nested);
      scopes.set(child.id, nested);
    };

    if (
      level > 100 ||
      node.type === "wildcard_import" ||
      node.type === "exec_statement" ||
      node.type === "print_statement"
    )
      disabled = true;
    if (error) {
      if (node.type === "identifier") bind(pythonName(node, context));
    } else if (comprehensions.has(node.type)) {
      const nested = new ScopeInfo("function", context, scope);
      const first = semanticChildren(node).find(
        (part) => part.type === "for_in_clause",
      )!;
      for (const child of semanticChildren(node)) region(child, nested);
      // The first iterable is evaluated in the enclosing frame.
      for (const child of first.childrenForFieldName("right"))
        scopes.set(child.id, scope);
    } else {
      switch (bindingKind(node) ?? node.type) {
        case "assignment":
        case "for":
        case "comprehension":
          bindTargets(field(node, "left"));
          break;
        case "augmented-assignment":
          bindTargets(field(node, "left"), "load-store");
          break;
        case "delete_statement":
          bindTargets(semanticChildren(node)[0]!, "clear");
          break;
        case "as_pattern_target":
          bindTargets(
            semanticChildren(node)[0]!,
            clearedAliases.has(node.id) ? "clear" : "bind",
          );
          break;
        case "walrus": {
          const target = field(node, "name");
          const owner = walrusOwner;
          const name = pythonName(target, context);
          targets.set(target.id, "bind");
          bind(name, owner);
          owner.unstable.add(name);
          owner.escaping.add(name);
          break;
        }
        case "function":
        case "class":
        case "lambda": {
          const name = node.childForFieldName("name");
          if (name !== null) {
            targets.set(name.id, "bind");
            bind(pythonName(name, context));
          }
          const typeParameters = node.childForFieldName("type_parameters");
          if (typeParameters !== null) {
            annotationOwner = new ScopeInfo("function", context, scope);
            declareTypeParameters(typeParameters, annotationOwner);
            region(typeParameters, annotationOwner);
          }
          const nested = new ScopeInfo(
            node.type === "class_definition" ? "class" : "function",
            node.type === "class_definition"
              ? pythonName(name!, null)
              : context,
            typeParameters === null ? scope : annotationOwner,
          );
          const body = field(node, "body");
          if (nested.kind === "class") {
            const [first] = semanticChildren(body);
            if (first?.type === "expression_statement") {
              const expressions = semanticChildren(first);
              if (
                expressions.length === 1 &&
                !first.children.some((child) => child.type === ",")
              ) {
                const literal = unparenthesized(expressions[0]!);
                const strings =
                  literal.type === "concatenated_string"
                    ? semanticChildren(literal)
                    : [literal];
                if (
                  strings.length > 0 &&
                  strings.every(
                    (part) =>
                      part.type === "string" &&
                      /^[ru]?['"]/i.test(part.firstChild?.text ?? ""),
                  )
                )
                  nested.implicit.add("__doc__");
              }
            }
          }
          region(body, nested);
          newFrames.add(body.id);
          const parameters = node.childForFieldName("parameters");
          if (parameters !== null) {
            for (const target of parameterNames(parameters)) {
              if (target.type !== "identifier") continue;
              targets.set(target.id, "bind");
              const name = pythonName(target, context);
              nested.parameters.add(name);
              bind(name, nested, body.startIndex);
            }
          }
          break;
        }
        case "global_statement":
        case "nonlocal_statement":
          for (const child of semanticChildren(node)) {
            const name = pythonName(child, context);
            scope.declarations.set(
              name,
              node.type === "global_statement" ? "global" : "nonlocal",
            );
            scope.unstable.add(name);
            scope.escaping.add(name);
            bind(name);
          }
          break;
        case "match":
          for (const target of captures(node)) {
            const leaf =
              target.type === "dotted_name"
                ? semanticChildren(target)[0]!
                : target;
            targets.set(leaf.id, "bind");
            bind(pythonName(leaf, context));
          }
          break;
        case "import":
        case "from-import": {
          for (const { name, alias, canonical } of importBindings(
            node,
            context,
          )) {
            if (alias !== null) targets.set(alias.id, "bind");
            bind(name);
            if (parent?.id === root.id && canonical !== null) {
              imports.set(name, canonical);
              let values = modeledImports.get(node.id);
              if (values === undefined)
                modeledImports.set(
                  node.id,
                  (values = new Map<string, Canonical>()),
                );
              values.set(name, canonical);
            }
          }
          break;
        }
        case "except": {
          const alias = node.childForFieldName("alias");
          if (alias !== null) bindTargets(alias, "clear");
          for (const value of node.childrenForFieldName("value")) {
            if (value.type === "as_pattern")
              clearedAliases.add(field(value, "alias").id);
          }
          break;
        }
        case "with":
          // Its alias is represented by an as_pattern_target descendant.
          break;
        case "type-alias": {
          const { target, parameters } = typeAlias(node);
          if (target !== null) bindTargets(target);
          const aliasScope = new ScopeInfo("function", context, scope);
          if (parameters !== null)
            declareTypeParameters(parameters, aliasScope);
          region(field(node, "left"), aliasScope);
          region(field(node, "right"), aliasScope);
          break;
        }
        case "identifier":
          if (identifierOccurrence(node, parent) === "load") {
            let names = refs.get(scope);
            if (names === undefined) refs.set(scope, (names = new Set()));
            names.add(pythonName(node, context));
          }
          break;
      }
      for (const child of semanticChildren(node)) {
        if (!regions.has(child.id) && child.type === "type") {
          const owner =
            parent?.type === "parameters" ||
            parent?.type === "lambda_parameters" ||
            node.type === "function_definition"
              ? annotationOwner
              : scope;
          region(child, new ScopeInfo("function", context, owner));
        }
      }
    }

    const loopBody =
      node.type === "for_statement" || node.type === "while_statement"
        ? node.childForFieldName("body")?.id
        : undefined;
    const children = semanticChildren(node);
    for (let i = children.length - 1; i >= 0; i--) {
      const child = children[i]!;
      pending.push({
        node: child,
        parent: node,
        walrusOwner: newFrames.has(child.id)
          ? regions.get(child.id)!
          : walrusOwner,
        annotations: annotationOwner,
        scope:
          regions.get(child.id) ??
          (node.type === "for_in_clause" ? scopes.get(child.id) : undefined) ??
          scope,
        level: level + Number(child.type === "block"),
        loop: newFrames.has(child.id)
          ? null
          : child.id === loopBody
            ? node.id
            : loop,
        error,
      });
    }
  }

  const visible = new Map<string, ScopeInfo[]>();
  const visits = [{ scope: module, exit: false }];
  while (visits.length > 0) {
    const { scope, exit } = visits.pop()!;
    if (exit) {
      for (const name of scope.counts.keys()) {
        if (!scope.declarations.has(name)) visible.get(name)!.pop();
      }
      continue;
    }
    const enclosing = (name: string) => visible.get(name)?.at(-1) ?? module;
    for (const [name, declaration] of scope.declarations) {
      const owner = declaration === "global" ? module : enclosing(name);
      owner.unstable.add(name);
      owner.escaping.add(name);
    }
    for (const name of refs.get(scope) ?? []) {
      const declaration = scope.declarations.get(name);
      const owner =
        declaration === "global"
          ? module
          : declaration === undefined &&
              (scope.counts.has(name) || scope.implicit.has(name))
            ? scope
            : enclosing(name);
      if (owner !== scope) {
        scope.freeOwners.set(name, owner);
        owner.escaping.add(name);
      }
      if (
        dynamicBuiltins.has(name) &&
        (scope.kind !== "function" || owner.kind !== "function")
      )
        disabled = true;
    }
    if (scope.kind === "function") {
      visits.push({ scope, exit: true });
      for (const name of scope.counts.keys()) {
        if (scope.declarations.has(name)) continue;
        let owners = visible.get(name);
        if (owners === undefined) visible.set(name, (owners = []));
        owners.push(scope);
      }
    }
    for (const child of scope.children)
      visits.push({ scope: child, exit: false });
  }
  const clobbered = new Set<string>();
  for (const [name, ...tail] of clobbers) {
    if (name === undefined) continue;
    const canonical = imports.get(name);
    if (canonical !== undefined) clobbered.add([canonical, ...tail].join("."));
  }
  return {
    gate: legacy ?? (disabled ? "disabled" : "ok"),
    scopes,
    size,
    loopBreaks,
    clobbered,
    modeledImports,
    identifierOccurrence,
    builtin(name) {
      return (name === "open" || name === "len") && !globalCounts.has(name)
        ? name
        : null;
    },
    canonical(name, moduleOnly) {
      // Deferred reads need builtin and import names that are stable across the script.
      const count = (moduleOnly ? module.counts : globalCounts).get(name) ?? 0;
      return count === 1 ? (imports.get(name) ?? null) : null;
    },
  };
}
