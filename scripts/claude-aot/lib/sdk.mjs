import { readFileSync, readdirSync } from "node:fs";
import { createRequire } from "node:module";
import { join, relative } from "node:path";

const require = createRequire(
  new URL("../../../web/package.json", import.meta.url),
);
export const identifierLike = /^[A-Za-z_$][\w$.:-]{0,63}$/;

function typescript() {
  let path;
  try {
    path = require.resolve("typescript");
  } catch (error) {
    if (error.code !== "MODULE_NOT_FOUND") throw error;
    throw new Error("TypeScript is required: run `npm ci` in web/");
  }
  return require(path);
}

function fail(file, position, message) {
  const { line } = file.getLineAndCharacterOfPosition(position);
  throw new Error(
    `${file.fileName.replace(/^\//, "")}:${line + 1}: ${message}`,
  );
}

function parse(ts, name, source, kind) {
  const file = ts.createSourceFile(
    name,
    source,
    ts.ScriptTarget.Latest,
    true,
    kind,
  );
  const diagnostic = file.parseDiagnostics[0];
  if (diagnostic)
    fail(
      file,
      diagnostic.start,
      ts.flattenDiagnosticMessageText(diagnostic.messageText, "\n"),
    );
  return file;
}

const SDK = "/sdk.d.ts";
const STUBS = "/externals.d.ts";

function program(ts, files) {
  const options = {
    target: ts.ScriptTarget.ESNext,
    module: ts.ModuleKind.ESNext,
    noResolve: true,
    strict: true,
    types: [],
    lib: ["lib.esnext.full.d.ts"],
  };
  const host = ts.createCompilerHost(options);
  const getSourceFile = host.getSourceFile;
  host.getSourceFile = (name, ...rest) =>
    Object.hasOwn(files, name)
      ? ts.createSourceFile(name, files[name], ts.ScriptTarget.Latest, true)
      : getSourceFile(name, ...rest);
  host.fileExists = (name) =>
    Object.hasOwn(files, name) || ts.sys.fileExists(name);
  return ts.createProgram(Object.keys(files), options, host);
}

