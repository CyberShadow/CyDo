import { readdirSync, readFileSync } from "node:fs";
import { basename, join } from "node:path";
import { pathToFileURL } from "node:url";

// Unicode categories approximate D UniversalAlpha in both source and config.
const identifier = String.raw`[_\p{L}\p{Nl}][_\p{L}\p{Nl}\p{Nd}\p{M}]*`;
const word = new RegExp(identifier, "uy");
const moduleName = identifier + String.raw`(?:\.` + identifier + ")*";
const patternSyntax = new RegExp("^" + moduleName + "(?:\\.?\\*)?$", "u");
const internalModule = "cydo\\." + moduleName;
const entrySyntax = new RegExp("^(prod|test) (" + internalModule + " -> " + internalModule + ")$", "u");
const horizontalSpace = /[ \t\v\f]*/y;
const endOfLine = /\r\n|[\n\r\u2028\u2029]/;
const delimiters = new Map([["(", ")"], ["[", "]"], ["{", "}"], ["<", ">"]]);

function balanced(source, start, open, close) {
  let depth = 1;
  let end = start;
  while (depth) {
    if (end >= source.length) return source.length + 1;
    if (source.startsWith(open, end)) {
      depth++;
      end += open.length;
    } else if (source.startsWith(close, end)) {
      depth--;
      end += close.length;
    } else {
      end++;
    }
  }
  return end;
}

function commentEnd(source, start) {
  switch (source.slice(start, start + 2)) {
    case "//": {
      const length = source.slice(start + 2).search(endOfLine);
      return length < 0 ? source.length : start + 2 + length;
    }
    case "/*": {
      const end = source.indexOf("*/", start + 2);
      return end < 0 ? source.length + 1 : end + 2;
    }
    case "/+":
      return balanced(source, start + 2, "/+", "+/");
    default:
      return start;
  }
}

function triviaEnd(source, start) {
  const comment = commentEnd(source, start);
  if (comment > start || source[start] !== "#") return comment;

  const startOfDirective = start + 1;
  const length = source.slice(startOfDirective).search(endOfLine);
  const end = length < 0 ? source.length : startOfDirective + length;
  if (start === 0 && source[1] === "!") return end;

  // The directive is lexical metadata even between tokens of a declaration.
  let offset = startOfDirective;
  while (offset < end) {
    horizontalSpace.lastIndex = offset;
    horizontalSpace.test(source);
    offset = horizontalSpace.lastIndex;
    const comment = commentEnd(source, offset);
    if (comment === offset) break;
    offset = comment;
  }
  word.lastIndex = offset;
  return offset < end && word.exec(source)?.[0] === "line" ? end : start;
}

const moduleNameSyntax = new RegExp("^" + moduleName + "$", "u");
const identifierSyntax = new RegExp("^" + identifier + "$", "u");

function isToolSource(path) {
  return path.startsWith("tools/");
}

function parseImport(tokens, index, literal = false) {
  const at = (index) => tokens[index]?.value;
  const targets = [];
  let end = index + 1;
  do {
    const renamed = at(end + 1) === "=" && identifierSyntax.test(at(end) ?? "");
    if (renamed) end += 2;
    if (!identifierSyntax.test(at(end) ?? "")) {
      if (literal) break;
      return undefined;
    }
    let target = at(end++);
    while (at(end) === ".") {
      if (!identifierSyntax.test(at(end + 1) ?? "")) {
        if (literal) break;
        return undefined;
      }
      target += "." + at(end + 1);
      end += 2;
    }
    targets.push({ target, selective: !renamed && at(end) === ":" });
    if (at(end) !== ",") break;
    end++;
  } while (true);

  if (at(end) === ":" && targets.length) {
    const symbols = [];
    targets.at(-1).symbols = symbols;
    do {
      end++;
      if (at(end + 1) === "=" && identifierSyntax.test(at(end) ?? "")) end += 2;
      if (!identifierSyntax.test(at(end) ?? "")) {
        if (literal) break;
        return undefined;
      }
      symbols.push(at(end++));
    } while (at(end) === ",");
  }

  // A mixin can supply the rest of the import declaration later.
  if (literal) return { targets, end };
  if (at(end) === ";") return { targets, end: end + 1 };
}

