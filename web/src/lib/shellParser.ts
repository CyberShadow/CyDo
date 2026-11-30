import { AsyncLruCache } from "./asyncLruCache";
import { Parser, type Node, type Tree } from "web-tree-sitter";
import {
  loadTreeSitterLanguage,
  requireTreeSitterAssets,
} from "./treeSitterRuntime";
import {
  simplifyProjectionPoints,
  type SourceProjection,
  type SourceProjectionPoint,
  type SourceSpan,
} from "./sourceTree";

type ParsedShellSpan = SourceSpan;
type ParsedShellProjectionPoint = SourceProjectionPoint;

type ParsedShellProjection = SourceProjection & Readonly<{ span: SourceSpan }>;

type ParsedShellWordSyntax =
  | "word"
  | "raw_string"
  | "string"
  | "concatenation"
  | "synthetic";

type ParsedShellNonLiteralReason =
  | "unsafe_unquoted"
  | "dynamic_child"
  | "unsupported_node"
  | "invalid_quoting";

type ParsedShellPayloadQuoteKind = "single" | "double" | "projected";

type ParsedShellWord =
  | Readonly<{
      kind: "literal";
      syntax: ParsedShellWordSyntax;
      rawSpan: ParsedShellSpan;
      value: string;
      projection: ParsedShellProjection;
      quoteKind: ParsedShellPayloadQuoteKind | null;
    }>
  | Readonly<{
      kind: "nonliteral";
      syntax: string;
      rawSpan: ParsedShellSpan;
      reason: ParsedShellNonLiteralReason;
      nodeTypes: readonly string[];
    }>;

type ParsedShellRedirectDescriptor = Readonly<{
  kind: "number";
  value: string;
  rawSpan: ParsedShellSpan;
}>;

type ParsedShellArgument = Readonly<{
  word: ParsedShellWord;
  synthetic: boolean;
}>;

const assignmentIdentifier = /^[A-Za-z_][A-Za-z0-9_]*$/;

type ParsedShellAssignment = Readonly<{
  span: ParsedShellSpan;
  name: string;
  nameSpan: ParsedShellSpan;
  nameKind: "identifier" | "nonliteral";
  operator: "=" | "+=";
  value: ParsedShellWord | null;
}>;

export type ParsedShellCommandId = number;
export type ParsedShellRedirectId = number;

export type ParsedShellOperator = Readonly<{
  kind: "and" | "or" | "pipe" | "pipe_stderr";
  text: "&&" | "||" | "|" | "|&";
  span: ParsedShellSpan;
}>;

type ParsedShellBoundary = Readonly<{
  kind: "newline" | "semicolon" | "background" | "case";
  text: "\n" | "\r\n" | ";" | "&" | ";;";
  span: ParsedShellSpan;
}>;

type ParsedShellFileRedirectOperator =
  | "<"
  | ">"
  | ">>"
  | "&>"
  | "&>>"
  | "<&"
  | ">&"
  | ">|";

type ParsedShellFileRedirect = Readonly<{
  kind: "file";
  id: ParsedShellRedirectId;
  ownerId: ParsedShellCommandId;
  span: ParsedShellSpan;
  operator: ParsedShellFileRedirectOperator;
  operatorSpan: ParsedShellSpan;
  descriptor: ParsedShellRedirectDescriptor | null;
  destination: ParsedShellWord | null;
}>;

type ParsedShellHereStringRedirect = Readonly<{
  kind: "herestring";
  id: ParsedShellRedirectId;
  ownerId: ParsedShellCommandId;
  span: ParsedShellSpan;
  operator: "<<<";
  operatorSpan: ParsedShellSpan;
  descriptor: ParsedShellRedirectDescriptor | null;
  value: ParsedShellWord;
}>;

export type ParsedShellHeredocRedirect = Readonly<{
  kind: "heredoc";
  id: ParsedShellRedirectId;
  ownerId: ParsedShellCommandId;
  span: ParsedShellSpan;
  descriptor: ParsedShellRedirectDescriptor | null;
  operator: "<<";
  operatorSpan: ParsedShellSpan;
  headerSpan: ParsedShellSpan;
  headerLineBreakSpan: ParsedShellSpan;
  delimiter: Readonly<{
    value: string;
    rawSpan: ParsedShellSpan;
    quoted: boolean;
  }>;
  rawBodySpan: ParsedShellSpan;
  contentSpan: ParsedShellSpan;
  terminatorSpan: ParsedShellSpan;
  header: Readonly<{
    arguments: readonly ParsedShellArgument[];
  }>;
  nestedRedirectIds: readonly ParsedShellRedirectId[];
}>;

export type ParsedShellRedirect =
  | ParsedShellFileRedirect
  | ParsedShellHereStringRedirect
  | ParsedShellHeredocRedirect;

export type ParsedShellCommand = Readonly<{
  id: ParsedShellCommandId;
  span: ParsedShellSpan;
  name: ParsedShellWord;
  assignments: readonly ParsedShellAssignment[];
  arguments: readonly ParsedShellArgument[];
  redirectIds: readonly ParsedShellRedirectId[];
}>;

export type ParsedShellUnit =
  | Readonly<{
      kind: "assignments";
      span: ParsedShellSpan;
      assignments: readonly ParsedShellAssignment[];
    }>
  | Readonly<{
      kind: "program";
      span: ParsedShellSpan;
      children: readonly ParsedShellUnit[];
      boundaries: readonly ParsedShellBoundary[];
    }>
  | Readonly<{
      kind: "list" | "pipeline";
      span: ParsedShellSpan;
      children: readonly ParsedShellUnit[];
      operators: readonly ParsedShellOperator[];
    }>
  | Readonly<{
      kind: "redirected_statement";
      span: ParsedShellSpan;
      body: ParsedShellUnit;
      redirectIds: readonly ParsedShellRedirectId[];
    }>
  | Readonly<{
      kind: "command";
      span: ParsedShellSpan;
      commandId: ParsedShellCommandId;
    }>
  | Readonly<{
      kind: "opaque";
      span: ParsedShellSpan;
      nodeType: string;
      reason: "unsupported_construct" | "control_body";
    }>;

export type ParsedShellDocument = Readonly<{
  source: string;
  program: Extract<ParsedShellUnit, { kind: "program" }>;
  commands: readonly ParsedShellCommand[];
  redirects: readonly ParsedShellRedirect[];
}>;

export type ParseResult =
  | Readonly<{ ok: true; document: ParsedShellDocument }>
  | Readonly<{ ok: false; reason: "parser_initialization_failed" }>
  | Readonly<{
      ok: false;
      reason: "unsafe_shell_syntax";
      issue: "error_node" | "missing_node";
      span: ParsedShellSpan;
      completePrefix: ParsedShellDocument | null;
    }>
  | Readonly<{
      ok: false;
      reason: "unsafe_shell_syntax";
      issue:
        | "no_tree"
        | "word_boundary"
        | "signed_descriptor"
        | "heredoc_operator";
      span: ParsedShellSpan;
    }>
  | Readonly<{
      ok: false;
      reason: "invalid_heredoc";
      issue: "incomplete";
      span: ParsedShellSpan;
      completePrefix: ParsedShellDocument | null;
    }>
  | Readonly<{
      ok: false;
      reason: "invalid_heredoc";
      issue:
        | "same_line"
        | "indented"
        | "unsupported_delimiter"
        | "missing_owner"
        | "terminator_mismatch";
      span: ParsedShellSpan;
    }>;

export function preloadShellParser(): void {
  requireTreeSitterAssets();
  const initialization = getInitialization();
  if (preloadReported) return;
  preloadReported = true;
  void initialization.catch((error: unknown) => {
    console.error("Failed to preload shell parser", error);
  });
}

export function loadParsedShellDocument(source: string): Promise<ParseResult> {
  requireTreeSitterAssets();
  return parsedDocumentCache.load(source, () => parseSource(source));
}

export function getCachedParsedShellDocument(
  source: string,
): ParseResult | undefined {
  requireTreeSitterAssets();
  return parsedDocumentCache.peek(source);
}

const parsedDocumentCache = new AsyncLruCache<ParseResult>(8);
let initializationPromise: Promise<void> | undefined;
let initializedParser: Parser | undefined;
let preloadReported = false;

function getInitialization(): Promise<void> {
  return (initializationPromise ??= initializeParser());
}

async function initializeParser(): Promise<void> {
  const language = await loadTreeSitterLanguage("bash");
  const parser = new Parser();
  parser.setLanguage(language);
  initializedParser = parser;
}

function nodeSpan(node: Node): ParsedShellSpan {
  return { start: node.startIndex, end: node.endIndex };
}

function sourceSpan(
  source: string,
  start: number,
  end: number,
): ParsedShellSpan {
  if (start < 0 || end < start || end > source.length)
    throw new Error("invalid shell source span");
  return { start, end };
}

function projection(
  span: ParsedShellSpan,
  points: readonly ParsedShellProjectionPoint[],
  childLength: number,
): ParsedShellProjection {
  const result: ParsedShellProjection = { span, points: [...points] };
  assertProjection(result, childLength);
  return result;
}

function assertProjection(
  value: ParsedShellProjection,
  childLength: number,
): void {
  if (value.points.length === 0) throw new Error("empty shell projection");
  if (value.points[0]!.child !== 0 || value.points[0]!.parent !== 0)
    throw new Error("invalid shell projection origin");
  for (let i = 1; i < value.points.length; i++) {
    const previous = value.points[i - 1]!;
    const current = value.points[i]!;
    if (current.child <= previous.child || current.parent <= previous.parent)
      throw new Error("non-increasing shell projection");
  }
  const last = value.points[value.points.length - 1]!;
  if (
    last.child !== childLength ||
    last.parent !== value.span.end - value.span.start
  )
    throw new Error("shell projection exceeds source span");
}

type LiteralWord = Extract<ParsedShellWord, { kind: "literal" }>;

type WordDecode =
  | LiteralWord
  | Extract<ParsedShellWord, { kind: "nonliteral" }>;

function literalWord(
  syntax: ParsedShellWordSyntax,
  rawSpan: ParsedShellSpan,
  value: string,
  projectionSpan: ParsedShellSpan,
  points: readonly ParsedShellProjectionPoint[],
  quoteKind: ParsedShellPayloadQuoteKind | null = null,
): LiteralWord {
  const simplified = simplifyProjectionPoints(points);
  return {
    kind: "literal",
    syntax,
    rawSpan,
    value,
    projection: projection(projectionSpan, simplified, value.length),
    quoteKind,
  };
}

function nonliteralWord(
  syntax: string,
  rawSpan: ParsedShellSpan,
  reason: ParsedShellNonLiteralReason,
  nodeTypes: readonly string[],
): Extract<ParsedShellWord, { kind: "nonliteral" }> {
  return { kind: "nonliteral", syntax, rawSpan, reason, nodeTypes };
}

function composeLiteralWords(
  words: readonly LiteralWord[],
  source: string,
  rawSpan: ParsedShellSpan,
  quoteKind: ParsedShellPayloadQuoteKind = "projected",
): WordDecode {
  const contributing = words.filter((word) => word.value.length > 0);
  if (contributing.length === 0)
    return nonliteralWord("concatenation", rawSpan, "invalid_quoting", [
      "concatenation",
    ]);
  const first = contributing[0]!;
  const last = contributing[contributing.length - 1]!;
  const projectionStart = first.projection.span.start;
  const projectionEnd = last.projection.span.end;
  const points: SourceProjectionPoint[] = [{ child: 0, parent: 0 }];
  let childOffset = 0;
  for (let partIndex = 0; partIndex < contributing.length; partIndex++) {
    const part = contributing[partIndex]!;
    for (const point of part.projection.points) {
      const child = childOffset + point.child;
      const parent =
        part.projection.span.start - projectionStart + point.parent;
      if (child > points[points.length - 1]!.child)
        points.push({ child, parent });
    }
    if (partIndex + 1 < contributing.length) {
      const next = contributing[partIndex + 1]!;
      points[points.length - 1]!.parent =
        next.syntax === "word" && next.quoteKind === "single"
          ? next.projection.span.start - projectionStart
          : part.syntax === "string" && next.syntax === "raw_string"
            ? next.projection.span.start - projectionStart
            : part.syntax === "word" && part.quoteKind === "single"
              ? part.projection.span.end - projectionStart
              : part.projection.span.end - projectionStart;
    }
    childOffset += part.value.length;
  }
  const endpoint = projectionEnd - projectionStart;
  points[points.length - 1]!.parent = endpoint;
  return literalWord(
    "concatenation",
    rawSpan,
    contributing.map((word) => word.value).join(""),
    sourceSpan(source, projectionStart, projectionEnd),
    points,
    quoteKind,
  );
}

function decodeEscapedContent(
  value: string,
  parentStart: number,
  doubleQuoted: boolean,
): { value: string; points: ParsedShellProjectionPoint[] } | null {
  let decoded = "";
  const points: SourceProjectionPoint[] = [{ child: 0, parent: 0 }];
  for (let i = 0; i < value.length; i++) {
    const character = value[i]!;
    if (character !== "\\") {
      decoded += character;
      points.push({
        child: decoded.length,
        parent: parentStart + i + 1,
      });
      continue;
    }
    const next = value[i + 1];
    if (next === undefined) return null;
    if (next === "\n") {
      i++;
      continue;
    }
    if (next === "\r" && value[i + 2] === "\n") {
      i += 2;
      continue;
    }
    if (
      !doubleQuoted ||
      next === '"' ||
      next === "\\" ||
      next === "$" ||
      next === "`"
    ) {
      decoded += next;
      i++;
      points.push({
        child: decoded.length,
        parent: parentStart + i + 1,
      });
      continue;
    }
    decoded += "\\";
    points.push({
      child: decoded.length,
      parent: parentStart + i + 1,
    });
  }
  const last = points[points.length - 1]!;
  if (last.child === decoded.length) last.parent = parentStart + value.length;
  else
    points.push({
      child: decoded.length,
      parent: parentStart + value.length,
    });
  return { value: decoded, points };
}

function isEscapedBareWord(value: string): boolean {
  let decodedLength = 0;
  for (let i = 0; i < value.length; i++) {
    const character = value[i]!;
    if (character === "\\") {
      const next = value[i + 1];
      if (next === undefined) return false;
      if (next === "\n") {
        i++;
        continue;
      }
      if (next === "\r" && value[i + 2] === "\n") {
        i += 2;
        continue;
      }
      decodedLength++;
      i++;
      continue;
    }
    const allowed =
      decodedLength === 0
        ? /^[A-Za-z0-9_./:@%+=,\u0080-\uFFFF-]$/.test(character)
        : /^[A-Za-z0-9_./:@%+=,\u0080-\uFFFF~-]$/.test(character);
    if (!allowed) return false;
    decodedLength++;
  }
  return decodedLength > 0;
}