// Opaque stubs for every reference the declaration file cannot resolve on its own.
function stubs(ts, first) {
  const checker = first.getTypeChecker();
  const file = first.getSourceFile(SDK);
  const modules = new Map();
  function add(module, path, arity, site) {
    if (!modules.has(module)) modules.set(module, { paths: new Map(), site });
    const { paths } = modules.get(module);
    const name = path.join(".");
    const previous = paths.get(name);
    if (!previous || arity > previous.arity) paths.set(name, { arity, site });
  }
  for (const statement of file.statements) {
    if (!ts.isImportDeclaration(statement)) continue;
    if (statement.importClause?.name)
      fail(file, statement.getStart(), "unsupported default import");
    const module = statement.moduleSpecifier.text;
    if (ts.isExternalModuleNameRelative(module))
      fail(file, statement.getStart(), `unsupported relative import ${module}`);
    if (!modules.has(module))
      modules.set(module, { paths: new Map(), site: statement });
    const bindings = statement.importClause?.namedBindings;
    if (bindings && ts.isNamedImports(bindings))
      for (const element of bindings.elements)
        add(
          module,
          [(element.propertyName ?? element.name).text],
          0,
          statement,
        );
  }
  function rejectOpaqueValue(node) {
    if (ts.isTypeQueryNode(node))
      fail(
        file,
        node.getStart(),
        `unsupported external type query ${node.getText()}`,
      );
    if (
      ts.isExpressionWithTypeArguments(node) &&
      ts.isClassLike(node.parent.parent)
    )
      fail(file, node.getStart(), "unsupported external class heritage");
  }
  function chain(name) {
    if (ts.isIdentifier(name)) return [name];
    if (ts.isQualifiedName(name)) return [...chain(name.left), name.right];
    if (ts.isPropertyAccessExpression(name)) {
      const prefix = chain(name.expression);
      return prefix && [...prefix, name.name];
    }
  }
  (function visit(node) {
    if (
      ts.isImportEqualsDeclaration(node) &&
      ts.isExternalModuleReference(node.moduleReference)
    )
      fail(file, node.getStart(), "unsupported import require");
    if (
      (ts.isExportAssignment(node) && node.isExportEquals) ||
      ts.isNamespaceExportDeclaration(node)
    )
      fail(file, node.getStart(), "unsupported export");
    if (
      ts.isExportDeclaration(node) &&
      (node.moduleSpecifier ||
        !node.exportClause ||
        !ts.isNamedExports(node.exportClause))
    )
      fail(file, node.getStart(), "unresolved re-export");
    let name;
    if (ts.isTypeReferenceNode(node)) name = node.typeName;
    else if (ts.isExpressionWithTypeArguments(node)) name = node.expression;
    else if (ts.isTypeQueryNode(node)) name = node.exprName;
    else if (ts.isImportTypeNode(node))
      fail(file, node.getStart(), "unsupported import type");
    const parts = name && chain(name);
    if (parts) {
      const arity = node.typeArguments?.length ?? 0;
      if (ts.isTypeQueryNode(node) && arity)
        fail(file, node.getStart(), "unsupported typeof");
      const symbol = checker.getSymbolAtLocation(parts[0]);
      const texts = parts.map((part) => part.text);
      if (!symbol?.declarations?.length) {
        rejectOpaqueValue(node);
        add("", texts, arity, node);
      } else if (symbol.flags & ts.SymbolFlags.Alias) {
        const target = checker.getAliasedSymbol(symbol);
        if (!target.declarations?.length) {
          rejectOpaqueValue(node);
          const declaration = symbol.declarations[0];
          const importStatement = ts.isNamespaceImport(declaration)
            ? declaration.parent.parent
            : ts.isImportSpecifier(declaration)
              ? declaration.parent.parent.parent
              : undefined;
          if (ts.isNamespaceImport(declaration)) {
            if (texts.length === 1)
              fail(
                file,
                node.getStart(),
                "unsupported unqualified namespace import",
              );
            add(
              importStatement.moduleSpecifier.text,
              texts.slice(1),
              arity,
              node,
            );
          } else if (ts.isImportSpecifier(declaration))
            add(
              importStatement.moduleSpecifier.text,
              [
                (declaration.propertyName ?? declaration.name).text,
                ...texts.slice(1),
              ],
              arity,
              node,
            );
          else fail(file, declaration.getStart(), "unsupported import");
        }
      }
    }
    ts.forEachChild(node, visit);
  })(file);
  let brandPrefix = "__sdkOpaque";
  while (file.text.includes(brandPrefix)) brandPrefix += "_";
  const brands = new Map();
  const declarations = [];
  const blocks = [];
  for (const [module, { paths, site }] of modules) {
    if (module)
      blocks.push({ text: `declare module ${JSON.stringify(module)} {`, site });
    for (const [path, { arity, site: origin }] of paths) {
      const parts = path.split(".");
      const leaf = parts.pop();
      const params = Array.from({ length: arity }, (_, i) => `A${i} = unknown`);
      const generic = params.length ? `<${params.join(", ")}>` : "";
      const identity = module
        ? `import(${JSON.stringify(module)}).${path}`
        : path;
      const brand = brandPrefix + brands.size;
      brands.set(brand, identity);
      declarations.push({
        text: `declare const ${brand}: unique symbol;`,
        site: origin,
      });
      const declaration = `export interface ${leaf}${generic} { readonly [${brand}]: ${JSON.stringify(identity)} }`;
      const body = parts.reduceRight(
        (inner, part) => `export namespace ${part} { ${inner} }`,
        declaration,
      );
      blocks.push({
        text: module ? body : "declare " + body.replace(/^export /, ""),
        site: origin,
      });
    }
    if (module) blocks.push({ text: "}", site });
  }
  const lines = [...declarations, ...blocks];
  return {
    source: lines.map((line) => line.text).join("\n"),
    lines,
    brands,
    brandPrefix,
  };
}