// This heuristic needs an import declaration with a literal target in one
// payload. Runtime format substitutions and concatenated pieces can hide it.
function checkLiteralImports(path, line, tokens, literalImports) {
  for (const [index, token] of tokens.entries()) {
    if (token.value !== "import") continue;
    const declaration = parseImport(tokens, index, true);
    if (!isToolSource(path) && declaration.targets.some(({ target }) => target === "cydo" || target.startsWith("cydo."))) {
      throw new Error(path + ":" + line + ": layering: literal contains an internal import");
    }
    for (const site of declaration.targets) literalImports.push({ ...site, line });
  }
}

class LexError extends Error {}

const escapedCharacters = { t: "\t", v: "\v", f: "\f", r: "\r", n: "\n" };

function decodeQuotedText(text) {
  return text.replace(/\\(?:x([\da-fA-F]{2})|u([\da-fA-F]{4})|U([\da-fA-F]{8})|([0-7]{1,3})|([^]))/gu,
    (escape, byte, short, long, octal, character) => {
      if (character !== undefined) return escapedCharacters[character] ?? character;
      const codePoint = octal ? parseInt(octal, 8) : parseInt(byte ?? short ?? long, 16);
      return codePoint <= 0x10ffff ? String.fromCodePoint(codePoint) : escape;
    });
}

function tokenize(path, source, literalImports, firstLine = 1) {
  const lineEnding = new RegExp(endOfLine.source, "y");
  let offset = 0;
  let line = firstLine;

  function consume(end) {
    if (end <= offset || end > source.length) {
      throw new LexError(path + ":" + line + ": unterminated comment or literal");
    }
    const value = source.slice(offset, end);
    line += value.split(endOfLine).length - 1;
    offset = end;
    return value;
  }

  function next() {
    const start = offset;
    const startLine = line;
    const char = String.fromCodePoint(source.codePointAt(start));
    const pair = source.slice(start, start + 2);
    const end = triviaEnd(source, start);
    if (end > start) {
      consume(end);
      return;
    }

    let literal;
    if (pair === "q{") {
      consume(start + 2);
      let depth = 1;
      const payload = [];
      while (depth && offset < source.length) {
        const token = next();
        if (!token) continue;
        if (token.value === "{") depth++;
        if (token.value === "}") depth--;
        if (depth) payload.push(token);
      }
      if (depth) throw new LexError(path + ":" + startLine + ": unterminated token string");
      checkLiteralImports(path, startLine, payload, literalImports);
      return { value: "<literal>", line: startLine };
    } else if (pair === 'q"') {
      const open = String.fromCodePoint(source.codePointAt(start + 2));
      const content = start + 2 + open.length;
      const close = delimiters.get(open);
      if (close) {
        literal = consume(balanced(source, content, open, close) + 1).slice(3, -2);
      } else {
        word.lastIndex = start + 2;
        const delimiter = word.exec(source)?.[0];
        if (delimiter && source.slice(word.lastIndex, word.lastIndex + 2).search(endOfLine) === 0) {
          const terminator = new RegExp("(?:" + endOfLine.source + ")" + delimiter + '"', "gu");
          terminator.lastIndex = word.lastIndex;
          const openerLength = 2 + delimiter.length;
          literal = consume(terminator.test(source) ? terminator.lastIndex : source.length + 1)
            .slice(openerLength, -delimiter.length - 1);
        } else {
          const ending = open + '"';
          const end = source.indexOf(ending, content);
          literal = consume(end < 0 ? source.length + 1 : end + ending.length)
            .slice(2 + open.length, -ending.length);
        }
      }
    } else if (char === "\x60" || pair === 'r"' || pair === 'x"') {
      const quote = char === "\x60" ? start : start + 1;
      const end = source.indexOf(source[quote], quote + 1);
      literal = consume(end < 0 ? source.length + 1 : end + 1).slice(quote - start + 1, -1);
      if (pair === 'x"') literal = Buffer.from(literal.replace(/\s/g, ""), "hex").toString("utf8");
    } else if (char === '"' || char === "'") {
      let end = start + 1;
      while (end < source.length && source[end] !== char) {
        end += source[end] === "\\" ? 2 : 1;
      }
      const quoted = consume(end + 1);
      if (char === '"') literal = decodeQuotedText(quoted.slice(1, -1));
      else return { value: "<literal>", line: startLine };
    }
    if (literal !== undefined) {
      // Ordinary strings may contain prose. Token strings above must lex as D.
      try {
        checkLiteralImports(path, startLine, tokenize(path, literal, literalImports, startLine), literalImports);
      } catch (error) {
        if (!(error instanceof LexError)) throw error;
      }
      return { value: "<literal>", line: startLine };
    }

    lineEnding.lastIndex = start;
    if (lineEnding.test(source)) {
      consume(lineEnding.lastIndex);
      return;
    }
    word.lastIndex = start;
    const value = word.exec(source)?.[0] ?? char;
    consume(start + value.length);
    if (!/^\s$/.test(value)) return { value, line: startLine };
  }

  const tokens = [];
  while (offset < source.length) {
    const token = next();
    if (token) tokens.push(token);
  }
  return tokens;
}