function decodeWordNode(
  node: Node,
  source: string,
  allowApostropheBridge = false,
  bridgeProjectionSpan: ParsedShellSpan | null = null,
  allowStaticNumber = false,
): WordDecode {
  const rawSpan = nodeSpan(node);
  const raw = source.slice(rawSpan.start, rawSpan.end);
  if (node.type === "word") {
    if (allowApostropheBridge && raw === "\\'") {
      if (bridgeProjectionSpan === null)
        throw new Error("apostrophe bridge span invariant");
      return literalWord(
        "word",
        rawSpan,
        "'",
        bridgeProjectionSpan,
        [
          { child: 0, parent: 0 },
          {
            child: 1,
            parent: bridgeProjectionSpan.end - bridgeProjectionSpan.start,
          },
        ],
        "single",
      );
    }
    if (
      !/^[A-Za-z0-9_./:@%+=,\u0080-\uFFFF-][A-Za-z0-9_./:@%+=,\u0080-\uFFFF~-]*$/.test(
        raw,
      )
    ) {
      if (!raw.includes("\\"))
        return nonliteralWord("word", rawSpan, "unsafe_unquoted", []);
      if (!isEscapedBareWord(raw))
        return nonliteralWord("word", rawSpan, "unsafe_unquoted", []);
      const decoded = decodeEscapedContent(raw, 0, false);
      if (decoded !== null)
        return literalWord(
          "word",
          rawSpan,
          decoded.value,
          rawSpan,
          decoded.points,
          "projected",
        );
      return nonliteralWord("word", rawSpan, "unsafe_unquoted", []);
    }
    return literalWord(
      "word",
      rawSpan,
      raw,
      rawSpan,
      [
        { child: 0, parent: 0 },
        { child: raw.length, parent: raw.length },
      ],
      "projected",
    );
  }

  if (node.type === "raw_string") {
    if (raw.length < 2 || !(raw.startsWith("'") && raw.endsWith("'")))
      return nonliteralWord("raw_string", rawSpan, "invalid_quoting", [
        node.type,
      ]);
    const contentSpan = sourceSpan(source, rawSpan.start + 1, rawSpan.end - 1);
    const points: SourceProjectionPoint[] = [{ child: 0, parent: 0 }];
    for (let i = 0; i < raw.length - 2; i++)
      points.push({ child: i + 1, parent: i + 1 });
    return literalWord(
      "raw_string",
      rawSpan,
      raw.slice(1, -1),
      contentSpan,
      points,
      "single",
    );
  }

  if (node.type === "string") {
    if (raw.length < 2 || !(raw.startsWith('"') && raw.endsWith('"')))
      return nonliteralWord("string", rawSpan, "invalid_quoting", [node.type]);
    const contentSpan = sourceSpan(source, rawSpan.start + 1, rawSpan.end - 1);
    for (const child of node.children) {
      if (!child.isNamed) continue;
      if (child.type !== "string_content")
        return nonliteralWord("string", rawSpan, "dynamic_child", [child.type]);
    }
    const decoded = decodeEscapedContent(
      source.slice(contentSpan.start, contentSpan.end),
      0,
      true,
    );
    if (decoded === null)
      return nonliteralWord("string", rawSpan, "invalid_quoting", [node.type]);
    if (decoded.value.length === 0 && contentSpan.start !== contentSpan.end)
      return nonliteralWord("string", rawSpan, "invalid_quoting", [node.type]);
    return literalWord(
      "string",
      rawSpan,
      decoded.value,
      contentSpan,
      decoded.points,
      "double",
    );
  }

  if (allowStaticNumber && node.type === "number") {
    return literalWord(
      "word",
      rawSpan,
      raw,
      rawSpan,
      [
        { child: 0, parent: 0 },
        { child: raw.length, parent: raw.length },
      ],
      "projected",
    );
  }

  if (node.type === "concatenation") {
    const children = node.namedChildren;
    const parts = children.map((child, index) => {
      const canBridge =
        child.type === "word" &&
        index > 0 &&
        index + 1 < children.length &&
        children[index - 1]!.type === "raw_string" &&
        children[index + 1]!.type === "raw_string" &&
        child.startIndex === children[index - 1]!.endIndex &&
        child.endIndex === children[index + 1]!.startIndex;
      const bridgeProjectionSpan = canBridge
        ? sourceSpan(
            source,
            children[index - 1]!.endIndex - 1,
            children[index + 1]!.startIndex + 1,
          )
        : null;
      return decodeWordNode(
        child,
        source,
        canBridge,
        bridgeProjectionSpan,
        true,
      );
    });
    const dynamic = parts.filter((part) => part.kind !== "literal");
    if (dynamic.length > 0) {
      return nonliteralWord("concatenation", rawSpan, "dynamic_child", [
        ...new Set(dynamic.flatMap((part) => part.nodeTypes)),
      ]);
    }
    const literalParts = parts as LiteralWord[];
    const hasApostropheBridge = children.some(
      (child, index) =>
        child.type === "word" &&
        index > 0 &&
        index + 1 < children.length &&
        children[index - 1]!.type === "raw_string" &&
        children[index + 1]!.type === "raw_string" &&
        child.startIndex === children[index - 1]!.endIndex &&
        child.endIndex === children[index + 1]!.startIndex,
    );
    const quoteKind =
      hasApostropheBridge &&
      literalParts.every((part) => part.quoteKind === "single")
        ? "single"
        : "projected";
    return composeLiteralWords(literalParts, source, rawSpan, quoteKind);
  }

  const dynamicNode =
    node.type === "expansion" ||
    node.type === "simple_expansion" ||
    node.type === "command_substitution" ||
    node.type === "arithmetic_expansion" ||
    node.type === "process_substitution";
  return nonliteralWord(
    node.type,
    rawSpan,
    dynamicNode ? "dynamic_child" : "unsupported_node",
    [node.type],
  );
}

function decodeRedirectWordNode(node: Node, source: string): WordDecode {
  return decodeWordNode(node, source, false, null, true);
}

function operatorFromNode(node: Node): ParsedShellOperator | null {
  const text = node.type;
  if (text !== "&&" && text !== "||" && text !== "|" && text !== "|&")
    return null;
  return {
    kind:
      text === "&&"
        ? "and"
        : text === "||"
          ? "or"
          : text === "|"
            ? "pipe"
            : "pipe_stderr",
    text,
    span: nodeSpan(node),
  };
}

function isForcedTerminator(
  token: Pick<Node, "type" | "startIndex">,
  forced: ReadonlySet<number>,
): boolean {
  return token.type === ";" && forced.has(token.startIndex);
}

function boundaryFromNode(
  node: Node,
  state: NormalizationState,
): ParsedShellBoundary | null {
  if (isForcedTerminator(node, state.forcedTerminators)) return null;
  const text = node.type;
  if (text !== ";" && text !== "&" && text !== ";;") return null;
  return {
    kind: text === ";" ? "semicolon" : text === "&" ? "background" : "case",
    text,
    span: nodeSpan(node),
  };
}

function isControlNode(type: string): boolean {
  return (
    type === "function_definition" ||
    type === "if_statement" ||
    type === "for_statement" ||
    type === "c_style_for_statement" ||
    type === "while_statement" ||
    type === "case_statement" ||
    type === "compound_statement" ||
    type === "subshell"
  );
}

function* walkNodes(
  root: Node,
  childrenOf: (node: Node) => readonly Node[],
): Generator<Node> {
  const pending = [root];
  while (pending.length > 0) {
    const node = pending.pop()!;
    yield node;
    const children = childrenOf(node);
    for (let index = children.length - 1; index >= 0; index--)
      pending.push(children[index]!);
  }
}

function reduceTree<T, R>(
  root: T,
  childrenOf: (node: T) => readonly T[],
  reduce: (node: T, children: R[]) => R,
): R {
  const frameFor = (node: T) => ({
    node,
    children: childrenOf(node),
    results: [] as R[],
  });
  const stack = [frameFor(root)];
  for (;;) {
    const frame = stack.at(-1)!;
    if (frame.results.length < frame.children.length) {
      stack.push(frameFor(frame.children[frame.results.length]!));
      continue;
    }
    const result = reduce(frame.node, frame.results);
    stack.pop();
    const parent = stack.at(-1);
    if (parent === undefined) return result;
    parent.results.push(result);
  }
}

function commandUnitChildren(node: Node): readonly Node[] {
  if (node.type === "redirected_statement") {
    const body = node.childForFieldName("body");
    return body === null ? [] : [body];
  }
  if (
    node.type === "program" ||
    node.type === "list" ||
    node.type === "pipeline"
  )
    return node.namedChildren.filter((child) => !child.isExtra);
  return [];
}

function nativeHeredocContinuation(
  node: Node,
): ReturnType<typeof compoundParts> | null {
  const right = node.childForFieldName("right");
  if (right === null) {
    const pipeline = heredocPipeline(node);
    return pipeline === undefined ? null : compoundParts(pipeline);
  }
  const token = node.childForFieldName("operator");
  const operator = token === null ? null : operatorFromNode(token);
  if (operator === null) throw new Error("heredoc continuation operator");
  return { children: [right], operators: [operator] };
}

function wrapperHeredoc(node: Node): Node | undefined {
  return node.type === "redirected_statement"
    ? node
        .childrenForFieldName("redirect")
        .find((redirect) => redirect.type === "heredoc_redirect")
    : undefined;
}

function normalizationChildren(node: Node): readonly Node[] {
  const body = commandUnitChildren(node);
  const heredoc = wrapperHeredoc(node);
  const continuation =
    heredoc === undefined ? null : nativeHeredocContinuation(heredoc);
  return continuation === null ? body : [...body, ...continuation.children];
}

function collectCommandNodes(node: Node, result: Node[]): void {
  for (const child of walkNodes(node, (unit) =>
    unit.type === "ERROR" ? unit.namedChildren : normalizationChildren(unit),
  )) {
    if (child.type === "command") result.push(child);
  }
}

function rightEdge(node: Node): Node | null {
  let current: Node | undefined = node;
  while (current !== undefined) {
    if (current.type === "command") return current;
    current = commandUnitChildren(current).at(-1);
  }
  return null;
}

function redirectedStatementAncestor(node: Node): Node | null {
  let current = node.parent;
  while (current !== null) {
    if (current.type === "redirected_statement") return current;
    current = current.parent;
  }
  return null;
}

function heredocOwnerNode(node: Node): Node | null {
  if (node.parent?.type === "command") return node.parent;
  const wrapper = redirectedStatementAncestor(node);
  if (wrapper === null) return null;
  const body = wrapper.childForFieldName("body");
  if (body === null) return null;
  return rightEdge(body);
}

function shellSyntaxChildren(node: Node): readonly Node[] {
  return node.type === "heredoc_body" ? [] : node.children;
}

function collectHeredocNodes(root: Node, result: Node[]): void {
  for (const node of walkNodes(root, shellSyntaxChildren)) {
    if (node.type === "heredoc_redirect") result.push(node);
  }
}

type NativeRedirect = {
  node: Node;
  owner: Node | null;
};

function collectRedirectNodes(root: Node): NativeRedirect[] {
  const redirects: NativeRedirect[] = [];
  const wrapperOwners = new Map<number, Node | null>();
  const pending: {
    node: Node;
    parent: Node;
    wrapper: Node | null;
  }[] = [{ node: root, parent: root, wrapper: null }];
  while (pending.length > 0) {
    const entry = pending.pop()!;
    const { node, wrapper } = entry;
    if (
      node.type === "file_redirect" ||
      node.type === "heredoc_redirect" ||
      node.type === "herestring_redirect"
    )
      redirects.push({
        node,
        owner: redirectOwner(entry.parent, wrapper, wrapperOwners),
      });
    const children = shellSyntaxChildren(node);
    for (let index = children.length - 1; index >= 0; index--)
      pending.push({
        node: children[index]!,
        parent: node,
        wrapper: node.type === "redirected_statement" ? node : wrapper,
      });
  }
  return redirects;
}

function isVariableDescriptor(node: Node, source: string): boolean {
  if (node.type !== "concatenation") return false;
  const words = node.namedChildren;
  if (words.length !== 3) return false;
  const open = words[0]!;
  const name = words[1]!;
  const close = words[2]!;
  if (
    open.type !== "word" ||
    name.type !== "word" ||
    close.type !== "word" ||
    source.slice(open.startIndex, open.endIndex) !== "{" ||
    source.slice(close.startIndex, close.endIndex) !== "}" ||
    !/^[A-Za-z_][A-Za-z0-9_]*$/.test(
      source.slice(name.startIndex, name.endIndex),
    ) ||
    open.endIndex !== name.startIndex ||
    name.endIndex !== close.startIndex
  )
    return false;
  return true;
}

function findAdjacentVariableDescriptor(
  root: Node,
  redirects: ReadonlySet<number>,
  source: string,
): Node | null {
  if (redirects.size === 0) return null;
  for (const node of walkNodes(root, shellSyntaxChildren)) {
    if (!isVariableDescriptor(node, source)) continue;
    const end = node.endIndex;
    if (hasAdjacentRedirect(redirects, source, end)) return node;
    const lineBreak = source.startsWith("\r\n", end)
      ? 2
      : source[end] === "\n"
        ? 1
        : 0;
    if (lineBreak > 0 && redirects.has(end + lineBreak)) return node;
  }
  return null;
}

function hasAdjacentRedirect(
  redirects: ReadonlySet<number>,
  source: string,
  start: number,
): boolean {
  if (redirects.has(start)) return true;
  let index = start;
  while (source[index] === "\\") {
    if (source[index + 1] === "\n") index += 2;
    else if (source.startsWith("\r\n", index + 1)) index += 3;
    else return false;
    if (redirects.has(index)) return true;
  }
  return false;
}

function isWordContinuationGap(
  source: string,
  start: number,
  end: number,
): boolean {
  let index = start;
  let pairs = 0;
  while (index < end) {
    if (source.charCodeAt(index) !== 92) return false;
    index++;
    if (source.charCodeAt(index) === 10) {
      index++;
      pairs++;
      continue;
    }
    if (
      source.charCodeAt(index) === 13 &&
      source.charCodeAt(index + 1) === 10
    ) {
      index += 2;
      pairs++;
      continue;
    }
    return false;
  }
  return pairs > 0 && index === end;
}

type ShellLineToken = Pick<Node, "type" | "startIndex" | "endIndex">;

// Direct regions check their own token gaps; child regions are visited
// separately. Heredoc headers instead follow Bash's outer lexer through
// nested statements. Bash reads words and arithmetic with matched-pair
// tokenization, so their internal newlines do not trigger heredoc reads.
const shellLinePolicy = {
  regions: new Map<string, "direct" | "header">([
    ["command", "direct"],
    ["file_redirect", "direct"],
    ["herestring_redirect", "direct"],
    ["redirected_statement", "direct"],
    ["variable_assignments", "direct"],
    ["heredoc_redirect", "header"],
  ]),
  lexer: new Map<
    string,
    "atomic" | "arithmetic" | "arithmetic-prefix" | "assignment"
  >([
    ["command_name", "atomic"],
    ["variable_assignment", "assignment"],
    ["heredoc_start", "atomic"],
    ["heredoc_body", "atomic"],
    ["word", "atomic"],
    ["number", "atomic"],
    ["string", "atomic"],
    ["raw_string", "atomic"],
    ["ansi_c_string", "atomic"],
    ["translated_string", "atomic"],
    ["concatenation", "atomic"],
    ["expansion", "atomic"],
    ["simple_expansion", "atomic"],
    ["command_substitution", "atomic"],
    ["process_substitution", "atomic"],
    ["arithmetic_expansion", "atomic"],
    ["compound_statement", "arithmetic"],
    ["c_style_for_statement", "arithmetic-prefix"],
  ]),
};

function shellLineTokens(root: Node): ShellLineToken[] {
  const tokens: ShellLineToken[] = [];
  const pending: (Node | ShellLineToken)[] = [root];
  while (pending.length > 0) {
    const token = pending.pop()!;
    if (!("children" in token)) {
      tokens.push(token);
      continue;
    }
    const policy = shellLinePolicy.lexer.get(token.type);
    if (
      token.childCount === 0 ||
      policy === "atomic" ||
      (policy === "arithmetic" && token.firstChild?.type === "((") ||
      (policy === "assignment" &&
        !token
          .childrenForFieldName("value")
          .some(({ type }) => type === "array"))
    ) {
      tokens.push(token);
      continue;
    }
    const children = token.children;
    if (policy === "arithmetic-prefix") {
      const open = children.findIndex(({ type }) => type === "((");
      const close = children.findIndex(({ type }) => type === "))");
      if (open >= 0 && close > open) {
        pending.push(
          ...children.slice(close + 1).reverse(),
          {
            type: "arithmetic",
            startIndex: children[open]!.startIndex,
            endIndex: children[close]!.endIndex,
          },
          ...children.slice(0, open).reverse(),
        );
        continue;
      }
    }
    for (let index = children.length - 1; index >= 0; index--)
      pending.push(children[index]!);
  }
  return tokens;
}

function shellLineTokenEnd(token: ShellLineToken, source: string): number {
  // The native comment includes the CR but cannot continue across the LF.
  return token.type === "comment" &&
    source.startsWith("\r\n", token.endIndex - 1)
    ? token.endIndex - 1
    : token.endIndex;
}

function firstShellLineBreak(
  tokens: readonly ShellLineToken[],
  source: string,
  start: number,
  end: number,
): ParsedShellSpan | null {
  let low = 0;
  let high = tokens.length;
  while (low < high) {
    const mid = Math.floor((low + high) / 2);
    if (tokens[mid]!.endIndex <= start) low = mid + 1;
    else high = mid;
  }
  let cursor = start;
  for (let index = low; cursor < end; index++) {
    const token = tokens[index];
    const gapEnd = Math.min(end, token?.startIndex ?? end);
    for (; cursor < gapEnd; cursor++) {
      if (source[cursor] === "\\") {
        cursor +=
          cursor + 2 < gapEnd && source.startsWith("\r\n", cursor + 1) ? 2 : 1;
      } else if (cursor + 1 < gapEnd && source.startsWith("\r\n", cursor)) {
        return sourceSpan(source, cursor, cursor + 2);
      } else if (source[cursor] === "\n") {
        return sourceSpan(source, cursor, cursor + 1);
      }
    }
    if (token === undefined || token.startIndex >= end) break;
    cursor = Math.max(gapEnd, shellLineTokenEnd(token, source), start);
  }
  return null;
}

function nativeRedirectDescriptor(node: Node): Node | null {
  const descriptor = node.childForFieldName("descriptor");
  return descriptor === null || descriptor.isMissing ? null : descriptor;
}

function redirectOwner(
  parent: Node,
  wrapper: Node | null,
  wrapperOwners: Map<number, Node | null>,
): Node | null {
  if (parent.type === "command") return parent;
  if (wrapper === null) return null;
  const cached = wrapperOwners.get(wrapper.id);
  if (cached !== undefined) return cached;
  const body = wrapper.childForFieldName("body");
  const owner = body === null ? null : rightEdge(body);
  wrapperOwners.set(wrapper.id, owner);
  return owner;
}

type NativeFileRedirectLayout = Readonly<{
  destinationNodes: readonly Node[];
  suffixNodes: readonly Node[];
  logicalEnd: number;
}>;

function isDecimalNode(node: Node, source: string): boolean {
  if (node.type !== "number" && node.type !== "word") return false;
  if (node.startIndex === node.endIndex) return false;
  const text = source.slice(node.startIndex, node.endIndex);
  for (let index = 0; index < text.length; index++) {
    const code = text.charCodeAt(index);
    if (code < 48 || code > 57) return false;
  }
  return true;
}

