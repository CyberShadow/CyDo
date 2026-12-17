const { createHash } = require("node:crypto");
const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { parseArgs } = require("node:util");

const missingSdkModules = new Set([
  "@anthropic-ai/sdk/resources/beta/messages/messages.mjs",
  "@anthropic-ai/sdk/resources",
  "@modelcontextprotocol/sdk/types.js",
  "@modelcontextprotocol/sdk/server/mcp.js",
  "child_process",
  "crypto",
  "stream",
  "zod/v3",
  "zod/v4",
]);
const missingSdkGlobals = new Map([
  [2304, new Set(["AbortSignal", "AbortController"])],
  [2503, new Set(["NodeJS"])],
]);

function toleratedDiagnostic({ code, file, start, length }) {
  const name = file?.text.slice(start, start + length);
  if (code === 2307)
    return (
      /^(['"]).*\1$/.test(name) && missingSdkModules.has(name.slice(1, -1))
    );
  return missingSdkGlobals.get(code)?.has(name);
}

function compilerOptions(ts) {
  return {
    target: ts.ScriptTarget.ES2022,
    lib: ["lib.esnext.d.ts"],
    module: ts.ModuleKind.ESNext,
    moduleResolution: ts.ModuleResolutionKind.Bundler,
    strict: true,
    noEmit: true,
    types: [],
  };
}

function declarations(ts, fileName, host) {
  const program = ts.createProgram([fileName], compilerOptions(ts), host);
  const file = program.getSourceFile(fileName);
  const diagnostics = ts
    .getPreEmitDiagnostics(program)
    .filter((diagnostic) => !toleratedDiagnostic(diagnostic));
  if (diagnostics.length)
    throw Error(
      ts.formatDiagnostics(diagnostics, {
        getCurrentDirectory: () => program.getCurrentDirectory(),
        getCanonicalFileName: (name) => name,
        getNewLine: () => "\n",
      })
    );

  const checker = program.getTypeChecker();
  const scope = new Map();
  for (const symbol of checker.getSymbolsInScope(file, ts.SymbolFlags.Type)) {
    if (!symbol.declarations?.some((node) => node.getSourceFile() === file))
      continue;
    if (scope.has(symbol.name)) throw Error("Duplicate type " + symbol.name);
    scope.set(symbol.name, checker.getExportSymbolOfSymbol(symbol));
  }

  function named(name) {
    const symbol = scope.get(name);
    if (!symbol) throw Error("Unresolved type " + name);
    if (symbol.declarations.length !== 1)
      throw Error("Merged declaration " + name);
    return symbol;
  }

  function requireResolvedType(type, context) {
    // The checker's error type also carries the Any flag.
    if (type.flags & (ts.TypeFlags.Any | ts.TypeFlags.Unknown))
      throw Error("Unresolved " + context + ": " + checker.typeToString(type));
  }

  const visited = new Set();
  function checkShapeDependencies(node) {
    if (
      visited.has(node) ||
      program.isSourceFileDefaultLibrary(node.getSourceFile())
    )
      return;
    visited.add(node);
    // Property values do not determine their containing shape's keys.
    if (ts.isPropertySignature(node) || ts.isMethodSignature(node)) {
      if (ts.isComputedPropertyName(node.name))
        checkShapeDependencies(node.name);
      return;
    }
    if (ts.isComputedPropertyName(node)) {
      const type = checker.getTypeAtLocation(node.expression);
      if (!type.isStringLiteral() && !type.isNumberLiteral())
        throw Error("Unsupported computed key " + node.getText());
    }
    const reference = ts.isTypeReferenceNode(node)
      ? node.typeName
      : ts.isExpressionWithTypeArguments(node)
      ? node.expression
      : ts.isTypeQueryNode(node)
      ? node.exprName
      : ts.isImportTypeNode(node)
      ? node.qualifier ?? node.argument.literal
      : ts.isComputedPropertyName(node) &&
        checker.getSymbolAtLocation(node.expression)
      ? node.expression
      : undefined;
    if (reference) {
      let symbol = checker.getSymbolAtLocation(reference);
      if (symbol?.flags & ts.SymbolFlags.Alias)
        symbol = checker.getAliasedSymbol(symbol);
      if (!symbol?.declarations?.length)
        throw Error("Unresolved shape dependency " + reference.getText());
      for (const declaration of symbol.declarations)
        checkShapeDependencies(declaration);
    }
    if (ts.isIndexedAccessTypeNode(node)) {
      const object = checker.getTypeFromTypeNode(node.objectType);
      const index = checker.getTypeFromTypeNode(node.indexType);
      const indices = index.isUnion() ? index.types : [index];
      const properties = indices.every(
        (key) => key.isStringLiteral() || key.isNumberLiteral()
      )
        ? indices.map((key) =>
            checker.getPropertyOfType(object, String(key.value))
          )
        : checker.getPropertiesOfType(object);
      // An indexed access uses the selected properties' values as types.
      for (const property of properties)
        for (const declaration of property?.declarations ?? [])
          ts.forEachChild(declaration, checkShapeDependencies);
    }
    if (ts.isTypeNode(node))
      requireResolvedType(
        checker.getTypeFromTypeNode(node),
        "key type " + node.getText()
      );
    ts.forEachChild(node, checkShapeDependencies);
  }

  function shapes(type) {
    if (type.isUnion()) return type.types.flatMap(shapes);
    // Serializing the type forces lazy reduction of contradictory intersections.
    if (
      type.isIntersection() &&
      checker.typeToTypeNode(type, undefined, ts.NodeBuilderFlags.None)
        ?.kind === ts.SyntaxKind.NeverKeyword
    )
      throw Error("Unsupported shape never");
    if (
      type.flags &
        (ts.TypeFlags.Any |
          ts.TypeFlags.Unknown |
          ts.TypeFlags.Never |
          ts.TypeFlags.TypeParameter) ||
      (!(type.flags & ts.TypeFlags.Object) && !type.isIntersection())
    )
      throw Error("Unsupported shape " + checker.typeToString(type));
    if (checker.getIndexInfosOfType(type).length)
      throw Error("Index signature in shape " + checker.typeToString(type));
    return [type];
  }

  function literals(shape, name, required) {
    const property = checker.getPropertyOfType(shape, name);
    if (!property) {
      if (required)
        throw Error("Missing " + name + " in " + checker.typeToString(shape));
      return undefined;
    }
    if (property.flags & ts.SymbolFlags.Optional)
      throw Error("Optional discriminant " + name);
    const type = checker.getTypeOfSymbol(property);
    requireResolvedType(type, "discriminant " + name);
    const members = type.isUnion() ? type.types : [type];
    if (!members.every((member) => member.isStringLiteral()))
      throw Error(
        "Unsupported discriminant " + name + ": " + checker.typeToString(type)
      );
    const values = members.map((member) => member.value);
    if (name === "type" && values.some((value) => value.includes("/")))
      throw Error("Slash in type discriminant");
    return values;
  }

  function declared(name) {
    const symbol = named(name);
    checkShapeDependencies(symbol.declarations[0]);
    return checker.getDeclaredTypeOfSymbol(symbol);
  }
  const keys = (shape) => checker.getPropertiesOfType(shape).map(ts.symbolName);
  const allKeys = (type) => [...new Set(shapes(type).flatMap(keys))].sort();

  function rewindFilesResponse() {
    const [query] = named("Query").declarations;
    if (!ts.isInterfaceDeclaration(query) || query.typeParameters?.length)
      throw Error("Expected a non-generic Query interface");
    const type = declared("Query");
    const method = checker.getPropertyOfType(type, "rewindFiles");
    if (method?.declarations?.length !== 1)
      throw Error("Expected one Query.rewindFiles declaration");
    const signatures = checker.getSignaturesOfType(
      checker.getTypeOfSymbol(method),
      ts.SignatureKind.Call
    );
    if (signatures.length !== 1 || signatures[0].typeParameters?.length)
      throw Error("Expected one non-generic Query.rewindFiles signature");
    const result = checker.getReturnTypeOfSignature(signatures[0]);
    if (
      result.symbol?.name !== "Promise" ||
      !result.symbol.declarations.every((declaration) =>
        program.isSourceFileDefaultLibrary(declaration.getSourceFile())
      )
    )
      throw Error("Expected Query.rewindFiles to return the global Promise");
    checkShapeDependencies(signatures[0].getDeclaration().type);
    const arguments_ = checker.getTypeArguments(result);
    if (arguments_.length !== 1)
      throw Error("Expected one Query.rewindFiles Promise type argument");
    return allKeys(arguments_[0]);
  }

  const stdout = new Map();
  for (const shape of shapes(declared("StdoutMessage"))) {
    const subtypes = literals(shape, "subtype", false);
    const fields = keys(shape);
    for (const type of literals(shape, "type", true)) {
      for (const kind of subtypes
        ? subtypes.map((subtype) => type + "/" + subtype)
        : [type]) {
        const members = stdout.get(kind) ?? new Set();
        for (const field of fields) members.add(field);
        stdout.set(kind, members);
      }
    }
  }

  const controls = new Map();
  const [inner] = named("SDKControlRequestInner").declarations;
  if (!ts.isTypeAliasDeclaration(inner) || !ts.isUnionTypeNode(inner.type))
    throw Error("Expected SDKControlRequestInner to be a union type alias");
  for (const member of inner.type.types) {
    if (
      !ts.isTypeReferenceNode(member) ||
      !ts.isIdentifier(member.typeName) ||
      !member.typeName.text.endsWith("Request") ||
      member.typeArguments
    )
      throw Error("Unsupported control request " + member.getText());
    named(member.typeName.text);
    checkShapeDependencies(member);
    const responseName = member.typeName.text.replace(/Request$/, "Response");
    const response = scope.has(responseName)
      ? allKeys(declared(responseName))
      : undefined;
    for (const shape of shapes(checker.getTypeFromTypeNode(member))) {
      const request = keys(shape).sort();
      for (const subtype of literals(shape, "subtype", true)) {
        if (controls.has(subtype))
          throw Error("Duplicate control subtype " + subtype);
        controls.set(subtype, {
          request,
          response:
            response ??
            (subtype === "rewind_files" ? rewindFilesResponse() : []),
        });
      }
    }
  }

  const ordered = (entries) =>
    Object.fromEntries([...entries].sort(([a], [b]) => a.localeCompare(b)));
  return {
    stdout: ordered(
      [...stdout].map(([kind, fields]) => [kind, [...fields].sort()])
    ),
    controls: ordered(controls),
    controlEnvelope: {
      success: allKeys(declared("ControlResponse")),
      error: allKeys(declared("ControlErrorResponse")),
    },
  };
}

function declarationsFromText(ts, source) {
  const fileName = resolve("sdk-inventory-test.d.ts");
  const host = ts.createCompilerHost(compilerOptions(ts));
  const { getSourceFile, fileExists, readFile } = host;
  host.getSourceFile = (name, languageVersion, ...args) =>
    name === fileName
      ? ts.createSourceFile(name, source, languageVersion, true)
      : getSourceFile(name, languageVersion, ...args);
  host.fileExists = (name) => name === fileName || fileExists(name);
  host.readFile = (name) => (name === fileName ? source : readFile(name));
  return declarations(ts, fileName, host);
}

function main() {
  const { values } = parseArgs({
    options: {
      typescript: { type: "string" },
      sdk: { type: "string" },
      binary: { type: "string" },
      platform: { type: "string" },
      "claude-code-version": { type: "string" },
    },
  });
  const ts = require(resolve(values.typescript));
  const readSdk = (name) => readFileSync(resolve(values.sdk, name), "utf8");
  const { version: agentSdk, claudeCodeVersion: claudeCode } = JSON.parse(
    readSdk("package.json")
  );
  const manifest = JSON.parse(readSdk("manifest.json"));
  if (manifest.version !== claudeCode) {
    throw Error(
      `SDK manifest version ${manifest.version} differs from package claudeCodeVersion ${claudeCode}`
    );
  }
  const binarySha256 = Object.fromEntries(
    Object.entries(manifest.platforms).map(([platform, { checksum }]) => [
      platform,
      checksum,
    ])
  );
  const { binary, platform, "claude-code-version": pinnedVersion } = values;
  if (binary || platform || pinnedVersion) {
    if (!binary || !platform || !pinnedVersion) {
      throw Error(
        "--binary, --platform and --claude-code-version must be supplied together"
      );
    }
    if (claudeCode !== pinnedVersion) {
      throw Error(
        `SDK ${agentSdk} declares Claude Code ${claudeCode}, but the pin is ${pinnedVersion}`
      );
    }
    const actual = createHash("sha256")
      .update(readFileSync(binary))
      .digest("hex");
    if (actual !== binarySha256[platform]) {
      throw Error(
        `Claude Code ${pinnedVersion} ${platform} binary SHA-256 ${actual} differs from SDK ${agentSdk} checksum ${binarySha256[platform]}`
      );
    }
  }
  console.log(
    JSON.stringify(
      {
        claudeCode,
        agentSdk,
        binarySha256,
        ...declarations(ts, resolve(values.sdk, "sdk.d.ts")),
      },
      null,
      2
    )
  );
}

module.exports = { declarationsFromText };
if (require.main === module) main();