// Storage classes, protection and other attribute keywords (AttributeSpecifier).
const keywordAttributes = new Set(["abstract", "auto", "const", "export", "final", "immutable", "inout",
  "nothrow", "override", "private", "protected", "public", "pure", "ref", "return", "scope", "shared",
  "static", "synchronized", "__gshared"]);
// Attribute keywords that may take an argument list.
const parameterizedAttributes = new Set(["align", "deprecated", "extern", "package", "pragma"]);
// Keywords in FunctionContracts and FunctionBody.
const contractKeywords = ["in", "out", "do", "body"];
const statementHeaders = new Set(["for", "foreach", "foreach_reverse", "scope",
  "switch", "synchronized", "while", "with"]);

export function scanSource(path, source) {
  const literalImports = [];
  const tokens = tokenize(path, source, literalImports);
  const at = (index) => tokens[index]?.value;
  const imports = [];
  const externalImports = [];

  function fail(index, message) {
    throw new Error(path + ":" + (tokens[index] ?? tokens.at(-1)).line + ": layering: " + message);
  }

  // `( … )` or `[ … ]`: an expression, whose `{ }` are function literal bodies.
  function group(index, test) {
    const open = at(index);
    const close = open === "(" ? ")" : "]";
    index++;
    while (at(index) !== close) {
      if (index >= tokens.length) fail(index, "unterminated " + open);
      if ([")", "]", "}"].includes(at(index))) fail(index, "unbalanced " + at(index));
      if (at(index) === "(" || at(index) === "[") index = group(index, test);
      else if (at(index) === "{") index = block(index, test);
      else index++;
    }
    return index + 1;
  }

  function block(index, test) {
    if (at(index) !== "{") fail(index, "expected {");
    index = items(index + 1, test);
    if (at(index) !== "}") fail(index, "unterminated {");
    return index + 1;
  }

  // DeclDefs or a statement list, up to the closing brace of the scope.
  function items(index, test) {
    while (index < tokens.length && at(index) !== "}") index = item(index, test);
    return index;
  }

  // Index after the keyword of a Condition (`version (…)`, `debug`, `debug (…)`, `static if (…)`)
  // or of an `if (…)` statement, which shares the then/else shape.
  function conditionKeywordEnd(index) {
    if (at(index) === "static" && at(index + 1) === "if") index++;
    if (at(index) === "debug" && at(index + 1) !== "=") return index + 1;
    if (["version", "if"].includes(at(index)) && at(index + 1) === "(") return index + 1;
    return undefined;
  }

  function attributesEnd(index, test) {
    for (;;) {
      const value = at(index);
      if (keywordAttributes.has(value) && at(index + 1) !== "(") index++;
      else if (parameterizedAttributes.has(value)) index = at(index + 1) === "(" ? group(index + 1, test) : index + 1;
      else if (value === "@" && at(index + 1) === "(") index = group(index + 1, test);
      else if (value === "@") {
        index += 2;
        if (at(index) === "!") index = at(index + 1) === "(" ? group(index + 1, test) : index + 2;
        if (at(index) === "(") index = group(index, test);
      } else return index;
    }
  }

  function caseLabelEnd(index, test) {
    if (at(index) === "default") return index + 2;
    let ternaries = 0;
    for (let end = index + 1; end < tokens.length;) {
      const value = at(end);
      if (value === "(" || value === "[") {
        end = group(end, test);
        continue;
      }
      if (value === "{") {
        end = block(end, test);
        continue;
      }
      if (value === "?") ternaries++;
      if (value === ":") {
        if (ternaries === 0) {
          if (at(end + 1) === "." && at(end + 2) === "." && at(end + 3) === "case") {
            return caseLabelEnd(end + 3, test);
          }
          return end + 1;
        }
        ternaries--;
      }
      if (value === "}" || value === ";") break;
      end++;
    }
    fail(index, "unterminated case label");
  }

  // Test context must not extend past the governed item. Only a condition or
  // attribute prefix can make a colon govern the remainder of a scope.
  // Later statements under a conditional case, a condition or multi-clause
  // statement after a named label, and unrecognized attributes can end test
  // context early and report prod. A conditional statement with an unparenthesized
  // function literal can end at its closing brace, before a call suffix or an
  // else, catch or while clause. Later imports can be labelled prod, and a valid
  // do () { ... }(); while (...); can be rejected.
  // The contextual keyword body can be mistaken for a contract continuation
  // if it names a type immediately after a bodiless interface contract.
  function item(index, test) {
    if (at(index) === "unittest") return block(index + 1, true);
    if (at(index) === "import" && at(index + 1) !== "(") return importDeclaration(index, test);
    if (at(index) === "case" || at(index) === "default" && at(index + 1) === ":") {
      const body = caseLabelEnd(index, test);
      return ["case", "default", "}"].includes(at(body)) ? body : item(body, test);
    }
    if (at(index) === "do") {
      const end = item(index + 1, test);
      if (at(end) !== "while" || at(end + 1) !== "(") fail(end, "expected do-while condition");
      const semicolon = group(end + 1, test);
      if (at(semicolon) !== ";") fail(semicolon, "expected ; after do-while condition");
      return semicolon + 1;
    }
    if (at(index) === "try") {
      index = item(index + 1, test);
      while (at(index) === "catch" || at(index) === "finally") {
        index = at(index) === "catch" && at(index + 1) === "(" ? group(index + 1, test) : index + 1;
        index = item(index, test);
      }
      return index;
    }
    let end = conditionKeywordEnd(index);
    if (end !== undefined) {
      const unittest = at(index) === "version" && at(index + 2) === "unittest" && at(index + 3) === ")";
      end = at(end) === "(" ? group(end, test) : end;
      if (at(end) === ":") return items(end + 1, test || unittest);
      end = item(end, test || unittest);
      if (at(end) !== "else") return end;
      return at(end + 1) === ":" ? items(end + 2, test) : item(end + 1, test);
    }
    const header = at(index) === "static" && ["foreach", "foreach_reverse"].includes(at(index + 1))
      ? index + 1 : index;
    if (statementHeaders.has(at(header)) && at(header + 1) === "(") {
      return item(group(header + 1, test), test);
    }
    end = attributesEnd(index, test);
    if (end === index) return declaration(index, test);
    return at(end) === ":" ? items(end + 1, test) : item(end, test);
  }

  // A block contract: `in {`, `out {`, `out () {`, `out (result) {`. An expression contract always has `;`.
  function opensContract(index) {
    return ["in", "out"].includes(at(index - 1)) ||
      at(index - 1) === ")" && (at(index - 2) === "(" && at(index - 3) === "out" ||
        at(index - 3) === "(" && at(index - 4) === "out");
  }

  // Any other declaration or statement: ends at `;`, or at a brace body that is not
  // a block contract followed by more of the function, nor part of an initializer.
  function declaration(index, test) {
    let initializer = false;
    while (index < tokens.length && at(index) !== "}") {
      const value = at(index);
      if (value === ";") return index + 1;
      if (value === ")" || value === "]") fail(index, "unbalanced " + value);
      if (value === "import" && at(index + 1) !== "(") return importDeclaration(index, test);
      if (value === "(" || value === "[") {
        index = group(index, test);
      } else if (value === "{") {
        const contract = opensContract(index);
        index = block(index, test);
        if (!initializer && !(contract && contractKeywords.includes(at(index)))) return index;
      } else {
        if (value === "=") initializer = true;
        index++;
      }
    }
    return index;
  }

  function importDeclaration(index, test) {
    const { line } = tokens[index];
    const kind = test ? "test" : "prod";
    const declaration = parseImport(tokens, index);
    if (!declaration) fail(index, "invalid import declaration");
    for (const site of declaration.targets) {
      if (site.target.startsWith("cydo.")) imports.push({ target: site.target, line, kind });
      else externalImports.push({ ...site, line, kind });
    }
    return declaration.end;
  }

  const moduleIndex = isToolSource(path) ? 0 : attributesEnd(0, false);
  let name = basename(path, ".d");
  let start = 0;
  if (at(moduleIndex) === "module") {
    const moduleEnd = tokens.findIndex(({ value }, index) => index > moduleIndex && value === ";");
    if (moduleEnd < 0) throw new Error(path + ": missing module declaration");
    name = tokens.slice(moduleIndex + 1, moduleEnd).map(({ value }) => value).join("");
    start = moduleEnd + 1;
  } else if (!isToolSource(path)) {
    throw new Error(path + ": missing module declaration");
  }
  const end = items(start, false);
  if (end < tokens.length) fail(end, "unbalanced }");
  return { name, path, tokens, imports, externalImports, literalImports };
}