function nativeFileRedirectLayout(
  node: Node,
  source: string,
): NativeFileRedirectLayout {
  const candidates = node.childrenForFieldName("destination");
  const destinationNodes: Node[] = [];
  for (const candidate of candidates) {
    const previous = destinationNodes.at(-1);
    if (
      previous === undefined ||
      candidate.startIndex === previous.endIndex ||
      isWordContinuationGap(source, previous.endIndex, candidate.startIndex)
    ) {
      destinationNodes.push(candidate);
      continue;
    }
    return {
      destinationNodes,
      suffixNodes: candidates.slice(destinationNodes.length),
      logicalEnd:
        destinationNodes.at(-1)?.endIndex ?? redirectOperator(node).endIndex,
    };
  }
  return {
    destinationNodes,
    suffixNodes: [],
    logicalEnd:
      destinationNodes.at(-1)?.endIndex ?? redirectOperator(node).endIndex,
  };
}

// Bash resolves a >& or <& operand after expansion: digits duplicate a
// descriptor, "-" closes it, a trailing "-" moves it, and any other word
// names a file only for >& on stdout (>&word, 1>&word); everywhere else
// it is an ambiguous-redirect error. Only duplication and that stdout file
// target are modeled, so only literal operands of those two shapes pass.
function isModeledDescriptorOperand(
  redirect: Node,
  operator: ">&" | "<&",
  source: string,
): boolean {
  const { destinationNodes } = nativeFileRedirectLayout(redirect, source);
  if (destinationNodes.length === 0) return false;
  let value = "";
  for (const node of destinationNodes) {
    const word = decodeRedirectWordNode(node, source);
    if (word.kind !== "literal") return false;
    value += word.value;
  }
  if (/^[0-9]+$/.test(value)) return true;
  if (operator === "<&" || value.endsWith("-")) return false;
  const descriptor = nativeRedirectDescriptor(redirect);
  return (
    descriptor === null ||
    source.slice(descriptor.startIndex, descriptor.endIndex) === "1"
  );
}

function unsupportedRedirectFailure(
  source: string,
  root: Node,
  redirects: readonly NativeRedirect[],
): Extract<ParseResult, { reason: "unsafe_shell_syntax" }> | null {
  const unnumberedStarts = new Set<number>();
  const variableDescriptorStarts = new Set<number>();
  const ownerWords = new Map<
    number,
    { name: Node; lastArgument: Node | undefined }
  >();
  for (const { node: redirect, owner } of redirects) {
    const descriptor = nativeRedirectDescriptor(redirect);
    // Bash only recognizes unsigned decimal fd prefixes. The CST can
    // assign a signed argv word to this field instead.
    if (
      descriptor?.type === "file_descriptor" &&
      descriptor.startIndex < descriptor.endIndex &&
      !/^\d+$/.test(source.slice(descriptor.startIndex, descriptor.endIndex))
    )
      return {
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "signed_descriptor",
        span: nodeSpan(descriptor),
      };
    const operatorNode = redirectOperator(redirect);
    const operator = operatorNode.type;
    if (operator === ">&-" || operator === "<&-")
      return {
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
        completePrefix: null,
        span: nodeSpan(operatorNode),
      };
    if (
      (operator === ">&" || operator === "<&") &&
      !isModeledDescriptorOperand(redirect, operator, source)
    )
      return {
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
        completePrefix: null,
        span: nodeSpan(redirect),
      };
    if (operator !== "&>" && operator !== "&>>")
      variableDescriptorStarts.add(redirect.startIndex);
    if (descriptor !== null) continue;
    unnumberedStarts.add(redirect.startIndex);
    if (owner === null) continue;
    let words = ownerWords.get(owner.id);
    if (words === undefined) {
      words = {
        name: commandNameNode(owner),
        lastArgument: owner.childrenForFieldName("argument").at(-1),
      };
      ownerWords.set(owner.id, words);
    }
    const { name, lastArgument: argument } = words;
    const isAdjacent = (candidate: Node): boolean =>
      candidate.endIndex === redirect.startIndex ||
      isWordContinuationGap(source, candidate.endIndex, redirect.startIndex);
    const adjacent =
      isAdjacent(name) && isDecimalNode(name, source)
        ? name
        : argument !== undefined &&
            isAdjacent(argument) &&
            isDecimalNode(argument, source)
          ? argument
          : null;
    if (adjacent !== null) {
      return {
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "error_node",
        completePrefix: null,
        span: nodeSpan(adjacent),
      };
    }
  }
  const preceding = redirects
    .map(({ node }) => node)
    .filter((redirect) => redirect.type === "file_redirect")
    .flatMap((redirect) => {
      const layout = nativeFileRedirectLayout(redirect, source);
      return [...layout.destinationNodes, ...layout.suffixNodes];
    })
    .find(
      (candidate) =>
        isDecimalNode(candidate, source) &&
        hasAdjacentRedirect(unnumberedStarts, source, candidate.endIndex),
    );
  if (preceding !== undefined)
    return {
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
      completePrefix: null,
      span: nodeSpan(preceding),
    };
  const descriptor = findAdjacentVariableDescriptor(
    root,
    variableDescriptorStarts,
    source,
  );
  if (descriptor !== null)
    return {
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
      completePrefix: null,
      span: nodeSpan(descriptor),
    };
  return null;
}

type RedirectTemp =
  | {
      nativeId: number;
      ownerNativeId: number | null;
      kind: "file";
      span: ParsedShellSpan;
      operator: ParsedShellFileRedirectOperator;
      operatorSpan: ParsedShellSpan;
      descriptor: ParsedShellRedirectDescriptor | null;
      destination: ParsedShellWord | null;
    }
  | {
      nativeId: number;
      ownerNativeId: number | null;
      kind: "herestring";
      span: ParsedShellSpan;
      operatorSpan: ParsedShellSpan;
      descriptor: ParsedShellRedirectDescriptor | null;
      value: ParsedShellWord;
    }
  | {
      nativeId: number;
      ownerNativeId: number | null;
      kind: "heredoc";
      span: ParsedShellSpan;
      operatorSpan: ParsedShellSpan;
      descriptor: ParsedShellRedirectDescriptor | null;
      headerSpan: ParsedShellSpan;
      headerLineBreakSpan: ParsedShellSpan;
      delimiter: Readonly<{
        value: string;
        rawSpan: ParsedShellSpan;
        quoted: boolean;
      }>;
      rawBodySpan: ParsedShellSpan;
      contentSpan: ParsedShellSpan;
      terminatorSpan: ParsedShellSpan;
      header: Readonly<{
        arguments: readonly ParsedShellArgument[];
      }>;
      nestedNativeIds: readonly number[];
    };

type CommandTemp = {
  node: Node;
  id: number;
  name: ParsedShellWord;
  assignments: readonly ParsedShellAssignment[];
  arguments: ParsedShellArgument[];
  directNativeRedirectIds: number[];
  span: ParsedShellSpan;
};

type NormalizationState = {
  source: string;
  forcedTerminators: ReadonlySet<number>;
  commandIds: Map<number, number>;
  commands: CommandTemp[];
  commandByNativeId: Map<number, CommandTemp>;
  redirects: RedirectTemp[];
  redirectByNativeId: Map<number, RedirectTemp>;
};

function normalizedCommandSpan(
  command: CommandTemp,
  state: NormalizationState,
): ParsedShellSpan {
  const spans = [
    command.name.rawSpan,
    ...command.assignments.map((assignment) => assignment.span),
    ...command.arguments.map((argument) => argument.word.rawSpan),
    ...command.directNativeRedirectIds.map((nativeId) => {
      const redirect = state.redirectByNativeId.get(nativeId);
      if (redirect === undefined)
        throw new Error("command redirect span invariant");
      return redirect.span;
    }),
  ].filter((span) => span.end > span.start);
  if (spans.length === 0) return command.name.rawSpan;
  let start = spans[0]!.start;
  let end = spans[0]!.end;
  for (const span of spans) {
    start = Math.min(start, span.start);
    end = Math.max(end, span.end);
  }
  return sourceSpan(state.source, start, end);
}

class TypedNormalizationFailure extends Error {
  readonly result: ParseResult;

  constructor(result: ParseResult) {
    super("typed shell normalization failure");
    this.result = result;
  }
}

function throwInvalid(
  issue: Exclude<
    Extract<ParseResult, { reason: "invalid_heredoc" }>["issue"],
    "same_line"
  >,
  span: ParsedShellSpan,
): never {
  throw new TypedNormalizationFailure(
    issue === "incomplete"
      ? {
          ok: false,
          reason: "invalid_heredoc",
          issue,
          span,
          completePrefix: null,
        }
      : { ok: false, reason: "invalid_heredoc", issue, span },
  );
}

function compoundParts(node: Node): {
  children: Node[];
  operators: ParsedShellOperator[];
} {
  const children: Node[] = [];
  const operators: ParsedShellOperator[] = [];
  let current = node;
  // Bash gives && and || equal precedence and groups them left to right.
  // Keep their lexical order without retaining the grammar's left spine.
  for (;;) {
    const operands = commandUnitChildren(current);
    const left = operands[0];
    const descend = current.type === "list" && left?.type === "list";
    for (let index = operands.length - 1; index >= (descend ? 1 : 0); index--)
      children.push(operands[index]!);
    const tokens = current.children;
    for (let index = tokens.length - 1; index >= 0; index--) {
      const operator = operatorFromNode(tokens[index]!);
      if (operator !== null) operators.push(operator);
    }
    if (!descend) break;
    current = left;
  }
  return { children: children.reverse(), operators: operators.reverse() };
}

function redirectOperator(node: Node): Node {
  const operator = node.children.find((child) => !child.isNamed);
  if (operator === undefined) throw new Error("redirect has no operator");
  return operator;
}

function heredocPipeline(node: Node): Node | undefined {
  return node.namedChildren.find((child) => child.type === "pipeline");
}

function adjacentLiteralWords(
  words: readonly LiteralWord[],
  source: string,
  rawSpan: ParsedShellSpan,
): LiteralWord {
  const composed = composeLiteralWords(words, source, rawSpan);
  if (composed.kind !== "literal")
    throw new Error("redirect destination composition invariant");
  return composed;
}

function canonicalDecimal(value: string): string {
  if (!/^\d+$/.test(value)) throw new Error("decimal descriptor invariant");
  return value.replace(/^0+(?=\d)/, "");
}

function redirectDescriptor(
  node: Node,
  state: NormalizationState,
): { descriptor: ParsedShellRedirectDescriptor | null; start: number } {
  const native = nativeRedirectDescriptor(node);
  if (native === null) return { descriptor: null, start: node.startIndex };
  const rawSpan = nodeSpan(native);
  return {
    descriptor: {
      kind: "number",
      value: canonicalDecimal(state.source.slice(rawSpan.start, rawSpan.end)),
      rawSpan,
    },
    start: node.startIndex,
  };
}

function matchesLogicalHeredocTerminator(
  source: string,
  bodyStart: number,
  nativeTerminator: ParsedShellSpan,
  delimiter: string,
): boolean {
  let start = bodyStart;
  while (start <= nativeTerminator.start) {
    const lineBreak = firstShellLineBreak(
      [],
      source,
      start,
      nativeTerminator.end,
    );
    const end = lineBreak?.start ?? nativeTerminator.end;
    const line = source.slice(start, end).replace(/\\\r?\n/g, "");
    if (line === delimiter) return start === nativeTerminator.start;
    if (lineBreak === null) return false;
    start = lineBreak.end;
  }
  return false;
}

function ensureRedirect(
  node: Node,
  ownerNativeId: number | null,
  headerStart: number,
  state: NormalizationState,
  publish = true,
): number {
  const existing = state.redirectByNativeId.get(node.id);
  if (existing !== undefined) return existing.nativeId;
  if (node.type === "file_redirect") {
    const operatorNode = redirectOperator(node);
    const operator = operatorNode.type;
    const supported: readonly ParsedShellFileRedirectOperator[] = [
      "<",
      ">",
      ">>",
      "&>",
      "&>>",
      "<&",
      ">&",
      ">|",
    ];
    if (!(supported as readonly string[]).includes(operator))
      throw new Error(`unsupported file redirect operator: ${operator}`);
    const layout = nativeFileRedirectLayout(node, state.source);
    const destinations = layout.destinationNodes;
    let destination: ParsedShellWord;
    if (destinations.length > 0) {
      const decoded = destinations.map((child) =>
        decodeRedirectWordNode(child, state.source),
      );
      const firstDestinationSpan = nodeSpan(destinations[0]!);
      const lastDestinationSpan = nodeSpan(
        destinations[destinations.length - 1]!,
      );
      if (decoded.length === 1) destination = decoded[0]!;
      else if (
        destinations.every(
          (child, index) =>
            index === 0 ||
            child.startIndex === destinations[index - 1]!.endIndex ||
            isWordContinuationGap(
              state.source,
              destinations[index - 1]!.endIndex,
              child.startIndex,
            ),
        )
      ) {
        if (decoded.some((word) => word.kind !== "literal")) {
          destination = nonliteralWord(
            "concatenation",
            sourceSpan(
              state.source,
              firstDestinationSpan.start,
              lastDestinationSpan.end,
            ),
            "unsupported_node",
            ["destination"],
          );
        } else {
          destination = adjacentLiteralWords(
            decoded as LiteralWord[],
            state.source,
            sourceSpan(
              state.source,
              firstDestinationSpan.start,
              lastDestinationSpan.end,
            ),
          );
        }
      } else {
        destination = nonliteralWord(
          "concatenation",
          sourceSpan(
            state.source,
            firstDestinationSpan.start,
            lastDestinationSpan.end,
          ),
          "unsupported_node",
          ["destination"],
        );
      }
    } else {
      throw new Error("file redirect has no destination");
    }
    const descriptor = redirectDescriptor(node, state);
    const logicalEnd = layout.logicalEnd;
    const temp: RedirectTemp = {
      nativeId: node.id,
      ownerNativeId,
      kind: "file",
      span: sourceSpan(state.source, descriptor.start, logicalEnd),
      operator: operator as ParsedShellFileRedirectOperator,
      operatorSpan: nodeSpan(operatorNode),
      descriptor: descriptor.descriptor,
      destination,
    };
    if (publish) {
      state.redirectByNativeId.set(node.id, temp);
      state.redirects.push(temp);
    }
    return node.id;
  }

  if (node.type === "herestring_redirect") {
    const operatorNode = redirectOperator(node);
    if (operatorNode.type !== "<<<")
      throw new Error("herestring has no <<< operator");
    const descriptor = redirectDescriptor(node, state);
    const valueNode = node.namedChildren.find(
      (child) => child.type !== "file_descriptor",
    );
    if (valueNode === undefined) throw new Error("herestring has no value");
    const temp: RedirectTemp = {
      nativeId: node.id,
      ownerNativeId,
      kind: "herestring",
      span: sourceSpan(state.source, descriptor.start, node.endIndex),
      operatorSpan: nodeSpan(operatorNode),
      descriptor: descriptor.descriptor,
      value: decodeWordNode(valueNode, state.source),
    };
    if (publish) {
      state.redirectByNativeId.set(node.id, temp);
      state.redirects.push(temp);
    }
    return node.id;
  }

  if (node.type !== "heredoc_redirect")
    throw new Error(`unexpected redirect: ${node.type}`);
  const operatorNode = redirectOperator(node);
  const descriptor = redirectDescriptor(node, state);
  const redirectSpan = sourceSpan(
    state.source,
    descriptor.start,
    node.endIndex,
  );
  if (operatorNode.type === "<<-")
    throwInvalid("indented", nodeSpan(operatorNode));
  if (operatorNode.type !== "<<") throw new Error("heredoc has no << operator");
  const startNode = node.namedChildren.find(
    (child) => child.type === "heredoc_start",
  );
  const bodyNode = node.namedChildren.find(
    (child) => child.type === "heredoc_body",
  );
  const endNode = node.namedChildren.find(
    (child) => child.type === "heredoc_end",
  );
  if (
    startNode === undefined ||
    bodyNode === undefined ||
    endNode === undefined
  )
    throwInvalid("incomplete", redirectSpan);
  const startSpan = nodeSpan(startNode);
  const delimiterRaw = state.source.slice(startSpan.start, startSpan.end);
  const unquoted = /^[A-Za-z_][A-Za-z0-9_]*$/.test(delimiterRaw);
  const singleQuoted = /^'[A-Za-z_][A-Za-z0-9_]*'$/.test(delimiterRaw);
  const doubleQuoted = /^"[A-Za-z_][A-Za-z0-9_]*"$/.test(delimiterRaw);
  if (!unquoted && !singleQuoted && !doubleQuoted)
    throwInvalid("unsupported_delimiter", nodeSpan(startNode));
  const quoted = singleQuoted || doubleQuoted;
  const delimiterValue = delimiterRaw.slice(
    quoted ? 1 : 0,
    quoted ? -1 : undefined,
  );
  const terminatorSpan = nodeSpan(endNode);
  if (
    state.source.slice(terminatorSpan.start, terminatorSpan.end) !==
      delimiterValue ||
    state.source[terminatorSpan.start - 1] !== "\n" ||
    (terminatorSpan.end !== state.source.length &&
      state.source[terminatorSpan.end] !== "\n" &&
      !state.source.startsWith("\r\n", terminatorSpan.end))
  )
    throwInvalid("incomplete", redirectSpan);
  const tokens = shellLineTokens(node);
  const lastHeader = tokens
    .filter(
      (token) =>
        token.startIndex < bodyNode.startIndex &&
        token.endIndex <= bodyNode.startIndex,
    )
    .at(-1)!;
  const lineBreak = firstShellLineBreak(
    tokens,
    state.source,
    lastHeader.startIndex,
    bodyNode.startIndex,
  );
  // The native scanner may skip leading body whitespace.
  if (
    lineBreak === null ||
    !/^\p{White_Space}*$/u.test(
      state.source.slice(lineBreak.end, bodyNode.startIndex),
    ) ||
    bodyNode.endIndex !== terminatorSpan.start
  )
    throwInvalid("incomplete", redirectSpan);
  const rawBodySpan = sourceSpan(
    state.source,
    lineBreak.end,
    terminatorSpan.start,
  );
  const bodyText = state.source.slice(rawBodySpan.start, rawBodySpan.end);
  if (
    !quoted &&
    /\\\r?\n/.test(bodyText) &&
    !matchesLogicalHeredocTerminator(
      state.source,
      rawBodySpan.start,
      terminatorSpan,
      delimiterValue,
    )
  )
    throwInvalid("terminator_mismatch", terminatorSpan);
  const contentEnd = bodyText.endsWith("\r\n")
    ? rawBodySpan.end - 2
    : bodyText.endsWith("\n")
      ? rawBodySpan.end - 1
      : rawBodySpan.end;
  const args = node.childrenForFieldName("argument").map((child) => ({
    word: decodeWordNode(child, state.source),
    synthetic: false,
  }));
  const nestedRedirectNodes = node.childrenForFieldName("redirect");
  const nestedTrailing = nestedRedirectNodes.flatMap((child) =>
    nativeFileRedirectLayout(child, state.source).suffixNodes.map(
      (trailing) => ({
        word: decodeWordNode(trailing, state.source),
        synthetic: false,
      }),
    ),
  );
  const headerArguments = [...args, ...nestedTrailing].sort(
    (a, b) => a.word.rawSpan.start - b.word.rawSpan.start,
  );
  const nestedNativeIds = nestedRedirectNodes.map((child) =>
    ensureRedirect(child, ownerNativeId, headerStart, state, publish),
  );
  const temp: RedirectTemp = {
    nativeId: node.id,
    ownerNativeId,
    kind: "heredoc",
    span: redirectSpan,
    operatorSpan: nodeSpan(operatorNode),
    descriptor: descriptor.descriptor,
    headerSpan: sourceSpan(state.source, headerStart, lineBreak.start),
    headerLineBreakSpan: lineBreak,
    delimiter: {
      value: delimiterValue,
      rawSpan: startSpan,
      quoted,
    },
    rawBodySpan,
    contentSpan: sourceSpan(state.source, rawBodySpan.start, contentEnd),
    terminatorSpan,
    header: { arguments: headerArguments },
    nestedNativeIds,
  };
  if (publish) {
    state.redirectByNativeId.set(node.id, temp);
    state.redirects.push(temp);
  }
  return node.id;
}