export function declarationInventory(source) {
  const ts = typescript();
  parse(ts, "sdk.d.ts", source);
  const stub = stubs(ts, program(ts, { [SDK]: source }));
  const final = program(ts, { [SDK]: source, [STUBS]: stub.source });
  const file = final.getSourceFile(SDK);
  const stubFile = final.getSourceFile(STUBS);
  const checker = final.getTypeChecker();
  const [stubError] = [
    ...final.getSyntacticDiagnostics(stubFile),
    ...final.getSemanticDiagnostics(stubFile),
  ];
  if (stubError) {
    const { line } = stubFile.getLineAndCharacterOfPosition(stubError.start);
    fail(
      file,
      stub.lines[line].site.getStart(),
      `unsupported external declaration: ${ts.flattenDiagnosticMessageText(stubError.messageText, " ")}`,
    );
  }
  const isExternal = (declaration) => declaration?.getSourceFile() === stubFile;
  const resolveAlias = (symbol) =>
    symbol?.flags & ts.SymbolFlags.Alias
      ? checker.getAliasedSymbol(symbol)
      : symbol;
  const diagnostics = final.getSemanticDiagnostics(file);
  const indexedAccess = new Map();
  const untypedMembers = new Set();
  const symbolKeys = new Map();
  const symbolNames = new Set();

  function registerSymbol(type, site) {
    if (!(type.flags & ts.TypeFlags.UniqueESSymbol)) return;
    if (symbolKeys.has(type.escapedName)) return;
    const symbol = type.symbol;
    let qualified = checker
      .getFullyQualifiedName(symbol)
      .replace(/^"\/sdk"\./, "");
    if (
      symbol.declarations?.some((node) =>
        final.isSourceFileDefaultLibrary(node.getSourceFile()),
      )
    ) {
      qualified = qualified.replace(/^SymbolConstructor\./, "Symbol.");
    }
    if (symbolNames.has(qualified) || !qualified) {
      fail(
        file,
        site.getStart(),
        "cannot distinguish unique symbol declaration",
      );
    }
    symbolNames.add(qualified);
    symbolKeys.set(type.escapedName, `source: [${qualified}]`);
  }

  (function visit(node) {
    if (ts.isIndexedAccessTypeNode(node))
      indexedAccess.set(node.indexType.getStart(), node.objectType);
    if (ts.isPropertySignature(node) && !node.type)
      untypedMembers.add(node.name.getStart());
    if (ts.isTypeQueryNode(node) || ts.isComputedPropertyName(node)) {
      const expression = ts.isTypeQueryNode(node)
        ? node.exprName
        : node.expression;
      registerSymbol(checker.getTypeAtLocation(expression), node);
    }
    ts.forEachChild(node, visit);
  })(file);
  for (const [brand, identity] of stub.brands) {
    const symbol = checker.resolveName(
      brand,
      stubFile,
      ts.SymbolFlags.Value,
      false,
    );
    const type = checker.getTypeOfSymbol(symbol);
    symbolKeys.set(type.escapedName, `type: keyof ${identity}`);
  }
  const reject = (node, message) => fail(file, node.getStart(), message);
  const textFlags =
    ts.TypeFormatFlags.NoTruncation | ts.TypeFormatFlags.UseFullyQualifiedType;
  const renderType = (value) =>
    value.replace(
      new RegExp(`(?:typeof )?(\\b${stub.brandPrefix}\\d+\\b)`, "g"),
      (match, brand) =>
        stub.brands.has(brand) ? `keyof ${stub.brands.get(brand)}` : match,
    );
  const text = (type) =>
    renderType(
      checker.typeToString(
        type,
        undefined,
        textFlags | ts.TypeFormatFlags.InTypeAlias,
      ),
    );
  const signature = (value) =>
    renderType(
      checker.signatureToString(value, undefined, textFlags),
    ).replaceAll('import("/sdk").', "");
  const ordinary = (name) =>
    /^(?:source|property|type|index|call|new): /.test(name)
      ? `property: ${name}`
      : name;

  function propertyKey(property, site) {
    const key = property.getEscapedName();
    const declaration = property.valueDeclaration ?? property.declarations?.[0];
    const name = declaration && ts.getNameOfDeclaration(declaration);
    if (!symbolKeys.has(key) && name && ts.isComputedPropertyName(name)) {
      registerSymbol(checker.getTypeAtLocation(name.expression), site);
    }
    if (symbolKeys.has(key)) return symbolKeys.get(key);
    if (/^__@/.test(key)) reject(site, "unresolved symbol-keyed property");
    if (name && ts.isPrivateIdentifier(name))
      return `source: ${checker.getFullyQualifiedName(checker.getTypeAtLocation(name.parent.parent).symbol).replace(/^"\/sdk"\./, "")}.${name.getText()}`;
    return ordinary(property.getName());
  }

  // Keys of a resolved type, as the checker sees them.
  function typeKeys(type, site, includeProperty = () => true) {
    if (type.flags & ts.TypeFlags.Any && type !== checker.getAnyType())
      reject(site, `unresolved type ${text(type)}`);
    if (
      type.flags & ts.TypeFlags.Intersection &&
      checker.isTypeAssignableTo(type, checker.getNeverType())
    )
      return [];
    if (type.flags & ts.TypeFlags.UnionOrIntersection)
      return type.types.flatMap((member) => typeKeys(member, site));
    if (
      type.flags &
      (ts.TypeFlags.TypeParameter |
        ts.TypeFlags.IndexedAccess |
        ts.TypeFlags.Conditional |
        ts.TypeFlags.Substitution |
        ts.TypeFlags.Index |
        ts.TypeFlags.TemplateLiteral |
        ts.TypeFlags.StringMapping)
    )
      return [`type: ${text(type)}`];
    if (type.flags & ts.TypeFlags.UniqueESSymbol) {
      const key = symbolKeys.get(type.escapedName);
      return key?.startsWith("type: ") ? [key] : [];
    }
    if (!(type.flags & ts.TypeFlags.Object)) return [];
    if (
      isExternal(type.symbol?.declarations?.[0]) ||
      checker.isArrayType(type) ||
      checker.isTupleType(type)
    )
      return [`type: ${text(type)}`];
    if (
      type.objectFlags & ts.ObjectFlags.Mapped &&
      !checker.getPropertiesOfType(type).length &&
      !checker.getIndexInfosOfType(type).length
    )
      return [`type: ${text(type)}`];
    return [
      ...checker
        .getPropertiesOfType(type)
        .filter(includeProperty)
        .map((property) => propertyKey(property, site)),
      ...checker
        .getIndexInfosOfType(type)
        .map((info) => `index: ${text(info.keyType)}`),
      ...checker
        .getSignaturesOfType(type, ts.SignatureKind.Call)
        .map((s) => `call: ${signature(s)}`),
      ...checker
        .getSignaturesOfType(type, ts.SignatureKind.Construct)
        .map((s) => `new: ${signature(s)}`),
    ];
  }
  function opaque(type) {
    return (
      type.symbol?.declarations?.some(isExternal) ||
      (type.isUnionOrIntersection() && type.types.some(opaque))
    );
  }

  function checkKeyOperations(node, root = node) {
    if (ts.isTypeLiteralNode(node) || ts.isFunctionTypeNode(node)) return;
    if (ts.isMappedTypeNode(node)) {
      checkKeyOperations(node.typeParameter.constraint, root);
      if (node.nameType) checkKeyOperations(node.nameType, root);
      return;
    }
    if (ts.isTypeReferenceNode(node)) {
      const symbol = resolveAlias(checker.getSymbolAtLocation(node.typeName));
      if (
        (symbol?.getName() === "Pick" || symbol?.getName() === "Extract") &&
        symbol.declarations?.some((declaration) =>
          final.isSourceFileDefaultLibrary(declaration.getSourceFile()),
        ) &&
        node.typeArguments?.some((argument) =>
          opaque(checker.getTypeAtLocation(argument)),
        )
      ) {
        reject(node, "unsupported computed keys on an opaque external type");
      }
    }
    if (
      ts.isConditionalTypeNode(node) &&
      [node.checkType, node.extendsType].some((part) =>
        opaque(checker.getTypeAtLocation(part)),
      )
    ) {
      reject(node, "unsupported conditional keys on an opaque external type");
    }
    if (
      ts.isTypeOperatorNode(node) &&
      node.operator === ts.SyntaxKind.KeyOfKeyword &&
      opaque(checker.getTypeAtLocation(node.type))
    ) {
      // A bare keyof and an unfiltered homomorphic map retain the symbol brand.
      const parent = node.parent;
      if (
        node !== root &&
        !(
          ts.isTypeParameterDeclaration(parent) &&
          ts.isMappedTypeNode(parent.parent) &&
          !parent.parent.nameType
        )
      ) {
        reject(node, "unsupported computed keys on an opaque external type");
      }
    }
    ts.forEachChild(node, (child) => {
      checkKeyOperations(child, root);
    });
  }

  const printer = ts.createPrinter({
    removeComments: true,
    newLine: ts.NewLineKind.LineFeed,
  });
  const exported = new Map();
  const segment = (name) =>
    /^[A-Za-z_$][\w$]*$/.test(name) ? name : JSON.stringify(name);
  const active = new Set();
  function collect(moduleSymbol, prefix) {
    if (active.has(moduleSymbol))
      reject(
        moduleSymbol.declarations[0],
        `cyclic namespace export ${prefix.slice(0, -1)}`,
      );
    active.add(moduleSymbol);
    for (const entry of checker.getExportsOfModule(moduleSymbol)) {
      if (
        prefix &&
        (entry.flags & (ts.SymbolFlags.Prototype | ts.SymbolFlags.EnumMember) ||
          entry.declarations?.some((node) => ts.isClassLike(node.parent)))
      )
        continue;
      const path = prefix + segment(entry.getName());
      const symbol = resolveAlias(entry);
      const site = entry.declarations?.[0] ?? file;
      if (!symbol.declarations?.length)
        reject(site, `unresolved export ${path}`);
      exportedSymbols.add(symbol);
      const keys = new Set();
      if (
        symbol.flags &
        (ts.SymbolFlags.TypeAlias |
          ts.SymbolFlags.Interface |
          ts.SymbolFlags.Class)
      ) {
        const type = checker.getDeclaredTypeOfSymbol(symbol);
        const alias = symbol.declarations.find(ts.isTypeAliasDeclaration);
        if (alias) checkKeyOperations(alias.type);
        for (const declaration of symbol.declarations) {
          if (
            ts.isInterfaceDeclaration(declaration) ||
            ts.isClassDeclaration(declaration)
          ) {
            for (const clause of declaration.heritageClauses ?? [])
              checkKeyOperations(clause);
          }
        }
        if (
          type.flags & ts.TypeFlags.Any &&
          type !== checker.getAnyType() &&
          alias
        ) {
          unresolved.push(alias);
          keys.add(
            `type: ${printer.printNode(ts.EmitHint.Unspecified, alias.type, file)}`,
          );
        } else for (const key of typeKeys(type, site)) keys.add(key);
      }
      if (symbol.flags & ts.SymbolFlags.Enum)
        for (const member of checker.getExportsOfModule(symbol))
          if (member.flags & ts.SymbolFlags.EnumMember)
            keys.add(ordinary(member.getName()));
      exported.set(path, [...keys].sort());
      if (symbol.flags & ts.SymbolFlags.Class) {
        const namespaces = new Set(
          symbol.declarations.filter(ts.isModuleDeclaration),
        );
        const statics = typeKeys(
          checker.getTypeOfSymbol(symbol),
          site,
          (property) =>
            !(property.flags & ts.SymbolFlags.Prototype) &&
            !property.declarations?.every((node) => {
              const scope = ts.isVariableDeclaration(node)
                ? node.parent.parent.parent
                : node.parent;
              return ts.isModuleBlock(scope) && namespaces.has(scope.parent);
            }),
        );
        exported.set(`typeof ${path}`, [...new Set(statics)].sort());
      }
      if (
        symbol.flags &
        (ts.SymbolFlags.ValueModule | ts.SymbolFlags.NamespaceModule)
      )
        collect(symbol, `${path}.`);
    }
    active.delete(moduleSymbol);
  }
  const moduleSymbol = checker.getSymbolAtLocation(file);
  if (!moduleSymbol) fail(file, 0, "sdk.d.ts is not a module");
  const unresolved = [];
  const exportedSymbols = new Set();
  collect(moduleSymbol, "");
  // Text stands in for an unresolvable alias only when every local declaration it names is inventoried itself.
  for (const alias of unresolved)
    (function visit(node) {
      const name = ts.isTypeReferenceNode(node)
        ? node.typeName
        : ts.isTypeQueryNode(node)
          ? node.exprName
          : undefined;
      if (name) {
        const symbol = resolveAlias(checker.getSymbolAtLocation(name));
        const local = symbol?.declarations?.some(
          (d) => d.getSourceFile() === file,
        );
        if (
          local &&
          !exportedSymbols.has(symbol) &&
          !(alias.typeParameters ?? []).some(
            (p) => checker.getSymbolAtLocation(p.name) === symbol,
          )
        )
          reject(
            node,
            `unresolvable ${alias.name.text} names unexported ${name.getText()}`,
          );
      }
      ts.forEachChild(node, visit);
    })(alias.type);

  // Wire inventories: union constituents of a root alias, resolved by the checker.
  function shapes(rootName) {
    const symbol = checker.resolveName(
      rootName,
      file,
      ts.SymbolFlags.Type,
      false,
    );
    if (!symbol || !(symbol.flags & ts.SymbolFlags.TypeAlias))
      fail(file, 0, `expected wire alias ${rootName}`);
    const site = symbol.declarations[0];
    checkKeyOperations(site.type);
    const type = checker.getDeclaredTypeOfSymbol(symbol);
    return (type.flags & ts.TypeFlags.Union ? type.types : [type]).map(
      (shape) => {
        if (shape.flags & ts.TypeFlags.Never)
          reject(site, "impossible wire shape");
        if (!(shape.flags & (ts.TypeFlags.Object | ts.TypeFlags.Intersection)))
          reject(site, `unsupported wire shape ${text(shape)}`);
        const [index] = checker.getIndexInfosOfType(shape);
        if (index) {
          const declaration =
            index.declaration?.getSourceFile() === file
              ? index.declaration
              : undefined;
          reject(
            declaration ?? site,
            `unsupported wire index signature${declaration ? `: ${declaration.getText()}` : ""}`,
          );
        }
        if (checker.getSignaturesOfType(shape, ts.SignatureKind.Call).length)
          reject(site, `unsupported wire shape ${text(shape)}`);
        const properties = checker.getPropertiesOfType(shape);
        if (shape.flags & ts.TypeFlags.Intersection && !properties.length)
          reject(site, "impossible wire shape");
        const fields = new Map();
        for (const property of properties) {
          const declaration =
            property.declarations?.findLast(
              (node) => node.getSourceFile() === file,
            ) ?? site;
          const key = propertyKey(property, declaration);
          if (key.startsWith("source: ") || key.startsWith("type: "))
            reject(declaration, `unsupported wire member ${key}`);
          const fieldType = checker.getTypeOfSymbol(property);
          if (fieldType.flags & ts.TypeFlags.Never)
            reject(
              declaration,
              `conflicting wire member ${property.getName()}`,
            );
          fields.set(property.getName(), { type: fieldType, declaration });
        }
        return { fields, site };
      },
    );
  }
  function alternatives({ fields, site }, name) {
    const field = fields.get(name);
    if (!field) reject(site, `missing discriminant ${name}`);
    const type = field.type;
    return (type.flags & ts.TypeFlags.Union ? type.types : [type]).map(
      (value) => {
        if (
          !(value.flags & ts.TypeFlags.StringLiteral) ||
          !/^[a-z0-9_]+$/.test(value.value)
        )
          reject(field.declaration, `unsupported discriminant ${text(value)}`);
        return value.value;
      },
    );
  }
  function inventory(rootName, names) {
    const result = new Map();
    for (const shape of shapes(rootName))
      for (const name of names(shape)) {
        const keys = result.get(name) ?? new Set();
        for (const key of shape.fields.keys()) keys.add(key);
        result.set(name, keys);
      }
    return Object.fromEntries(
      [...result].map(([name, keys]) => [name, [...keys].sort()]),
    );
  }
  const initialize = shapes("SDKControlInitializeResponse");
  if (initialize.length !== 1)
    reject(initialize[1].site, "expected one initialize response shape");
  const wire = {
    stdout: inventory("StdoutMessage", (shape) =>
      alternatives(shape, "type").flatMap((type) =>
        shape.fields.has("subtype")
          ? alternatives(shape, "subtype").map((sub) => `${type}/${sub}`)
          : [type],
      ),
    ),
    controls: inventory("SDKControlRequestInner", (shape) =>
      alternatives(shape, "subtype"),
    ),
    initializeResponse: [...initialize[0].fields.keys()].sort(),
  };
  for (const diagnostic of diagnostics) {
    const position = diagnostic.start;
    const receiver = indexedAccess.get(position);
    // Opaque externals have no knowable indexed members. Untyped properties
    // retain their keys, and wire discriminants are validated separately.
    if (
      diagnostic.code === 2339 &&
      receiver &&
      checker.getTypeAtLocation(receiver).symbol?.declarations?.some(isExternal)
    )
      continue;
    if (diagnostic.code === 7008 && untypedMembers.has(position)) continue;
    fail(
      file,
      position,
      renderType(ts.flattenDiagnosticMessageText(diagnostic.messageText, " ")),
    );
  }
  return { ...wire, exported: Object.fromEntries(exported) };
}

export function wrapperLiterals(path) {
  const ts = typescript();
  const literals = new Set();
  for (const entry of readdirSync(path, {
    withFileTypes: true,
    recursive: true,
  })) {
    if (!entry.isFile() || !/\.(?:mjs|cjs|js)$/.test(entry.name)) continue;
    const filename = join(entry.parentPath, entry.name);
    const file = parse(
      ts,
      relative(path, filename),
      readFileSync(filename, "utf8"),
      ts.ScriptKind.JS,
    );
    const pending = [file];
    while (pending.length) {
      const node = pending.pop();
      if (
        (ts.isStringLiteral(node) ||
          ts.isNoSubstitutionTemplateLiteral(node)) &&
        identifierLike.test(node.text)
      ) {
        literals.add(node.text);
      }
      ts.forEachChild(node, (child) => {
        pending.push(child);
      });
    }
  }
  return literals;
}