function configLines(text) {
  return text.split("\n").flatMap((raw, index) => {
    const value = raw.split("#", 1)[0].trim();
    return value ? [{ value, line: index + 1 }] : [];
  });
}

function modulePatterns(text, line) {
  return text.split(/\s+/).map((pattern) => {
    if (!patternSyntax.test(pattern)) {
      throw new Error("scripts/layering/layers.txt:" + line + ": invalid pattern " + pattern);
    }
    return { pattern, prefix: pattern.replace(/\*$/, ""), wildcard: pattern.endsWith("*"), line };
  });
}

function matchesPattern(name, { prefix, wildcard }) {
  return wildcard ? name.startsWith(prefix) : name === prefix;
}

function placeModules(modules, text) {
  const layers = [];
  const patterns = [];
  const restrictions = [];
  const restrictedSymbols = new Map();
  const forbiddenIdentifiers = new Set();
  for (const { value, line } of configLines(text)) {
    const header = /^layer ([\w-]+)$/.exec(value);
    if (header) {
      layers.push(header[1]);
      continue;
    }
    const symbolRestriction = /^restrict-symbols\s+([^:]+):\s+(.+)$/.exec(value);
    if (symbolRestriction) {
      const targets = symbolRestriction[1].trim().split(/\s+/);
      const symbols = symbolRestriction[2].trim().split(/\s+/);
      if (targets.some((target) => !moduleNameSyntax.test(target)) ||
          symbols.some((symbol) => !identifierSyntax.test(symbol))) {
        throw new Error("scripts/layering/layers.txt:" + line + ": invalid restricted symbol rule");
      }
      for (const target of targets) {
        const denied = restrictedSymbols.get(target) ?? new Set();
        for (const symbol of symbols) denied.add(symbol);
        restrictedSymbols.set(target, denied);
      }
      continue;
    }
    const forbidden = /^forbid-identifier\s+(\S+)$/.exec(value);
    if (forbidden) {
      if (!identifierSyntax.test(forbidden[1])) {
        throw new Error("scripts/layering/layers.txt:" + line + ": invalid forbidden identifier");
      }
      forbiddenIdentifiers.add(forbidden[1]);
      continue;
    }
    const restriction = /^(restrict|restrict-selective)\s+(\S+(?:\s+\S+)*):\s+(\S+(?:\s+\S+)*)$/.exec(value);
    if (restriction) {
      const allowed = modulePatterns(restriction[3], line);
      if (allowed.some(({ prefix }) => !prefix.startsWith("cydo."))) {
        throw new Error("scripts/layering/layers.txt:" + line + ": expected cydo module patterns after restrict colon");
      }
      restrictions.push({
        targets: modulePatterns(restriction[2], line),
        allowed,
        selectiveOnly: restriction[1] === "restrict-selective",
      });
      continue;
    }
    const component = /^([\w-]+):\s+(\S+(?:\s+\S+)*)$/.exec(value);
    if (!component || !layers.length) {
      throw new Error("scripts/layering/layers.txt:" + line + ": invalid rule");
    }
    for (const pattern of modulePatterns(component[2], line)) {
      patterns.push({
        ...pattern,
        rank: layers.length - 1,
        component: layers.at(-1) + "/" + component[1],
      });
    }
  }
  const matched = new Set();
  const placement = new Map();
  for (const { name, path } of modules) {
    if (isToolSource(path)) continue;
    const matches = patterns.filter((pattern) => matchesPattern(name, pattern));
    if (!matches.length) throw new Error(path + ": unplaced module " + name);
    for (const match of matches) matched.add(match);
    matches.sort((a, b) => b.prefix.length - a.prefix.length);
    const best = matches[0];
    const tie = matches.find((match) =>
      match.prefix.length === best.prefix.length && match.component !== best.component,
    );
    if (tie) throw new Error(path + ": ambiguous placement for " + name + " in " + best.component + " and " + tie.component);
    placement.set(name, best);
  }
  for (const rule of patterns) {
    if (!matched.has(rule)) {
      throw new Error("scripts/layering/layers.txt:" + rule.line + ": unmatched pattern " + rule.pattern);
    }
  }
  return { layers, placement, restrictions, restrictedSymbols, forbiddenIdentifiers };
}