function decodeAssignmentValue(node: Node, source: string): WordDecode {
  const value = decodeWordNode(node, source, false, null, true);
  if (value.kind !== "literal") return value;

  // A tilde prefix can start after an unquoted colon in an assignment.
  const raw = source.slice(value.rawSpan.start, value.rawSpan.end);
  const tokens = raw.matchAll(
    /\\(?:\r?\n|[\s\S])|'[^']*'|"(?:\\[\s\S]|[^"\\])*"|[\s\S]/g,
  );
  let prefixStart = true;
  let tildePrefix = false;
  for (const [token] of tokens) {
    if (token === "\\\n" || token === "\\\r\n") continue;
    if (tildePrefix && (token === ":" || token === "/"))
      return nonliteralWord(node.type, value.rawSpan, "unsafe_unquoted", []);
    if (
      token.startsWith("\\") ||
      token.startsWith("'") ||
      token.startsWith('"')
    )
      tildePrefix = false;
    if (prefixStart && token === "~") tildePrefix = true;
    prefixStart = token === ":";
  }
  return tildePrefix
    ? nonliteralWord(node.type, value.rawSpan, "unsafe_unquoted", [])
    : value;
}

function normalizeAssignment(
  node: Node,
  state: NormalizationState,
): ParsedShellAssignment {
  const nameNode = node.childForFieldName("name");
  if (nameNode === null) throw new Error("assignment has no name");
  const nameSpan = nodeSpan(nameNode);
  const name = state.source.slice(nameSpan.start, nameSpan.end);
  const operator = node.children.find(
    ({ type }) => type === "=" || type === "+=",
  )?.type;
  if (operator !== "=" && operator !== "+=")
    throw new Error("assignment has no operator");
  const valueNode = node.childForFieldName("value");
  return {
    span: nodeSpan(node),
    operator,
    name,
    nameKind: assignmentIdentifier.test(name) ? "identifier" : "nonliteral",
    nameSpan,
    value:
      valueNode === null
        ? null
        : decodeAssignmentValue(valueNode, state.source),
  };
}

function normalizeCommand(
  node: Node,
  state: NormalizationState,
): ParsedShellUnit {
  const command = state.commandByNativeId.get(node.id);
  if (command === undefined) throw new Error("command was not collected");
  const commandSpan = nodeSpan(node);
  const directRedirects = node
    .childrenForFieldName("redirect")
    .map((child) => ensureRedirect(child, node.id, commandSpan.start, state));
  for (const redirect of directRedirects)
    command.directNativeRedirectIds.push(redirect);
  command.span = normalizedCommandSpan(command, state);
  return { kind: "command", span: commandSpan, commandId: command.id };
}

function normalizeUnit(root: Node, state: NormalizationState): ParsedShellUnit {
  // Keep native operands unassembled until their enclosing sequence is complete.
  const unitFor = (node: Node, infixOperand = false) => ({
    node,
    infixOperand,
    compound:
      node.type === "list" || node.type === "pipeline"
        ? compoundParts(node)
        : undefined,
  });
  type NormalizedUnit = {
    unit: ParsedShellUnit;
    rightEdgeCommandId: number | null;
  };
  return reduceTree<ReturnType<typeof unitFor>, NormalizedUnit>(
    unitFor(root),
    ({ node, compound, infixOperand }) =>
      compound
        ? compound.children.map((child) => unitFor(child, true))
        : normalizationChildren(node).map((child, index) =>
            unitFor(
              child,
              infixOperand &&
                node.type === "redirected_statement" &&
                index === 0 &&
                (child.type === "list" || child.type === "pipeline"),
            ),
          ),
    ({ node, compound, infixOperand }, children) => {
      const unit = normalizeUnitFromChildren(
        node,
        children.map((child) => child.unit),
        compound,
        infixOperand,
        children[0]?.rightEdgeCommandId ?? null,
        state,
      );
      const rightEdgeCommandId =
        unit.kind === "command"
          ? unit.commandId
          : unit.kind === "redirected_statement"
            ? children[0]!.rightEdgeCommandId
            : (children.at(-1)?.rightEdgeCommandId ?? null);
      return { unit, rightEdgeCommandId };
    },
  ).unit;
}

// Bash joins commands with | and |&, then joins pipelines left to right with
// && and ||. Flatten the grammar's nested infix operands before reassembly.
// A trailing redirect belongs to the last command of the sequence it follows.
function infixTokens(
  unit: ParsedShellUnit,
  state: {
    source: string;
    redirectByNativeId: ReadonlyMap<number, Pick<RedirectTemp, "kind">>;
  },
): (ParsedShellUnit | ParsedShellOperator)[] {
  const tokens: (ParsedShellUnit | ParsedShellOperator)[] = [];
  type Wrapper = Extract<ParsedShellUnit, { kind: "redirected_statement" }>;
  const pending: (
    | ParsedShellUnit
    | ParsedShellOperator
    | { wrapper: Wrapper }
  )[] = [unit];
  function pushChildren(
    compound: Extract<ParsedShellUnit, { kind: "list" | "pipeline" }>,
  ): void {
    for (let i = compound.children.length - 1; i >= 0; i--) {
      pending.push(compound.children[i]!);
      if (i > 0) pending.push(compound.operators[i - 1]!);
    }
  }
  while (pending.length > 0) {
    const entry = pending.pop()!;
    if ("wrapper" in entry) {
      const body = tokens.pop()! as ParsedShellUnit;
      tokens.push({
        ...entry.wrapper,
        span: sourceSpan(state.source, body.span.start, entry.wrapper.span.end),
        body,
      });
    } else if (
      entry.kind === "redirected_statement" &&
      (entry.body.kind === "pipeline" || entry.body.kind === "list")
    ) {
      if (
        entry.redirectIds.some(
          (id) => state.redirectByNativeId.get(id)!.kind === "heredoc",
        )
      )
        throw new Error("nested infix heredoc wrapper");
      pending.push({ wrapper: entry });
      pushChildren(entry.body);
    } else if (entry.kind === "pipeline" || entry.kind === "list") {
      const last = entry.children.at(-1)!;
      if (entry.span.end !== last.span.end)
        throw new Error(
          `infix span end: ${entry.kind}(${entry.children.map((child) => child.kind).join(",")})`,
        );
      pushChildren(entry);
    } else tokens.push(entry);
  }
  return tokens;
}

export const shellParserTestHooks = { infixTokens };

function assembleInfix(
  tokens: readonly (ParsedShellUnit | ParsedShellOperator)[],
  span: ParsedShellSpan,
  state: NormalizationState,
): ParsedShellUnit {
  if (tokens.length % 2 !== 1) throw new Error("infix arity");
  const listChildren: ParsedShellUnit[] = [];
  const listOperators: ParsedShellOperator[] = [];
  let pipelineChildren = [tokens[0]! as ParsedShellUnit];
  let pipelineOperators: ParsedShellOperator[] = [];
  function finishPipeline(): void {
    listChildren.push(
      pipelineOperators.length === 0
        ? pipelineChildren[0]!
        : {
            kind: "pipeline",
            span: sourceSpan(
              state.source,
              pipelineChildren[0]!.span.start,
              pipelineChildren.at(-1)!.span.end,
            ),
            children: pipelineChildren,
            operators: pipelineOperators,
          },
    );
  }
  for (let i = 1; i < tokens.length; i += 2) {
    const operator = tokens[i]! as ParsedShellOperator;
    const unit = tokens[i + 1]! as ParsedShellUnit;
    if (operator.kind === "pipe" || operator.kind === "pipe_stderr") {
      pipelineOperators.push(operator);
      pipelineChildren.push(unit);
    } else {
      finishPipeline();
      listOperators.push(operator);
      pipelineChildren = [unit];
      pipelineOperators = [];
    }
  }
  finishPipeline();
  const compound: ParsedShellUnit =
    listOperators.length === 0
      ? listChildren[0]!
      : {
          kind: "list",
          span,
          children: listChildren,
          operators: listOperators,
        };
  return { ...compound, span };
}

function normalizeContinuedHeredoc(
  left: ParsedShellUnit,
  right: readonly ParsedShellUnit[],
  operators: readonly ParsedShellOperator[],
  redirectIds: readonly number[],
  span: ParsedShellSpan,
  state: NormalizationState,
): ParsedShellUnit {
  if (right.length === 0 || operators.length !== right.length)
    throw new Error("heredoc continuation arity");
  const tokens = infixTokens(left, state);
  const owner = tokens.pop()! as ParsedShellUnit;
  const end = operators[0]!.span.start;
  tokens.push({
    kind: "redirected_statement",
    body: owner,
    redirectIds,
    span: sourceSpan(state.source, owner.span.start, end),
  });
  for (const [i, unit] of right.entries()) {
    tokens.push(operators[i]!);
    for (const token of infixTokens(unit, state)) tokens.push(token);
  }
  return assembleInfix(tokens, span, state);
}

function normalizeUnitFromChildren(
  node: Node,
  children: ParsedShellUnit[],
  compound: ReturnType<typeof compoundParts> | undefined,
  infixOperand: boolean,
  bodyOwnerId: number | null,
  state: NormalizationState,
): ParsedShellUnit {
  if (node.type === "program") {
    const boundaries: ParsedShellBoundary[] = node.children
      .map((child) => boundaryFromNode(child, state))
      .filter((boundary): boundary is ParsedShellBoundary => boundary !== null);
    const tokens = shellLineTokens(node).filter(
      (token) => !isForcedTerminator(token, state.forcedTerminators),
    );
    for (let i = 0; i + 1 < children.length; i++) {
      const newline = firstShellLineBreak(
        tokens,
        state.source,
        children[i]!.span.end,
        children[i + 1]!.span.start,
      );
      if (newline !== null) {
        boundaries.push({
          kind: "newline",
          text: state.source.slice(newline.start, newline.end) as "\n" | "\r\n",
          span: newline,
        });
      }
    }
    boundaries.sort(
      (a, b) => a.span.start - b.span.start || a.span.end - b.span.end,
    );
    return {
      kind: "program",
      span: nodeSpan(node),
      children,
      boundaries,
    };
  }
  if (node.type === "list" || node.type === "pipeline") {
    if (compound === undefined) throw new Error("compound parts invariant");
    const { operators } = compound;
    if (infixOperand)
      return { kind: node.type, span: nodeSpan(node), children, operators };
    const tokens: (ParsedShellUnit | ParsedShellOperator)[] = [];
    for (const [index, child] of children.entries()) {
      if (index > 0) tokens.push(operators[index - 1]!);
      for (const token of infixTokens(child, state)) tokens.push(token);
    }
    return assembleInfix(tokens, nodeSpan(node), state);
  }
  if (node.type === "redirected_statement") {
    const redirectedSpan = nodeSpan(node);
    const bodyUnit = children[0];
    if (bodyUnit === undefined) {
      return {
        kind: "opaque",
        span: redirectedSpan,
        nodeType: node.type,
        reason: "unsupported_construct",
      };
    }
    if (bodyOwnerId === null)
      return {
        kind: "redirected_statement",
        span: redirectedSpan,
        body: bodyUnit,
        redirectIds: [],
      };
    const redirectIds = node
      .childrenForFieldName("redirect")
      .map((child) =>
        ensureRedirect(
          child,
          state.commands[bodyOwnerId]!.node.id,
          redirectedSpan.start,
          state,
        ),
      );
    const heredoc = wrapperHeredoc(node);
    const continuation =
      heredoc === undefined ? null : nativeHeredocContinuation(heredoc);
    if (continuation !== null)
      return normalizeContinuedHeredoc(
        bodyUnit,
        children.slice(1),
        continuation.operators,
        redirectIds,
        redirectedSpan,
        state,
      );
    return {
      kind: "redirected_statement",
      span: redirectedSpan,
      body: bodyUnit,
      redirectIds,
    };
  }
  if (node.type === "command") return normalizeCommand(node, state);
  if (
    node.type === "variable_assignment" ||
    node.type === "variable_assignments"
  ) {
    const assignments =
      node.type === "variable_assignment"
        ? [node]
        : node.namedChildren.filter((child) => !child.isExtra);
    return {
      kind: "assignments",
      span: nodeSpan(node),
      assignments: assignments.map((child) =>
        normalizeAssignment(child, state),
      ),
    };
  }
  const reason = isControlNode(node.type)
    ? "control_body"
    : "unsupported_construct";
  return { kind: "opaque", span: nodeSpan(node), nodeType: node.type, reason };
}

function commandNameNode(node: Node): Node {
  const commandName = node.childForFieldName("name");
  if (commandName === null) throw new Error("command has no name");
  return commandName.namedChildren[0] ?? commandName;
}

function recoveredDashStart(
  source: string,
  command: Pick<ParsedShellCommand, "name" | "arguments">,
  redirects: readonly ParsedShellRedirect[],
): number | null {
  const heredoc = redirects.find((redirect) => redirect.kind === "heredoc");
  if (heredoc === undefined) return null;
  const before = heredoc.span.start;
  let after = command.name.rawSpan.end;
  for (const argument of command.arguments) {
    if (!argument.synthetic && argument.word.rawSpan.end <= before)
      after = Math.max(after, argument.word.rawSpan.end);
  }
  for (const redirect of redirects) {
    if (redirect.span.end <= before) after = Math.max(after, redirect.span.end);
  }
  const gap = source.slice(after, before);
  return /^\s+-\s*$/.test(gap) ? after + gap.indexOf("-") : null;
}

function addSyntheticDash(
  command: CommandTemp,
  redirects: readonly ParsedShellRedirect[],
  source: string,
): void {
  const start = recoveredDashStart(source, command, redirects);
  if (start === null) return;
  command.arguments.push({
    word: literalWord(
      "synthetic",
      sourceSpan(source, start, start + 1),
      "-",
      sourceSpan(source, start, start + 1),
      [
        { child: 0, parent: 0 },
        { child: 1, parent: 1 },
      ],
    ),
    synthetic: true,
  });
}

function redirectRecords(state: NormalizationState): {
  redirects: readonly ParsedShellRedirect[];
  idByNativeId: Map<number, number>;
} {
  const sorted = [...state.redirects].sort(
    (a, b) => a.span.start - b.span.start || a.span.end - b.span.end,
  );
  const idByNativeId = new Map<number, number>();
  sorted.forEach((redirect, id) => idByNativeId.set(redirect.nativeId, id));
  const redirects = sorted.map((redirect) => {
    const id = idByNativeId.get(redirect.nativeId);
    if (id === undefined) throw new Error("redirect id invariant");
    const ownerId =
      redirect.ownerNativeId === null
        ? null
        : state.commandIds.get(redirect.ownerNativeId);
    if (ownerId === undefined || ownerId === null) {
      if (redirect.kind === "heredoc")
        throwInvalid("missing_owner", redirect.span);
      throw new Error("non-heredoc redirect owner invariant");
    }
    if (redirect.kind === "file")
      return {
        kind: "file" as const,
        id,
        ownerId,
        span: redirect.span,
        operator: redirect.operator,
        operatorSpan: redirect.operatorSpan,
        descriptor: redirect.descriptor,
        destination: redirect.destination,
      };
    if (redirect.kind === "herestring")
      return {
        kind: "herestring" as const,
        id,
        ownerId,
        span: redirect.span,
        operator: "<<<" as const,
        operatorSpan: redirect.operatorSpan,
        descriptor: redirect.descriptor,
        value: redirect.value,
      };
    return {
      kind: "heredoc" as const,
      id,
      ownerId,
      span: redirect.span,
      descriptor: redirect.descriptor,
      operator: "<<" as const,
      operatorSpan: redirect.operatorSpan,
      headerSpan: redirect.headerSpan,
      headerLineBreakSpan: redirect.headerLineBreakSpan,
      delimiter: redirect.delimiter,
      rawBodySpan: redirect.rawBodySpan,
      contentSpan: redirect.contentSpan,
      terminatorSpan: redirect.terminatorSpan,
      header: redirect.header,
      nestedRedirectIds: redirect.nestedNativeIds.map((nativeId) => {
        const nestedId = idByNativeId.get(nativeId);
        if (nestedId === undefined)
          throw new Error("nested redirect id invariant");
        return nestedId;
      }),
    };
  });
  return { redirects, idByNativeId };
}

const PARSED_SHELL_DOCUMENT_INVARIANT = "parsed shell document invariant:";

type ParsedUnitProvenance = {
  commandUnitIds: number[];
  commandUnits: Map<number, Extract<ParsedShellUnit, { kind: "command" }>>;
  nestedRedirectIds: Set<number>;
  redirectedUnits: Map<
    number,
    Extract<ParsedShellUnit, { kind: "redirected_statement" }>
  >;
  wrapperRedirectIds: Set<number>;
  parentUnits: Map<ParsedShellUnit, { parent: ParsedShellUnit; index: number }>;
};

type ParsedUnitStarts = {
  command: Map<number, number>;
  redirected: Map<number, number>;
};

export function assertValidParsedShellDocument(
  document: ParsedShellDocument,
): void {
  assertParsedShellDocument(document);
}

function parsedShellDocumentInvariant(field: string): never {
  throw new Error(PARSED_SHELL_DOCUMENT_INVARIANT + " " + field);
}

function isParsedArray(value: unknown): boolean {
  return Array.isArray(value);
}

function assertParsedShellDocument(document: ParsedShellDocument): void {
  if (typeof document.source !== "string")
    parsedShellDocumentInvariant("shell document source");
  if ((document.program as ParsedShellUnit).kind !== "program")
    parsedShellDocumentInvariant("program root");

  assertParsedSpan(document.source, document.program.span, "program span");
  assertParsedCommands(document);
  assertParsedRedirects(document);
  assertParsedRedirectMembership(document);
  const unitProvenance: ParsedUnitProvenance = {
    commandUnitIds: [],
    commandUnits: new Map(),
    nestedRedirectIds: new Set(
      document.redirects.flatMap((redirect) =>
        redirect.kind === "heredoc" ? redirect.nestedRedirectIds : [],
      ),
    ),
    redirectedUnits: new Map(),
    wrapperRedirectIds: new Set(),
    parentUnits: new Map(),
  };
  assertParsedUnit(document, document.program, "program", unitProvenance);
  const continuedHeredocs = parsedContinuedHeredocs(document, unitProvenance);
  assertParsedRedirectExclusivity(document, continuedHeredocs, unitProvenance);
  assertParsedCommandUnitReferences(document, unitProvenance.commandUnitIds);
  const unitStarts: ParsedUnitStarts = {
    command: new Map(),
    redirected: new Map(),
  };
  assertParsedUnitStarts(
    document,
    document.program,
    unitProvenance,
    unitStarts,
  );
  assertParsedHeredocHeaderAnchors(
    document,
    parsedRedirectUnitEnvelopes(document, unitStarts),
  );
}

function assertParsedSpan(
  source: string,
  span: ParsedShellSpan,
  field: string,
): void {
  if (
    !Number.isInteger(span.start) ||
    !Number.isInteger(span.end) ||
    span.start < 0 ||
    span.end < span.start ||
    span.end > source.length
  )
    parsedShellDocumentInvariant(field);
}

function assertParsedContains(
  outer: ParsedShellSpan,
  inner: ParsedShellSpan,
  field: string,
): void {
  if (inner.start < outer.start || inner.end > outer.end)
    parsedShellDocumentInvariant(field);
}

function sameParsedSpan(
  left: ParsedShellSpan,
  right: ParsedShellSpan,
): boolean {
  return left.start === right.start && left.end === right.end;
}

function assertParsedSourceText(
  source: string,
  span: ParsedShellSpan,
  text: string,
  field: string,
): void {
  assertParsedSpan(source, span, field);
  if (source.slice(span.start, span.end) !== text)
    parsedShellDocumentInvariant(field);
}

function assertParsedProjection(
  source: string,
  value: ParsedShellProjection,
  childLength: number,
  field: string,
): void {
  assertParsedSpan(source, value.span, field + " span");
  if (!Number.isInteger(childLength) || childLength < 0)
    parsedShellDocumentInvariant(field + " child length");
  if (!isParsedArray(value.points) || value.points.length === 0)
    parsedShellDocumentInvariant(field + " points");
  const first = value.points[0]!;
  if (
    !Number.isInteger(first.child) ||
    !Number.isInteger(first.parent) ||
    first.child !== 0 ||
    first.parent !== 0
  )
    parsedShellDocumentInvariant(field + " origin");
  for (let index = 1; index < value.points.length; index++) {
    const previous = value.points[index - 1]!;
    const point = value.points[index]!;
    if (
      !Number.isInteger(point.child) ||
      !Number.isInteger(point.parent) ||
      point.child < 0 ||
      point.parent < 0 ||
      point.child <= previous.child ||
      point.parent <= previous.parent
    )
      parsedShellDocumentInvariant(field + " points");
  }
  const last = value.points[value.points.length - 1]!;
  if (
    last.child !== childLength ||
    last.parent !== value.span.end - value.span.start
  )
    parsedShellDocumentInvariant(field + " terminal");
  assertProjection(value, childLength);
}

function literalParsedWord(word: ParsedShellWord, field: string): LiteralWord {
  if (word.kind !== "literal") parsedShellDocumentInvariant(field + " literal");
  if (!Object.prototype.hasOwnProperty.call(word, "quoteKind"))
    parsedShellDocumentInvariant(field + " quote kind");
  return word;
}

function assertParsedQuoteKind(word: LiteralWord, field: string): void {
  const quoteKind: unknown = word.quoteKind;
  if (
    quoteKind !== null &&
    quoteKind !== "single" &&
    quoteKind !== "double" &&
    quoteKind !== "projected"
  )
    parsedShellDocumentInvariant(field + " quote kind");
}

function assertParsedWord(
  source: string,
  word: ParsedShellWord,
  field: string,
): void {
  assertParsedSpan(source, word.rawSpan, field + " raw span");
  if (word.kind === "literal") {
    const literal = literalParsedWord(word, field);
    const syntax: unknown = literal.syntax;
    if (
      syntax !== "word" &&
      syntax !== "raw_string" &&
      syntax !== "string" &&
      syntax !== "concatenation" &&
      syntax !== "synthetic"
    )
      parsedShellDocumentInvariant(field + " syntax");
    if (typeof literal.value !== "string")
      parsedShellDocumentInvariant(field + " value");
    assertParsedQuoteKind(literal, field);
    assertParsedProjection(
      source,
      literal.projection,
      literal.value.length,
      field + " projection",
    );
    assertParsedContains(
      literal.rawSpan,
      literal.projection.span,
      field + " projection span",
    );
    return;
  }
  if ((word as { kind: unknown }).kind !== "nonliteral")
    parsedShellDocumentInvariant(field + " kind");
  const reason: unknown = word.reason;
  if (
    reason !== "unsafe_unquoted" &&
    reason !== "dynamic_child" &&
    reason !== "unsupported_node" &&
    reason !== "invalid_quoting"
  )
    parsedShellDocumentInvariant(field + " reason");
  if (typeof word.syntax !== "string" || !isParsedArray(word.nodeTypes))
    parsedShellDocumentInvariant(field + " nonliteral");
  if (word.nodeTypes.some((nodeType) => typeof nodeType !== "string"))
    parsedShellDocumentInvariant(field + " node types");
}

function assertParsedArgument(
  source: string,
  argument: ParsedShellArgument,
  field: string,
  allowSynthetic = false,
): void {
  if (typeof argument.synthetic !== "boolean")
    parsedShellDocumentInvariant(field + " synthetic");
  assertParsedWord(source, argument.word, field + " word");
  if (argument.synthetic) {
    if (!allowSynthetic) parsedShellDocumentInvariant(field + " synthetic");
    assertParsedSyntheticStdinArgument(source, argument);
  } else if (argument.word.syntax === "synthetic") {
    parsedShellDocumentInvariant(field + " synthetic");
  }
}

function assertParsedDescriptor(
  source: string,
  descriptor: ParsedShellRedirectDescriptor | null,
  redirectSpan: ParsedShellSpan,
): void {
  if (descriptor === null) return;
  assertParsedSpan(source, descriptor.rawSpan, "redirect descriptor span");
  assertParsedContains(
    redirectSpan,
    descriptor.rawSpan,
    "redirect descriptor span",
  );
  const raw = source.slice(descriptor.rawSpan.start, descriptor.rawSpan.end);
  if (
    !/^\d+$/.test(descriptor.value) ||
    descriptor.value !== descriptor.value.replace(/^0+(?=\d)/, "") ||
    !/^\d+$/.test(raw) ||
    descriptor.value !== canonicalDecimal(raw)
  )
    parsedShellDocumentInvariant("redirect descriptor value");
}

function assertParsedRedirectPrefix(redirect: ParsedShellRedirect): void {
  const descriptor = redirect.descriptor;
  const expectedStart =
    descriptor?.rawSpan.start ?? redirect.operatorSpan.start;
  if (redirect.span.start !== expectedStart)
    parsedShellDocumentInvariant("redirect span start");
  if (
    descriptor !== null &&
    descriptor.rawSpan.end !== redirect.operatorSpan.start
  )
    parsedShellDocumentInvariant("redirect descriptor position");
}

function assertParsedRedirectValuePosition(
  operatorSpan: ParsedShellSpan,
  valueSpan: ParsedShellSpan,
  field: string,
): void {
  if (valueSpan.start < operatorSpan.end) parsedShellDocumentInvariant(field);
}

function isParsedRedirectPayloadGap(
  source: string,
  start: number,
  end: number,
): boolean {
  let index = start;
  while (index < end) {
    const character = source.charCodeAt(index);
    if (character === 32 || character === 9) {
      index++;
      continue;
    }
    if (character !== 92) return false;
    if (source.charCodeAt(index + 1) === 10) {
      index += 2;
      continue;
    }
    if (
      source.charCodeAt(index + 1) === 13 &&
      source.charCodeAt(index + 2) === 10
    ) {
      index += 3;
      continue;
    }
    return false;
  }
  return true;
}

function assertParsedRedirectPayload(
  source: string,
  redirect: ParsedShellFileRedirect | ParsedShellHereStringRedirect,
  payloadSpan: ParsedShellSpan,
  field: string,
): void {
  assertParsedRedirectValuePosition(redirect.operatorSpan, payloadSpan, field);
  if (
    !isParsedRedirectPayloadGap(
      source,
      redirect.operatorSpan.end,
      payloadSpan.start,
    )
  )
    parsedShellDocumentInvariant(field + " gap");
  if (redirect.span.end !== payloadSpan.end)
    parsedShellDocumentInvariant(field + " end");
}

function assertParsedOperator(
  source: string,
  operator: ParsedShellOperator,
  field: string,
): void {
  let text: ParsedShellOperator["text"];
  switch (operator.kind) {
    case "and":
      text = "&&";
      break;
    case "or":
      text = "||";
      break;
    case "pipe":
      text = "|";
      break;
    case "pipe_stderr":
      text = "|&";
      break;
    default:
      return parsedShellDocumentInvariant(field + " kind");
  }
  if (operator.text !== text) parsedShellDocumentInvariant(field + " kind");
  assertParsedSourceText(source, operator.span, operator.text, field + " text");
}

function assertParsedBoundary(
  source: string,
  boundary: ParsedShellBoundary,
  field: string,
): void {
  switch (boundary.kind) {
    case "newline":
      if (boundary.text !== "\n" && boundary.text !== "\r\n")
        parsedShellDocumentInvariant(field + " kind");
      break;
    case "semicolon":
      if (boundary.text !== ";") parsedShellDocumentInvariant(field + " kind");
      break;
    case "background":
      if (boundary.text !== "&") parsedShellDocumentInvariant(field + " kind");
      break;
    case "case":
      if (boundary.text !== ";;") parsedShellDocumentInvariant(field + " kind");
      break;
    default:
      return parsedShellDocumentInvariant(field + " kind");
  }
  assertParsedSourceText(source, boundary.span, boundary.text, field + " text");
}

function parsedCommandForId(
  document: ParsedShellDocument,
  commandId: number,
): ParsedShellCommand {
  if (!Number.isInteger(commandId) || commandId < 0)
    parsedShellDocumentInvariant("command id");
  const command = document.commands[commandId];
  if (command === undefined || command.id !== commandId)
    parsedShellDocumentInvariant("command id");
  return command;
}

function parsedRedirectForId(
  document: ParsedShellDocument,
  redirectId: number,
): ParsedShellRedirect {
  if (!Number.isInteger(redirectId) || redirectId < 0)
    parsedShellDocumentInvariant("redirect id");
  const redirect = document.redirects[redirectId];
  if (redirect === undefined || redirect.id !== redirectId)
    parsedShellDocumentInvariant(
      redirect?.kind === "heredoc" ? "heredoc redirect id" : "redirect id",
    );
  return redirect;
}

function assertParsedAssignment(
  source: string,
  outerSpan: ParsedShellSpan,
  assignment: ParsedShellAssignment,
): void {
  assertParsedSpan(source, assignment.span, "assignment span");
  assertParsedContains(outerSpan, assignment.span, "assignment containment");
  assertParsedSpan(source, assignment.nameSpan, "assignment name span");
  assertParsedContains(
    assignment.span,
    assignment.nameSpan,
    "assignment name span",
  );
  if (
    typeof assignment.name !== "string" ||
    assignment.name.length === 0 ||
    source.slice(assignment.nameSpan.start, assignment.nameSpan.end) !==
      assignment.name ||
    assignment.nameKind !==
      (assignmentIdentifier.test(assignment.name) ? "identifier" : "nonliteral")
  )
    parsedShellDocumentInvariant("assignment name");
  if (!["=", "+="].includes(assignment.operator))
    parsedShellDocumentInvariant("assignment operator");
  if (assignment.value !== null) {
    assertParsedWord(source, assignment.value, "assignment value");
    assertParsedContains(
      assignment.span,
      assignment.value.rawSpan,
      "assignment value span",
    );
  }
}

function assertParsedCommands(document: ParsedShellDocument): void {
  if (!isParsedArray(document.commands))
    parsedShellDocumentInvariant("commands");
  let previousStart = -1;
  for (let index = 0; index < document.commands.length; index++) {
    const command = document.commands[index];
    if (command === undefined || command.id !== index)
      parsedShellDocumentInvariant("command id");
    assertParsedSpan(document.source, command.span, "command span");
    if (command.span.start < previousStart)
      parsedShellDocumentInvariant("command order");
    previousStart = command.span.start;
    assertParsedWord(document.source, command.name, "command name");
    if (
      !isParsedArray(command.assignments) ||
      !isParsedArray(command.arguments) ||
      !isParsedArray(command.redirectIds)
    )
      parsedShellDocumentInvariant("command records");
    assertParsedContains(
      command.span,
      command.name.rawSpan,
      "command name span",
    );
    const memberSpans: ParsedShellSpan[] = [];
    for (const assignment of command.assignments) {
      assertParsedAssignment(document.source, command.span, assignment);
      memberSpans.push(assignment.span);
    }
    memberSpans.push(command.name.rawSpan);
    for (const [index, argument] of command.arguments.entries()) {
      assertParsedArgument(document.source, argument, "command argument", true);
      if (argument.synthetic) {
        if (index !== command.arguments.length - 1)
          parsedShellDocumentInvariant("heredoc stdin argument gap");
        continue;
      }
      assertParsedContains(
        command.span,
        argument.word.rawSpan,
        "command argument span",
      );
      memberSpans.push(argument.word.rawSpan);
    }
    let previousMemberEnd = -1;
    for (const span of memberSpans) {
      if (span.start < previousMemberEnd)
        parsedShellDocumentInvariant("command member order");
      previousMemberEnd = span.end;
    }
  }
}