function allowedTargets(layer, layers) {
  const lower = layers.slice(layer.rank + 1);
  return layer.component + " may import: its own component" +
    (lower.length ? "; layers " + lower.join(", ") : "") + ".";
}

export function checkLayering(modules, layersText, allowlistText) {
  const { layers, placement, restrictions, restrictedSymbols, forbiddenIdentifiers } = placeModules(modules, layersText);
  const entries = new Map();
  for (const { value, line } of configLines(allowlistText)) {
    const entry = entrySyntax.exec(value);
    if (!entry || entries.has(entry[2])) {
      throw new Error("scripts/layering/allowlist.txt:" + line + ": invalid or duplicate entry");
    }
    entries.set(entry[2], { kind: entry[1], line });
  }

  const edges = new Map();
  const diagnostics = [];
  let newViolations = 0;
  let staleEntries = 0;
  const matchedRestrictions = new Set();
  for (const { name, path, tokens, imports, externalImports, literalImports } of modules) {
    for (const { value, line } of tokens) {
      if (!forbiddenIdentifiers.has(value)) continue;
      diagnostics.push(path + ":" + line + ": layering: " + name + " uses forbidden identifier " + value);
      newViolations++;
    }
    for (const { target, line, symbols } of [...externalImports, ...literalImports]) {
      const denied = restrictedSymbols.get(target);
      if (!denied || !symbols) continue;
      for (const symbol of symbols) {
        if (!denied.has(symbol)) continue;
        diagnostics.push(path + ":" + line + ": layering: " + name + " imports restricted symbol " +
          symbol + " from " + target);
        newViolations++;
      }
    }
    for (const { targets, allowed, selectiveOnly } of restrictions) {
      const permitted = !isToolSource(path) && allowed.some((pattern) => matchesPattern(name, pattern));
      for (const { target, line, selective } of [...externalImports, ...imports]) {
        const matches = targets.filter((pattern) => matchesPattern(target, pattern));
        if (!matches.length) continue;
        for (const match of matches) matchedRestrictions.add(match);
        if (permitted || (selectiveOnly && selective)) continue;
        diagnostics.push(path + ":" + line + ": layering: " + name + " imports " + target +
          ", which " + (selectiveOnly ? "requires an unrenamed selective import outside " : "only ") +
          allowed.map(({ pattern }) => pattern).join(", ") + (selectiveOnly ? "" : " may import"));
        newViolations++;
      }
      for (const { target, line, selective } of literalImports) {
        const matches = targets.filter((pattern) => matchesPattern(target, pattern));
        if (!matches.length) continue;
        for (const match of matches) matchedRestrictions.add(match);
        if (selectiveOnly && (permitted || selective)) continue;
        diagnostics.push(path + ":" + line + ": layering: literal contains a restricted import of " + target);
        newViolations++;
      }
    }
    if (isToolSource(path)) continue;
    const from = placement.get(name);
    for (const { target, line, kind } of imports) {
      const to = placement.get(target);
      if (!to) throw new Error(path + ":" + line + ": layering: unknown import target " + target);
      if (from.component === to.component || to.rank > from.rank) continue;

      const edge = name + " -> " + target;
      if (!edges.has(edge) || kind === "prod") edges.set(edge, kind);
      const exception = entries.get(edge);
      if (exception?.kind === "prod" || exception?.kind === kind) continue;

      const context = kind === "test" ? "unittest" : "production";
      const reason = to.rank < from.rank ? "is in a higher layer" : "is in a sibling component";
      const fix = "  Fix: move the needed declaration down, invert the dependency (pass a delegate / XHost struct)" +
        (kind === "test" ? ", or move this unittest to a module in a layer that may import both" : "") +
        " (see scripts/layering/layers.txt header).";
      diagnostics.push([
        path + ":" + line + ": layering: " + name + " (" + from.component + ", " + context + ") imports " +
          target + " (" + to.component + "), which " + reason + ".",
        "  " + allowedTargets(from, layers),
        fix,
      ].join("\n"));
      newViolations++;
    }
  }
  for (const { targets } of restrictions) {
    for (const rule of targets) {
      if (matchedRestrictions.has(rule)) continue;
      diagnostics.push("scripts/layering/layers.txt:" + rule.line + ": layering: unmatched restrict pattern " + rule.pattern);
      staleEntries++;
    }
  }
  for (const [edge, { kind, line }] of entries) {
    const actual = edges.get(edge);
    const location = "scripts/layering/allowlist.txt:" + line + ": layering: " + edge;
    if (!actual) {
      diagnostics.push(location + " is stale, delete line " + line);
      staleEntries++;
    } else if (kind === "prod" && actual === "test") {
      diagnostics.push(location + " has only unittest sites, downgrade to " + "\x60test\x60");
      staleEntries++;
    }
  }
  const violations = [...edges.keys()].sort().map((edge) => edges.get(edge) + " " + edge + "\n").join("");
  return { violations, diagnostics, newViolations, staleEntries };
}