function assertParsedRedirects(document: ParsedShellDocument): void {
  if (!isParsedArray(document.redirects))
    parsedShellDocumentInvariant("redirects");
  let previousStart = -1;
  let previousEnd = -1;
  for (let index = 0; index < document.redirects.length; index++) {
    const redirect = document.redirects[index];
    if (redirect === undefined || redirect.id !== index)
      parsedShellDocumentInvariant(
        redirect?.kind === "heredoc" ? "heredoc redirect id" : "redirect id",
      );
    assertParsedSpan(document.source, redirect.span, "redirect span");
    if (
      redirect.span.start < previousStart ||
      (redirect.span.start === previousStart && redirect.span.end < previousEnd)
    )
      parsedShellDocumentInvariant("redirect order");
    previousStart = redirect.span.start;
    previousEnd = redirect.span.end;
    parsedCommandForId(document, redirect.ownerId);
    assertParsedDescriptor(document.source, redirect.descriptor, redirect.span);

    if (redirect.kind === "file") {
      const operator: unknown = redirect.operator;
      if (
        operator !== "<" &&
        operator !== ">" &&
        operator !== ">>" &&
        operator !== "&>" &&
        operator !== "&>>" &&
        operator !== "<&" &&
        operator !== ">&" &&
        operator !== ">|"
      )
        parsedShellDocumentInvariant("redirect operator");
      assertParsedSourceText(
        document.source,
        redirect.operatorSpan,
        redirect.operator,
        "redirect operator",
      );
      assertParsedContains(
        redirect.span,
        redirect.operatorSpan,
        "redirect operator span",
      );
      assertParsedRedirectPrefix(redirect);
      if (redirect.destination !== null) {
        assertParsedWord(
          document.source,
          redirect.destination,
          "redirect destination",
        );
        assertParsedContains(
          redirect.span,
          redirect.destination.rawSpan,
          "redirect destination span",
        );
        assertParsedRedirectPayload(
          document.source,
          redirect,
          redirect.destination.rawSpan,
          "redirect destination position",
        );
      } else parsedShellDocumentInvariant("redirect destination");
      if (
        (redirect.operator === "&>" || redirect.operator === "&>>") &&
        redirect.descriptor !== null
      )
        parsedShellDocumentInvariant("stdout redirect descriptor");
      continue;
    }

    if (redirect.kind === "herestring") {
      if ((redirect.operator as unknown) !== "<<<")
        parsedShellDocumentInvariant("herestring operator");
      assertParsedSourceText(
        document.source,
        redirect.operatorSpan,
        "<<<",
        "herestring operator",
      );
      assertParsedContains(
        redirect.span,
        redirect.operatorSpan,
        "herestring operator span",
      );
      assertParsedRedirectPrefix(redirect);
      assertParsedWord(document.source, redirect.value, "herestring value");
      assertParsedContains(
        redirect.span,
        redirect.value.rawSpan,
        "herestring value span",
      );
      assertParsedRedirectPayload(
        document.source,
        redirect,
        redirect.value.rawSpan,
        "herestring value position",
      );
      continue;
    }

    if ((redirect.kind as unknown) !== "heredoc")
      parsedShellDocumentInvariant("redirect kind");
    assertParsedHeredocRedirect(document, redirect);
  }
}

function spansOverlap(left: ParsedShellSpan, right: ParsedShellSpan): boolean {
  return left.start < right.end && right.start < left.end;
}

function assertParsedRedirectExclusivity(
  document: ParsedShellDocument,
  continuedHeredocs: ReadonlyMap<
    number,
    { operator: ParsedShellOperator; statement: ParsedShellUnit }
  >,
  provenance: ParsedUnitProvenance,
): void {
  let heredoc: ParsedShellHeredocRedirect | undefined;
  let nested = new Set<number>();
  let continuation: ReturnType<typeof continuedHeredocs.get>;
  let previous: ParsedShellRedirect | undefined;
  for (const redirect of document.redirects) {
    if (redirect.kind === "heredoc") {
      if (
        (heredoc !== undefined && spansOverlap(heredoc.span, redirect.span)) ||
        (previous !== undefined && spansOverlap(previous.span, redirect.span))
      )
        parsedShellDocumentInvariant("redirect overlap");
      heredoc = redirect;
      nested = new Set(redirect.nestedRedirectIds);
      continuation = continuedHeredocs.get(redirect.id);
      continue;
    }
    if (
      heredoc !== undefined &&
      spansOverlap(heredoc.span, redirect.span) &&
      (redirect.span.start < heredoc.headerSpan.start ||
        redirect.span.end > heredoc.headerSpan.end ||
        (!nested.has(redirect.id) &&
          (continuation === undefined ||
            redirect.span.start < continuation.operator.span.end ||
            !isWithinUnit(
              provenance.commandUnits.get(redirect.ownerId)!,
              continuation.statement,
              provenance.parentUnits,
            ))))
    )
      parsedShellDocumentInvariant("redirect overlap");
    if (previous !== undefined && spansOverlap(previous.span, redirect.span))
      parsedShellDocumentInvariant("redirect overlap");
    previous = redirect;
  }
}

function assertParsedHeredocRedirect(
  document: ParsedShellDocument,
  redirect: ParsedShellHeredocRedirect,
): void {
  const source = document.source;
  if ((redirect.operator as unknown) !== "<<")
    parsedShellDocumentInvariant("heredoc operator");
  assertParsedSourceText(
    source,
    redirect.operatorSpan,
    "<<",
    "heredoc operator",
  );
  assertParsedContains(
    redirect.span,
    redirect.operatorSpan,
    "heredoc operator span",
  );
  assertParsedRedirectPrefix(redirect);
  assertParsedSpan(source, redirect.headerSpan, "heredoc header span");
  assertParsedSpan(
    source,
    redirect.headerLineBreakSpan,
    "heredoc line break span",
  );
  assertParsedSpan(
    source,
    redirect.delimiter.rawSpan,
    "heredoc delimiter span",
  );
  assertParsedSpan(source, redirect.rawBodySpan, "heredoc raw body span");
  assertParsedSpan(source, redirect.contentSpan, "heredoc content span");
  assertParsedSpan(source, redirect.terminatorSpan, "heredoc terminator span");
  assertParsedContains(
    redirect.headerSpan,
    redirect.delimiter.rawSpan,
    "heredoc delimiter span",
  );
  assertParsedContains(
    redirect.span,
    redirect.delimiter.rawSpan,
    "heredoc delimiter redirect span",
  );
  assertParsedContains(
    redirect.headerSpan,
    redirect.operatorSpan,
    "heredoc operator header span",
  );
  assertParsedRedirectValuePosition(
    redirect.operatorSpan,
    redirect.delimiter.rawSpan,
    "heredoc delimiter position",
  );
  assertParsedContains(
    redirect.span,
    redirect.rawBodySpan,
    "heredoc raw body span",
  );
  assertParsedContains(
    redirect.span,
    redirect.terminatorSpan,
    "heredoc terminator span",
  );
  if (
    redirect.headerSpan.end !== redirect.headerLineBreakSpan.start ||
    redirect.headerLineBreakSpan.end !== redirect.rawBodySpan.start ||
    redirect.rawBodySpan.start !== redirect.contentSpan.start ||
    redirect.rawBodySpan.end !== redirect.terminatorSpan.start ||
    redirect.span.end !== redirect.terminatorSpan.end
  )
    parsedShellDocumentInvariant("heredoc span order");
  const rawBody = source.slice(
    redirect.rawBodySpan.start,
    redirect.rawBodySpan.end,
  );
  const expectedContentEnd = rawBody.endsWith("\r\n")
    ? redirect.rawBodySpan.end - 2
    : rawBody.endsWith("\n")
      ? redirect.rawBodySpan.end - 1
      : redirect.rawBodySpan.end;
  if (redirect.contentSpan.end !== expectedContentEnd)
    parsedShellDocumentInvariant("heredoc content span");
  const lineBreak = source.slice(
    redirect.headerLineBreakSpan.start,
    redirect.headerLineBreakSpan.end,
  );
  if (lineBreak !== "\n" && lineBreak !== "\r\n")
    parsedShellDocumentInvariant("heredoc line break");
  if (
    typeof redirect.delimiter.value !== "string" ||
    redirect.delimiter.value.length === 0 ||
    typeof redirect.delimiter.quoted !== "boolean"
  )
    parsedShellDocumentInvariant("heredoc delimiter");
  const delimiter = source.slice(
    redirect.delimiter.rawSpan.start,
    redirect.delimiter.rawSpan.end,
  );
  if (
    redirect.delimiter.quoted
      ? delimiter !== "'" + redirect.delimiter.value + "'" &&
        delimiter !== '"' + redirect.delimiter.value + '"'
      : delimiter !== redirect.delimiter.value
  )
    parsedShellDocumentInvariant("heredoc delimiter");
  if (
    source.slice(redirect.terminatorSpan.start, redirect.terminatorSpan.end) !==
    redirect.delimiter.value
  )
    parsedShellDocumentInvariant("heredoc terminator");
  if (!isParsedArray(redirect.header.arguments))
    parsedShellDocumentInvariant("heredoc header arguments");
  for (const argument of redirect.header.arguments) {
    assertParsedArgument(source, argument, "heredoc header argument");
    assertParsedContains(
      redirect.headerSpan,
      argument.word.rawSpan,
      "heredoc header argument span",
    );
  }
  if (!isParsedArray(redirect.nestedRedirectIds))
    parsedShellDocumentInvariant("nested redirect ids");
  const nested = new Set<number>();
  for (const nestedId of redirect.nestedRedirectIds) {
    if (nested.has(nestedId))
      parsedShellDocumentInvariant("nested redirect id");
    nested.add(nestedId);
    const nestedRedirect = parsedRedirectForId(document, nestedId);
    if (
      nestedRedirect.id === redirect.id ||
      nestedRedirect.ownerId !== redirect.ownerId
    )
      parsedShellDocumentInvariant("nested redirect owner");
    assertParsedContains(
      redirect.headerSpan,
      nestedRedirect.span,
      "nested redirect span",
    );
    if (!document.commands[redirect.ownerId]!.redirectIds.includes(nestedId))
      parsedShellDocumentInvariant("nested redirect membership");
  }
}

function assertParsedRedirectMembership(document: ParsedShellDocument): void {
  const counts = new Array<number>(document.redirects.length).fill(0);
  for (const command of document.commands) {
    const ids = new Set<number>();
    const owned: ParsedShellRedirect[] = [];
    for (const redirectId of command.redirectIds) {
      if (ids.has(redirectId))
        parsedShellDocumentInvariant("redirect owner membership");
      ids.add(redirectId);
      const redirect = parsedRedirectForId(document, redirectId);
      if (redirect.ownerId !== command.id)
        parsedShellDocumentInvariant("redirect owner");
      owned.push(redirect);
      counts[redirectId] = (counts[redirectId] ?? 0) + 1;
    }
    const dash = command.arguments.at(-1);
    const recorded = dash?.synthetic ? dash.word.rawSpan.start : null;
    if (recorded !== recoveredDashStart(document.source, command, owned))
      parsedShellDocumentInvariant("heredoc stdin argument gap");
  }
  for (let index = 0; index < counts.length; index++)
    if (counts[index] !== 1)
      parsedShellDocumentInvariant("redirect owner membership");
}

function assertParsedUnit(
  document: ParsedShellDocument,
  unit: ParsedShellUnit,
  field: string,
  provenance: ParsedUnitProvenance,
): void {
  const pending = [unit];
  while (pending.length > 0) {
    const current = pending.pop()!;
    assertParsedUnitNode(
      document,
      current,
      current === unit ? field : current.kind,
      provenance,
    );
    const children = parsedUnitChildren(current);
    for (let index = children.length - 1; index >= 0; index--) {
      const child = children[index]!;
      provenance.parentUnits.set(child, { parent: current, index });
      pending.push(child);
    }
  }
}

function assertParsedUnitNode(
  document: ParsedShellDocument,
  unit: ParsedShellUnit,
  field: string,
  provenance: ParsedUnitProvenance,
): void {
  const source = document.source;
  assertParsedSpan(source, unit.span, field + " span");
  if (unit.kind === "command") {
    const command = parsedCommandForId(document, unit.commandId);
    if (provenance.commandUnits.has(command.id))
      parsedShellDocumentInvariant("command unit references");
    provenance.commandUnitIds.push(command.id);
    provenance.commandUnits.set(command.id, unit);
    return;
  }
  if (unit.kind === "assignments") {
    if (!isParsedArray(unit.assignments) || unit.assignments.length === 0)
      parsedShellDocumentInvariant("assignment unit records");
    let end = unit.span.start;
    for (const assignment of unit.assignments) {
      assertParsedAssignment(source, unit.span, assignment);
      if (assignment.span.start < end)
        parsedShellDocumentInvariant("assignment unit order");
      end = assignment.span.end;
    }
    if (
      unit.assignments[0]!.span.start !== unit.span.start ||
      end !== unit.span.end
    )
      parsedShellDocumentInvariant("assignment unit envelope");
    return;
  }
  if (unit.kind === "opaque") {
    const reason: unknown = unit.reason;
    if (
      (reason !== "unsupported_construct" && reason !== "control_body") ||
      typeof unit.nodeType !== "string" ||
      unit.nodeType.length === 0
    )
      parsedShellDocumentInvariant(field + " opaque");
    return;
  }
  if (unit.kind === "redirected_statement") {
    assertParsedSpan(source, unit.body.span, field + " body span");
    assertParsedContains(unit.span, unit.body.span, field + " body span");
    if (!isParsedArray(unit.redirectIds))
      parsedShellDocumentInvariant(field + " redirect ids");
    const ownerId = parsedRightEdgeCommandId(unit.body);
    const ids = new Set<number>();
    for (const redirectId of unit.redirectIds) {
      if (ids.has(redirectId))
        parsedShellDocumentInvariant(field + " redirect id");
      ids.add(redirectId);
      const redirect = parsedRedirectForId(document, redirectId);
      if (ownerId === null || redirect.ownerId !== ownerId)
        parsedShellDocumentInvariant(field + " redirect owner");
      assertParsedContains(
        unit.span,
        redirect.kind === "heredoc"
          ? redirect.delimiter.rawSpan
          : redirect.span,
        field + " redirect span",
      );
      if (provenance.redirectedUnits.has(redirect.id))
        parsedShellDocumentInvariant("redirect unit envelope");
      provenance.redirectedUnits.set(redirect.id, unit);
      provenance.wrapperRedirectIds.add(redirect.id);
    }
    return;
  }
  const kind: unknown = unit.kind;
  if (kind !== "program" && kind !== "list" && kind !== "pipeline")
    parsedShellDocumentInvariant(field + " kind");
  if (!isParsedArray(unit.children))
    parsedShellDocumentInvariant(field + " children");
  for (let index = 0; index < unit.children.length; index++) {
    const child = unit.children[index]!;
    assertParsedSpan(source, child.span, field + " child span");
    assertParsedContains(unit.span, child.span, field + " child span");
    if (index > 0 && child.span.start < unit.children[index - 1]!.span.end)
      parsedShellDocumentInvariant(field + " child order");
  }
  if (unit.kind === "program") {
    if (!isParsedArray(unit.boundaries))
      parsedShellDocumentInvariant(field + " boundaries");
    let precedingIndex = -1;
    let previousEnd = -1;
    for (const boundary of unit.boundaries) {
      assertParsedBoundary(source, boundary, field + " boundary");
      assertParsedContains(unit.span, boundary.span, field + " boundary span");
      if (boundary.span.start < previousEnd)
        parsedShellDocumentInvariant(field + " boundary order");
      previousEnd = boundary.span.end;
      while (
        precedingIndex + 1 < unit.children.length &&
        unit.children[precedingIndex + 1]!.span.end <= boundary.span.start
      )
        precedingIndex++;
      const next = unit.children[precedingIndex + 1];
      if (
        precedingIndex < 0 ||
        (next !== undefined && boundary.span.end > next.span.start)
      )
        parsedShellDocumentInvariant(field + " boundary position");
    }
    return;
  }
  if (
    unit.children.length < 2 ||
    !isParsedArray(unit.operators) ||
    unit.operators.length !== unit.children.length - 1
  )
    parsedShellDocumentInvariant(field + " operator count");
  for (let child of unit.children) {
    while (child.kind === "redirected_statement") child = child.body;
    if (
      child.kind === "list" ||
      (unit.kind === "pipeline" && child.kind === "pipeline")
    )
      parsedShellDocumentInvariant(field + " infix operand");
  }
  for (let index = 0; index < unit.operators.length; index++) {
    const operator = unit.operators[index]!;
    const isPipe = operator.kind === "pipe" || operator.kind === "pipe_stderr";
    if (isPipe !== (unit.kind === "pipeline"))
      parsedShellDocumentInvariant(field + " infix operator");
    const before = unit.children[index]!;
    const after = unit.children[index + 1]!;
    assertParsedOperator(source, operator, field + " operator");
    assertParsedContains(unit.span, operator.span, field + " operator span");
    if (
      operator.span.start < before.span.end ||
      operator.span.end > after.span.start
    )
      parsedShellDocumentInvariant(field + " operator position");
  }
}

function assertParsedCommandUnitReferences(
  document: ParsedShellDocument,
  commandUnitIds: readonly number[],
): void {
  if (
    commandUnitIds.length !== document.commands.length ||
    commandUnitIds.some((commandId, index) => commandId !== index)
  )
    parsedShellDocumentInvariant("command unit references");
}

function assertParsedUnitStarts(
  document: ParsedShellDocument,
  unit: ParsedShellUnit,
  provenance: ParsedUnitProvenance,
  starts: ParsedUnitStarts,
): number | null {
  return foldParsedShellUnit<number | null>(unit, (current, childStarts) =>
    assertParsedUnitStart(document, current, childStarts, provenance, starts),
  );
}

function assertParsedUnitStart(
  document: ParsedShellDocument,
  unit: ParsedShellUnit,
  childStarts: readonly (number | null)[],
  provenance: ParsedUnitProvenance,
  starts: ParsedUnitStarts,
): number | null {
  if (unit.kind === "command") {
    const command = parsedCommandForId(document, unit.commandId);
    if (provenance.commandUnits.get(command.id) !== unit)
      parsedShellDocumentInvariant("command unit references");
    const directRedirectIds = command.redirectIds.filter(
      (redirectId) =>
        !provenance.wrapperRedirectIds.has(redirectId) &&
        !provenance.nestedRedirectIds.has(redirectId),
    );
    const memberStarts = [
      command.name.rawSpan.start,
      ...command.assignments.map((assignment) => assignment.span.start),
      ...command.arguments
        .filter((argument) => !argument.synthetic)
        .map((argument) => argument.word.rawSpan.start),
      ...directRedirectIds.map(
        (redirectId) => parsedRedirectForId(document, redirectId).span.start,
      ),
    ];
    const start = memberStarts.reduce((first, member) =>
      Math.min(first, member),
    );
    if (unit.span.start !== start)
      parsedShellDocumentInvariant("command unit start");
    const commandMembers = [
      command.name.rawSpan,
      ...command.assignments.map((assignment) => assignment.span),
    ];
    for (const member of commandMembers) {
      if (member.start < unit.span.end && member.end > unit.span.end)
        parsedShellDocumentInvariant("command unit end");
      if (member.start >= unit.span.end)
        parsedShellDocumentInvariant("command unit end");
    }
    for (const redirectId of directRedirectIds)
      assertParsedContains(
        unit.span,
        parsedRedirectForId(document, redirectId).span,
        "command unit redirect span",
      );
    const wrapperRedirects = command.redirectIds
      .filter((redirectId) => provenance.wrapperRedirectIds.has(redirectId))
      .map((redirectId) => parsedRedirectForId(document, redirectId));
    for (const argument of command.arguments) {
      if (argument.synthetic) continue;
      const span = argument.word.rawSpan;
      if (span.start < unit.span.end) {
        if (span.end > unit.span.end)
          parsedShellDocumentInvariant("command unit end");
        continue;
      }
      const detachedSuffix = wrapperRedirects.some(
        (redirect) =>
          (redirect.span.start < unit.span.end &&
            redirect.span.end > unit.span.end) ||
          (redirect.span.start >= unit.span.end &&
            redirect.span.end <= span.start),
      );
      if (!detachedSuffix) parsedShellDocumentInvariant("command unit end");
    }
    starts.command.set(command.id, start);
    return start;
  }

  if (unit.kind === "opaque" || unit.kind === "assignments")
    return unit.span.start;

  if (unit.kind === "redirected_statement") {
    const bodyStart = childStarts[0] as number | null;
    const redirectStarts = unit.redirectIds.map((redirectId) => {
      if (provenance.redirectedUnits.get(redirectId) !== unit)
        parsedShellDocumentInvariant("redirect unit envelope");
      return parsedRedirectForId(document, redirectId).span.start;
    });
    const memberStarts = [
      ...(bodyStart === null ? [] : [bodyStart]),
      ...redirectStarts,
    ];
    if (memberStarts.length === 0) return null;
    const start = memberStarts.reduce((first, member) =>
      Math.min(first, member),
    );
    if (unit.span.start !== start)
      parsedShellDocumentInvariant("redirected statement unit start");
    for (const redirectId of unit.redirectIds)
      starts.redirected.set(redirectId, start);
    return start;
  }

  if (unit.kind === "program") return null;

  const start = childStarts[0];
  if (start === null || start === undefined) return null;
  if (unit.span.start !== start)
    parsedShellDocumentInvariant(unit.kind + " unit start");
  return start;
}

function parsedRedirectUnitEnvelopes(
  document: ParsedShellDocument,
  starts: ParsedUnitStarts,
): ReadonlyMap<number, number> {
  const envelopes = new Map<number, number>();
  for (const redirect of document.redirects) {
    const envelope =
      starts.redirected.get(redirect.id) ??
      starts.command.get(redirect.ownerId);
    if (envelope === undefined)
      parsedShellDocumentInvariant("redirect unit envelope");
    envelopes.set(redirect.id, envelope);
  }
  return envelopes;
}

function isWithinUnit(
  unit: ParsedShellUnit,
  ancestor: ParsedShellUnit,
  parents: ParsedUnitProvenance["parentUnits"],
): boolean {
  for (
    let current: ParsedShellUnit | undefined = unit;
    current !== undefined;
    current = parents.get(current)?.parent
  )
    if (current === ancestor) return true;
  return false;
}

function parsedContinuedHeredocs(
  document: ParsedShellDocument,
  { redirectedUnits, parentUnits }: ParsedUnitProvenance,
) {
  const continued = new Map<
    number,
    { operator: ParsedShellOperator; statement: ParsedShellUnit }
  >();
  for (const redirect of document.redirects) {
    if (redirect.kind !== "heredoc") continue;
    const owner = redirectedUnits.get(redirect.id);
    if (owner === undefined || redirect.span.end <= owner.span.end) continue;
    let operator: ParsedShellOperator | undefined;
    let statement: ParsedShellUnit = owner;
    for (
      let edge = parentUnits.get(statement);
      edge !== undefined && edge.parent.kind !== "program";
      edge = parentUnits.get(statement)
    ) {
      const { parent, index } = edge;
      if (parent.kind === "list" || parent.kind === "pipeline")
        operator ??= parent.operators[index];
      statement = parent;
    }
    if (
      operator === undefined ||
      owner.span.end !== operator.span.start ||
      operator.span.end >= redirect.headerSpan.end ||
      redirect.span.end > statement.span.end
    )
      parsedShellDocumentInvariant("heredoc continuation anchor");
    continued.set(redirect.id, { operator, statement });
  }
  return continued;
}

function assertParsedHeredocHeaderAnchors(
  document: ParsedShellDocument,
  redirectUnitEnvelopes: ReadonlyMap<number, number>,
): void {
  for (const redirect of document.redirects) {
    if (redirect.kind !== "heredoc") continue;
    const envelope = redirectUnitEnvelopes.get(redirect.id);
    if (envelope === undefined || redirect.headerSpan.start !== envelope)
      parsedShellDocumentInvariant("heredoc header start");
  }
}

function parsedUnitChildren(unit: ParsedShellUnit): readonly ParsedShellUnit[] {
  switch (unit.kind) {
    case "program":
    case "list":
    case "pipeline":
      return unit.children;
    case "redirected_statement":
      return [unit.body];
    default:
      return [];
  }
}

export function foldParsedShellUnit<R>(
  root: ParsedShellUnit,
  combine: (unit: ParsedShellUnit, children: R[]) => R,
): R {
  return reduceTree(root, parsedUnitChildren, combine);
}

function parsedRightEdgeCommandId(unit: ParsedShellUnit): number | null {
  let current: ParsedShellUnit | undefined = unit;
  while (current !== undefined) {
    if (current.kind === "command") return current.commandId;
    current = parsedUnitChildren(current).at(-1);
  }
  return null;
}

function assertParsedSyntheticStdinArgument(
  source: string,
  argument: ParsedShellArgument,
): void {
  if (!argument.synthetic)
    parsedShellDocumentInvariant("heredoc stdin argument");
  const word = literalParsedWord(argument.word, "heredoc stdin argument");
  if (
    word.syntax !== "synthetic" ||
    word.value !== "-" ||
    word.quoteKind !== null ||
    source.slice(word.rawSpan.start, word.rawSpan.end) !== "-" ||
    !sameParsedSpan(word.rawSpan, word.projection.span) ||
    word.projection.points.length !== 2 ||
    word.projection.points[0]!.child !== 0 ||
    word.projection.points[0]!.parent !== 0 ||
    word.projection.points[1]!.child !== 1 ||
    word.projection.points[1]!.parent !== 1
  )
    parsedShellDocumentInvariant("heredoc stdin argument");
}

function finalizeDocument(
  source: string,
  root: Node,
  nativeRedirects: readonly NativeRedirect[],
  forcedTerminators: ReadonlySet<number>,
): ParseResult {
  if (root.type !== "program")
    return {
      ok: false,
      reason: "unsafe_shell_syntax",
      issue: "error_node",
      completePrefix: null,
      span: nodeSpan(root),
    };
  const commandNodes: Node[] = [];
  collectCommandNodes(root, commandNodes);
  commandNodes.sort(
    (a, b) => a.startIndex - b.startIndex || a.endIndex - b.endIndex,
  );
  const trailingArgumentsByCommandId = new Map<number, Node[]>();
  for (const entry of nativeRedirects) {
    const redirectNode = entry.node;
    if (
      redirectNode.type !== "file_redirect" ||
      redirectNode.parent?.type === "heredoc_redirect"
    )
      continue;
    const trailing = nativeFileRedirectLayout(redirectNode, source).suffixNodes;
    if (trailing.length === 0) continue;
    const { owner } = entry;
    if (owner === null) continue;
    const existing = trailingArgumentsByCommandId.get(owner.id) ?? [];
    for (const node of trailing) existing.push(node);
    trailingArgumentsByCommandId.set(owner.id, existing);
  }
  const state: NormalizationState = {
    source,
    forcedTerminators,
    commandIds: new Map(commandNodes.map((node, index) => [node.id, index])),
    commands: [],
    commandByNativeId: new Map(),
    redirects: [],
    redirectByNativeId: new Map(),
  };
  commandNodes.forEach((node, id) => {
    const nameNode = commandNameNode(node);
    const argumentNodes = [
      ...node.childrenForFieldName("argument"),
      ...(trailingArgumentsByCommandId.get(node.id) ?? []),
    ].sort((a, b) => a.startIndex - b.startIndex);
    const assignments = node.children
      .filter((child) => child.type === "variable_assignment")
      .map((child) => normalizeAssignment(child, state));
    const command: CommandTemp = {
      node,
      id,
      name: decodeWordNode(nameNode, source),
      assignments,
      arguments: argumentNodes.map((child) => ({
        word: decodeWordNode(child, source, false, null, true),
        synthetic: false,
      })),
      directNativeRedirectIds: [],
      span: nodeSpan(node),
    };
    command.span = normalizedCommandSpan(command, state);
    state.commands.push(command);
    state.commandByNativeId.set(node.id, command);
  });
  let program: ParsedShellUnit;
  try {
    const heredocNodes: Node[] = [];
    collectHeredocNodes(root, heredocNodes);
    heredocNodes.sort((a, b) => {
      const aSpan = nodeSpan(a);
      const bSpan = nodeSpan(b);
      return aSpan.start - bSpan.start || aSpan.end - bSpan.end;
    });
    for (const heredocNode of heredocNodes) {
      const ownerNode = heredocOwnerNode(heredocNode);
      const ownerNativeId = ownerNode?.id ?? null;
      const wrapper = redirectedStatementAncestor(heredocNode);
      let headerStart =
        wrapper === null
          ? nodeSpan(heredocNode).start
          : nodeSpan(wrapper).start;
      let ancestor = heredocNode.parent;
      while (ancestor !== null) {
        if (ancestor.type === "ERROR") {
          headerStart = ancestor.startIndex;
          break;
        }
        ancestor = ancestor.parent;
      }
      if (ownerNode !== null && nativeHeredocContinuation(heredocNode) !== null)
        headerStart = ownerNode.startIndex;
      const publish = ownerNode !== null && state.commandIds.has(ownerNode.id);
      ensureRedirect(heredocNode, ownerNativeId, headerStart, state, publish);
      if (ownerNode === null)
        throwInvalid("missing_owner", nodeSpan(heredocNode));
    }
    program = normalizeUnit(root, state);
    if (program.kind !== "program")
      throw new Error("program normalization invariant");
    const redirectResult = redirectRecords(state);
    const redirectIdByNativeId = redirectResult.idByNativeId;
    const redirectsByOwner = new Map<number, ParsedShellRedirect[]>();
    for (const redirect of redirectResult.redirects) {
      const owned = redirectsByOwner.get(redirect.ownerId) ?? [];
      owned.push(redirect);
      redirectsByOwner.set(redirect.ownerId, owned);
    }
    const commands = state.commands.map((command) => {
      const owned = redirectsByOwner.get(command.id) ?? [];
      addSyntheticDash(command, owned, source);
      return {
        id: command.id,
        span: command.span,
        name: command.name,
        assignments: command.assignments,
        arguments: command.arguments,
        redirectIds: owned.map((redirect) => redirect.id),
      } satisfies ParsedShellCommand;
    });
    const mappedProgram = mapRedirectedUnitIds(program, redirectIdByNativeId);
    // A native << token may absorb an adjacent word. Preserve failures
    // from normalization before checking the published operator spans.
    for (const redirect of redirectResult.redirects) {
      if (redirect.kind !== "heredoc") continue;
      const { start, end } = redirect.operatorSpan;
      if (source.slice(start, end) !== "<<")
        return {
          ok: false,
          reason: "unsafe_shell_syntax",
          issue: "heredoc_operator",
          span: redirect.operatorSpan,
        };
    }
    return {
      ok: true,
      document: {
        source,
        program: mappedProgram,
        commands,
        redirects: redirectResult.redirects,
      },
    };
  } catch (error: unknown) {
    if (error instanceof TypedNormalizationFailure) return error.result;
    throw error;
  }
}

function mapRedirectedUnitIds(
  unit: ParsedShellUnit,
  redirectIds: Map<number, number>,
): Extract<ParsedShellUnit, { kind: "program" }> {
  const repaired = foldParsedShellUnit<ParsedShellUnit>(
    unit,
    (value, children) => {
      if (value.kind === "redirected_statement")
        return {
          ...value,
          body: children[0]!,
          redirectIds: value.redirectIds.map((nativeId) => {
            const id = redirectIds.get(nativeId);
            if (id === undefined)
              throw new Error("redirected unit id invariant");
            return id;
          }),
        };
      if (
        value.kind === "program" ||
        value.kind === "list" ||
        value.kind === "pipeline"
      )
        return { ...value, children };
      return value;
    },
  );
  if (repaired.kind !== "program") throw new Error("program repair invariant");
  return repaired;
}

function precedingHeredocOwner(
  children: readonly Node[],
  before: number,
): Node | null {
  for (let index = before - 1; index >= 0; index--) {
    const child = children[index]!;
    if (child.type === "command" || child.type === "redirected_statement")
      return child;
  }
  return null;
}

function incompleteNativeHeredoc(
  node: Node,
  errorsWithPrecedingOwner: ReadonlyMap<number, Node>,
): Node | null {
  if (node.type === "heredoc_body") return null;
  if (
    node.type === "heredoc_start" ||
    (node.type === "heredoc_end" && node.isMissing)
  ) {
    const parent = node.parent;
    if (parent?.type === "heredoc_redirect")
      return incompleteNativeHeredoc(parent, errorsWithPrecedingOwner);
  }
  if (node.type === "heredoc_redirect") {
    const operator = redirectOperator(node);
    let start: Node | null = null;
    let body: Node | null = null;
    let end: Node | null = null;
    for (const child of node.namedChildren) {
      if (child.type === "heredoc_start") start = child;
      else if (child.type === "heredoc_body") body = child;
      else if (child.type === "heredoc_end") end = child;
    }
    if (body !== null && end !== null && !end.isMissing) return null;
    if (
      start !== null &&
      (operator.type === "<<" || operator.type === "<<-") &&
      operator.endIndex <= start.startIndex &&
      heredocOwnerNode(node) !== null
    )
      return node;
    return null;
  }
  if (!node.isError) return null;
  const children = node.children;
  let startIndex = -1;
  let hasEnd = false;
  for (let index = 0; index < children.length; index++) {
    const child = children[index]!;
    if (child.type === "heredoc_start") startIndex = index;
    else if (child.type === "heredoc_end") hasEnd = true;
  }
  if (startIndex <= 0 || hasEnd) return null;
  for (const child of walkNodes(node, (current) =>
    current.id === node.id ? children : shellSyntaxChildren(current),
  )) {
    if (
      child.id !== node.id &&
      child.type !== "heredoc_body" &&
      (child.isError || child.isMissing)
    )
      return null;
  }
  const operator = children[startIndex - 1]!;
  if (operator.type !== "<<" && operator.type !== "<<-") return null;
  if (operator.startIndex === operator.endIndex) return null;
  return precedingHeredocOwner(children, startIndex - 1) !== null ||
    errorsWithPrecedingOwner.has(node.id)
    ? node
    : null;
}