const appPath = "source/cydo/server/app.d";
const appRatchetPath = "scripts/layering/app-ratchet.txt";

export function checkAppRatchet(source, ratchetText) {
  const limits = /^max-lines ([1-9][0-9]*)\nmax-test-seams (0|[1-9][0-9]*)\n(?![\s\S])/.exec(ratchetText);
  if (!limits || !limits.slice(1).map(Number).every(Number.isSafeInteger)) {
    throw new Error(appRatchetPath + ":1: layering: invalid ratchet limits");
  }
  const maxLines = Number(limits[1]);
  const maxSeams = Number(limits[2]);
  const diagnostics = [];
  const tokens = tokenize(appPath, source, []);
  const report = (line, message) => diagnostics.push(appPath + ":" + line + ": layering: " + message);
  let seams = 0;
  for (const [index, { value, line }] of tokens.entries()) {
    if (value === "unittest" && tokens[index + 1]?.value === "{") {
      report(line, 'unittest block in app.d; move the test into a <topic>_test.d module next to the service it tests (see AGENTS.md "Backend layering")');
    }
    if (value === "version" && tokens[index + 1]?.value === "(" &&
        tokens[index + 2]?.value === "unittest" && tokens[index + 3]?.value === ")") {
      seams++;
      if (seams === maxSeams + 1) {
        report(line, "app.d exceeds its maximum of " + maxSeams +
          " version (unittest) seams: test the extracted service directly instead of adding test seams to App");
      }
    }
  }

  const lines = source.split(endOfLine);
  if (lines.at(-1) === "") lines.pop();
  const lineCount = lines.length;
  if (lineCount > maxLines) {
    report(maxLines + 1, "app.d grew to " + lineCount + " lines (max " + maxLines +
      '): extract the new code into a service under source/cydo/server/ instead of adding it to App; see AGENTS.md "Backend layering"');
  } else if (lineCount < maxLines - 100) {
    report(1, "app.d shrank to " + lineCount + " lines (max " + maxLines +
      "): lower the recorded maximum in " + appRatchetPath + " to " + lineCount);
  }
  return diagnostics;
}