function isWordBoundaryToken(node: Pick<Node, "type">): boolean {
  switch (node.type) {
    case "command_name":
    case "variable_assignment":
    case "heredoc_start":
    case "word":
    case "number":
    case "string":
    case "raw_string":
    case "ansi_c_string":
    case "translated_string":
    case "concatenation":
    case "expansion":
    case "simple_expansion":
    case "command_substitution":
    case "process_substitution":
    case "arithmetic_expansion":
      return true;
    default:
      return false;
  }
}

function findStatementLineBreak(
  node: Node,
  source: string,
): ParsedShellSpan | null {
  switch (shellLinePolicy.regions.get(node.type)) {
    case "direct":
      return firstShellLineBreak(
        node.children,
        source,
        node.startIndex,
        node.endIndex,
      );
    case "header": {
      const body = node.children.find(({ type }) => type === "heredoc_body");
      if (body === undefined) return null;
      const tokens = shellLineTokens(node);
      const lastHeader = tokens
        .filter(
          (token) =>
            token.startIndex < body.startIndex &&
            token.endIndex <= body.startIndex,
        )
        .at(-1)!;
      return firstShellLineBreak(
        tokens,
        source,
        node.startIndex,
        shellLineTokenEnd(lastHeader, source),
      );
    }
    default:
      return null;
  }
}

function findWordBoundaryDisagreement(
  root: Node,
  source: string,
): ParsedShellSpan | null {
  // Bash blanks are space, tab and newline. CyDo also treats CRLF as newline.
  // The grammar's extras and scanner's iswspace can drop other whitespace.
  const droppedSpace = /\\[ \t]|[\v\f]|\r(?!\n)|[^\x00-\x7f\P{White_Space}]/u;
  const gapHasDroppedSpace = (start: number, end: number): boolean => {
    if (start >= end) return false;
    const gap = source.slice(start, source[end] === "\n" ? end + 1 : end);
    return droppedSpace.test(gap);
  };
  let end = 0;
  let folded: ParsedShellSpan | null = null;
  for (const node of walkNodes(root, shellSyntaxChildren)) {
    const lineBreak = findStatementLineBreak(node, source);
    if (
      lineBreak !== null &&
      (folded === null || lineBreak.start < folded.start)
    )
      folded = lineBreak;
    if (node.type !== "heredoc_body" && node.childCount !== 0) continue;
    if (gapHasDroppedSpace(end, node.startIndex))
      return folded !== null && folded.start <= end
        ? folded
        : sourceSpan(source, end, node.startIndex);
    end = node.endIndex;
  }
  if (folded !== null) return folded;
  if (gapHasDroppedSpace(end, source.length))
    return sourceSpan(source, end, source.length);

  type LexicalNode = { node: Node; shellWords: boolean };
  type Edges = { first: Node; last: Node };
  const isSubstitution = (node: Node): boolean =>
    node.type === "command_substitution" ||
    node.type === "process_substitution";
  let disagreement: ParsedShellSpan | null = null;
  reduceTree<LexicalNode, Edges>(
    { node: root, shellWords: true },
    ({ node, shellWords }) => {
      // Quoting and expression syntax compose a word. A substitution starts
      // its own shell word context inside that word.
      const children = shellSyntaxChildren(node);
      const childShellWords =
        isSubstitution(node) || (shellWords && !isWordBoundaryToken(node));
      // Arithmetic compounds and subscripts contain expressions. A C-style
      // for loop switches back to shell syntax only in its body.
      const expression =
        node.type === "subscript" ||
        (node.type === "compound_statement" && children[0]?.type === "((");
      const loopBody =
        node.type === "c_style_for_statement"
          ? node.childForFieldName("body")
          : null;
      return children.map((child) => ({
        node: child,
        shellWords:
          childShellWords &&
          !expression &&
          (loopBody === null || child.id === loopBody.id),
      }));
    },
    ({ node, shellWords }, children) => {
      if (children.length === 0) return { first: node, last: node };
      const word = isWordBoundaryToken(node);
      const substitution = isSubstitution(node);

      if (disagreement === null && (substitution || (shellWords && !word))) {
        const destinationEnd =
          node.type === "file_redirect"
            ? nativeFileRedirectLayout(node, source).logicalEnd
            : -1;
        // The opening and closing tokens delimit the substitution body.
        const firstJoin = substitution ? 2 : 1;
        const end = children.length - (substitution ? 1 : 0);
        for (let index = firstJoin; index < end; index++) {
          const left = children[index - 1]!.last;
          const right = children[index]!.first;
          if (
            right.startIndex >= destinationEnd &&
            isWordBoundaryToken(left) &&
            (left.endIndex === right.startIndex ||
              isWordContinuationGap(source, left.endIndex, right.startIndex)) &&
            (isWordBoundaryToken(right) ||
              (!/[ \t\n|&;()<>]/.test(source[right.startIndex]!) &&
                !source.startsWith("\r\n", right.startIndex)))
          ) {
            disagreement = nodeSpan(right);
            break;
          }
        }
      }
      return word
        ? { first: node, last: node }
        : { first: children[0]!.first, last: children.at(-1)!.last };
    },
  );
  return disagreement;
}

function firstNativeLineFold(
  roots: readonly (Node | null)[],
  source: string,
): ParsedShellSpan | null {
  let first: ParsedShellSpan | null = null;
  for (const root of roots) {
    if (root === null) continue;
    for (const node of walkNodes(root, shellSyntaxChildren)) {
      const fold = findStatementLineBreak(node, source);
      if (fold !== null && (first === null || fold.start < first.start))
        first = fold;
    }
  }
  return first;
}

function wordBoundaryRejection(
  span: ParsedShellSpan,
): Extract<ParseResult, { reason: "unsafe_shell_syntax" }> {
  return {
    ok: false,
    reason: "unsafe_shell_syntax",
    issue: "word_boundary",
    span,
  };
}

function scanSyntax(
  root: Node,
  source: string,
  redirects: readonly NativeRedirect[],
): SyntaxScanFailure | null {
  const unsupported = unsupportedRedirectFailure(source, root, redirects);
  if (
    unsupported !== null &&
    (!("completePrefix" in unsupported) || !root.hasError)
  )
    return { failure: unsupported };
  const errors: Node[] = [];
  const errorsWithPrecedingOwner = new Map<number, Node>();
  for (const node of walkNodes(root, (parent) => {
    const children = shellSyntaxChildren(parent);
    if (!parent.hasError) return children;

    let precedingOwner: Node | null = null;
    for (const child of children) {
      if (precedingOwner !== null && child.isError)
        errorsWithPrecedingOwner.set(child.id, precedingOwner);
      if (child.type === "command" || child.type === "redirected_statement")
        precedingOwner = child;
    }
    return children;
  })) {
    if (node.isError || node.isMissing) errors.push(node);
  }
  const failurePositions = errors.map((error) => error.startIndex);
  let heredoc: Node | null = null;
  for (const error of errors) {
    const incomplete = incompleteNativeHeredoc(error, errorsWithPrecedingOwner);
    if (incomplete === null) continue;
    heredoc ??= incomplete;
    failurePositions.push(incomplete.startIndex);
  }
  if (unsupported !== null) {
    if (failurePositions.length !== 0)
      failurePositions.push(unsupported.span.start);
    return { failure: unsupported, failurePositions };
  }
  if (errors.length > 0) {
    for (const error of errors) {
      const next = error.nextSibling;
      const header = error.parent;
      if (
        header?.type === "heredoc_redirect" &&
        error.children.length === 1 &&
        error.firstChild?.type === "<" &&
        next?.type === "file_redirect" &&
        next.firstChild?.type === "<" &&
        next.startIndex === error.endIndex
      ) {
        const fold =
          firstNativeLineFold(
            [
              redirectedStatementAncestor(header) ??
                heredocOwnerNode(header) ??
                header,
            ],
            source,
          ) ??
          firstShellLineBreak(
            shellLineTokens(header),
            source,
            header.startIndex,
            next.endIndex,
          );
        if (fold !== null) return { failure: wordBoundaryRejection(fold) };
        return {
          failure: {
            ok: false,
            reason: "invalid_heredoc",
            issue: "same_line",
            span: sourceSpan(source, error.startIndex, next.endIndex),
          },
        };
      }
    }
    if (heredoc !== null) {
      const following = heredoc.nextNamedSibling;
      const second =
        heredoc.isError && following?.type === "redirected_statement"
          ? following
              .childrenForFieldName("redirect")
              .find((redirect) => redirect.type === "heredoc_redirect")
          : undefined;
      if (second !== undefined) {
        const nativeFold = firstNativeLineFold(
          [
            errorsWithPrecedingOwner.get(heredoc.id) ?? null,
            heredoc,
            following,
          ],
          source,
        );
        const firstHeaderFold = firstShellLineBreak(
          shellLineTokens(heredoc),
          source,
          heredoc.startIndex,
          heredoc.endIndex,
        );
        const fold =
          firstHeaderFold !== null &&
          (nativeFold === null || firstHeaderFold.start < nativeFold.start)
            ? firstHeaderFold
            : nativeFold;
        if (fold !== null) return { failure: wordBoundaryRejection(fold) };

        const parent = heredoc.parent!;
        const between = firstShellLineBreak(
          shellLineTokens(parent),
          source,
          heredoc.endIndex,
          second.startIndex,
        );
        const betweenStatements = firstShellLineBreak(
          parent.children,
          source,
          heredoc.endIndex,
          second.startIndex,
        );
        if (between !== null && between.start !== betweenStatements?.start)
          return { failure: wordBoundaryRejection(between) };

        if (between === null) {
          return {
            failure: {
              ok: false,
              reason: "invalid_heredoc",
              issue: "same_line",
              span: nodeSpan(heredoc),
            },
          };
        }
      }
      return {
        failure: {
          ok: false,
          reason: "invalid_heredoc",
          issue: "incomplete",
          completePrefix: null,
          span:
            heredoc.type === "heredoc_start"
              ? nodeSpan(
                  errors.find(
                    (error) =>
                      error.startIndex <= heredoc.startIndex &&
                      error.endIndex >= heredoc.endIndex,
                  ) ?? heredoc,
                )
              : nodeSpan(heredoc),
        },
        failurePositions,
      };
    }
  }
  if (errors.length > 0) {
    errors.sort(
      (a, b) => a.startIndex - b.startIndex || a.endIndex - b.endIndex,
    );
    const first = errors[0]!;
    return {
      failure: {
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: first.isMissing ? "missing_node" : "error_node",
        span: nodeSpan(first),
        completePrefix: null,
      },
      failurePositions,
    };
  }
  const boundary = findWordBoundaryDisagreement(root, source);
  return boundary === null
    ? null
    : { failure: wordBoundaryRejection(boundary) };
}

type SyntaxScanFailure = {
  failure: Exclude<ParseResult, { ok: true }>;
  failurePositions?: readonly number[];
};

export function earliestShellFailurePosition(
  positions: readonly number[],
): number | null {
  return positions.length === 0
    ? null
    : positions.reduce((earliest, position) => Math.min(earliest, position));
}

type NativeChildSpan = ParsedShellSpan & { type: string };

function completePrefixCandidate(
  root: Node,
  source: string,
  errorStart: number,
): { end: number; children: NativeChildSpan[] } | null {
  if (root.type !== "program") return null;
  const nativeChildren = root.children;
  const children: NativeChildSpan[] = [];
  let end = 0;
  let count = 0;
  for (const [index, child] of nativeChildren.entries()) {
    if (child.endIndex > errorStart || child.hasError) break;
    children.push({ ...nodeSpan(child), type: child.type });
    let boundary = child.endIndex;
    if (child.type !== ";") {
      // Only horizontal blanks can separate a complete child from its newline.
      const gapEnd = Math.min(
        errorStart,
        nativeChildren[index + 1]?.startIndex ?? source.length,
      );
      while (
        boundary < gapEnd &&
        (source[boundary] === " " || source[boundary] === "\t")
      )
        boundary++;
      const lineBreak = firstShellLineBreak(
        nativeChildren,
        source,
        boundary,
        Math.min(gapEnd, boundary + 2),
      );
      if (lineBreak?.start !== boundary) continue;
      boundary = lineBreak.end;
    }
    if (boundary === source.length) continue;
    end = boundary;
    count = children.length;
  }
  return end === 0 ? null : { end, children: children.slice(0, count) };
}

// Bash can combine a semicolon with these tokens via its `;;`, `;&` and `;;&` operators.
const semicolonMergingTokens = new Set([
  ";",
  ";;",
  ";&",
  ";;&",
  "&",
  "&&",
  "&>",
  "&>>",
]);

function verifyForcedTerminators(
  root: Node,
  source: string,
  forced: ReadonlySet<number>,
): boolean {
  if (root.hasError) return false;

  const nodes = [...walkNodes(root, (node) => node.children)];
  const leaves = nodes.filter((node) => node.childCount === 0);
  const leafIndexes = new Map(
    leaves.map((leaf, index) => [leaf.startIndex, index]),
  );
  for (const position of forced) {
    const index = leafIndexes.get(position);
    if (index === undefined) return false;
    const separator = leaves[index]!;
    if (separator.type !== ";" || separator.endIndex !== position + 1)
      return false;
    const next = leaves[index + 1];
    if (
      next !== undefined &&
      semicolonMergingTokens.has(next.type) &&
      (next.startIndex === position + 1 ||
        isWordContinuationGap(source, position + 1, next.startIndex))
    )
      return false;
  }

  for (const node of nodes) {
    if (node.type !== "heredoc_redirect") continue;
    const body = node.children.find(({ type }) => type === "heredoc_body")!;
    for (const position of forced)
      if (node.startIndex < position && position < body.startIndex)
        return false;
  }
  return true;
}

// A fresh parse per fold makes an unbounded loop quadratic as inputs grow.
// Spike 57458 found that incremental reuse changes trees and still scales
// non-linearly.
const maxNativeLineFoldRounds = 16;

function reparseNativeLineFolds(
  parser: Parser,
  original: Tree,
  source: string,
): { tree: Tree; forced: ReadonlySet<number> } | null {
  let fold = firstNativeLineFold([original.rootNode], source);
  if (fold === null) return null;

  const forced = new Set<number>();
  let parsedText = source;
  let tree: Tree | null = null;
  try {
    do {
      const position = fold.end - 1;
      if (forced.has(position)) throw new Error("repeated native line fold");
      if (forced.size === maxNativeLineFoldRounds) return null;
      forced.add(position);
      parsedText =
        parsedText.slice(0, position) + ";" + parsedText.slice(position + 1);
      tree?.delete();
      tree = null;
      tree = parser.parse(parsedText);
      if (tree === null) return null;
      fold = firstNativeLineFold([tree.rootNode], source);
    } while (fold !== null);

    if (!verifyForcedTerminators(tree.rootNode, source, forced)) return null;
    const result = { tree, forced };
    tree = null;
    return result;
  } finally {
    tree?.delete();
  }
}

async function parseSource(
  source: string,
  expectedChildren?: readonly NativeChildSpan[],
): Promise<ParseResult> {
  try {
    await getInitialization();
  } catch {
    return { ok: false, reason: "parser_initialization_failed" };
  }
  const parser = initializedParser;
  if (parser === undefined) throw new Error("initialized parser invariant");
  let tree: Tree | null = null;
  try {
    tree = parser.parse(source);
    if (tree === null)
      return {
        ok: false,
        reason: "unsafe_shell_syntax",
        issue: "no_tree",
        span: sourceSpan(source, 0, 0),
      };
    const reparsed = reparseNativeLineFolds(parser, tree, source);
    if (reparsed !== null) {
      tree.delete();
      tree = reparsed.tree;
    }
    const root = tree.rootNode;
    const redirects = collectRedirectNodes(root);
    const syntaxFailure = scanSyntax(root, source, redirects);
    const result =
      syntaxFailure === null
        ? finalizeDocument(
            source,
            root,
            redirects,
            reparsed?.forced ?? new Set(),
          )
        : syntaxFailure.failure;
    if (!result.ok) {
      if (expectedChildren !== undefined || !("completePrefix" in result))
        return result;
      const errorStart = earliestShellFailurePosition(
        syntaxFailure?.failurePositions ??
          (result.issue === "incomplete" ? [result.span.start] : []),
      );
      if (errorStart === null) return result;
      const candidate = completePrefixCandidate(root, source, errorStart);
      if (candidate === null) return result;
      tree.delete();
      tree = null;
      const prefix = await parseSource(
        source.slice(0, candidate.end),
        candidate.children,
      );
      return prefix.ok
        ? { ...result, completePrefix: prefix.document }
        : result;
    }
    if (expectedChildren !== undefined) {
      const children = root.children;
      const matches =
        expectedChildren.length === children.length &&
        expectedChildren.every(({ start, end, type }, index) => {
          const child = children[index]!;
          return (
            child.type === type &&
            child.startIndex === start &&
            child.endIndex === end
          );
        });
      if (!matches)
        return {
          ok: false,
          reason: "unsafe_shell_syntax",
          issue: "error_node",
          span: nodeSpan(root),
          completePrefix: null,
        };
    }
    return result;
  } finally {
    if (tree !== null) tree.delete();
  }
}