function* sourceFiles(directory) {
  for (const entry of readdirSync(directory, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
    const path = join(directory, entry.name);
    if (entry.isDirectory()) yield* sourceFiles(path);
    else if (entry.isFile() && path.endsWith(".d")) yield path;
  }
}

function main(args) {
  const appDiagnostics = args.length === 0
    ? checkAppRatchet(readFileSync(appPath, "utf8"), readFileSync(appRatchetPath, "utf8"))
    : [];
  const modules = ["source", "tools"].flatMap((directory) =>
    Array.from(sourceFiles(directory), (path) => scanSource(path, readFileSync(path, "utf8"))),
  );
  const layersText = readFileSync("scripts/layering/layers.txt", "utf8");
  if (args.length === 2 && args[0] === "--explain") {
    const { layers, placement } = placeModules(modules, layersText);
    const layer = placement.get(args[1]);
    if (!layer) throw new Error("Unknown module " + args[1]);
    console.log(args[1] + " is in " + layer.component + ".");
    console.log(allowedTargets(layer, layers));
  } else if (args.length === 1 && args[0] === "--violations") {
    process.stdout.write(checkLayering(modules, layersText, "").violations);
  } else if (args.length === 0) {
    const allowlistText = readFileSync("scripts/layering/allowlist.txt", "utf8");
    const result = checkLayering(modules, layersText, allowlistText);
    for (const diagnostic of [...result.diagnostics, ...appDiagnostics]) console.error(diagnostic);
    console.log("layering: " + result.newViolations + " new violations, " + result.staleEntries + " stale entries");
    if (result.diagnostics.length || appDiagnostics.length) process.exitCode = 1;
  } else {
    throw new Error("Usage: node scripts/layering/check.mjs [--violations | --explain <module>]");
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
