module cydo.foundation.text.template_functions;

import std.algorithm : canFind;
import std.exception : enforce;
import std.file : FileException, readText;
import cydo.foundation.platform.fs : exists = pathExists, isDir = pathIsDirectory;
import std.format : format;
import std.math : isNaN;
import std.meta : AliasSeq;
import std.path : buildPath, isAbsolute;
import cydo.foundation.platform.path : expandTilde;
import std.typecons : Nullable;
import std.utf : UTFException;

import djinja.ast.node : IdentNode, TemplateAstNode = Node, TemplateNode;
import djinja.djinja : loadData;
import djinja.exception : JinjaException;
import djinja.render : Render, registerFunction;
import djinja.uninode : isNumericNode;
import uninode.node : UniNode;

/// A configured template, its inputs, or the configuration it resolves against cannot produce a value.
final class PromptConfigException : Exception
{
	this(string message, string file = __FILE__, size_t line = __LINE__)
	{
		super(message, file, line);
	}

	this(string message, Exception cause, string file = __FILE__, size_t line = __LINE__)
	{
		super(message, file, line, cause);
	}
}

TemplateNode loadTemplate(string text)
{
	import std.conv : ConvException;

	try
		return loadData(text);
	catch (JinjaException e)
		throw new PromptConfigException("Invalid template: " ~ e.msg, e);
	catch (ConvException e)
		throw new PromptConfigException("Invalid numeric literal in prompt template: " ~ e.msg, e);
	catch (UTFException e)
		throw new PromptConfigException("Invalid UTF-8 in prompt template: " ~ e.msg, e);
	catch (FileException e)
		throw new PromptConfigException("Cannot load template input: " ~ e.msg, e);
}

enum TemplateHelpers
{
	common,
	fileReading,
	discovery,
}

private struct TemplateHelper(alias implementation, TemplateHelpers context)
{
	alias function_ = implementation;
	enum name = __traits(identifier, implementation);
	enum helpers = context;

	static bool availableIn(TemplateHelpers selected)
	{
		return helpers == TemplateHelpers.common || helpers == selected;
	}
}

private alias templateHelpers = AliasSeq!(
	TemplateHelper!(min, TemplateHelpers.common),
	TemplateHelper!(max, TemplateHelpers.common),
	TemplateHelper!(read_file, TemplateHelpers.fileReading),
	TemplateHelper!(sections, TemplateHelpers.fileReading),
	TemplateHelper!(has_entry, TemplateHelpers.discovery),
	TemplateHelper!(has_file, TemplateHelpers.discovery),
	TemplateHelper!(has_dir, TemplateHelpers.discovery),
);

Renderer createTemplateRenderer(Renderer = Render, Args...)(TemplateNode ast,
	TemplateHelpers helpers, Args args)
{
	enforce(helpers != TemplateHelpers.discovery, "Use compileDiscoveryExpression for discovery templates");
	return createRenderer!Renderer(ast, helpers, args);
}

private Renderer createRenderer(Renderer = Render, Args...)(TemplateNode ast,
	TemplateHelpers helpers, Args args)
{
	auto renderer = new Renderer(ast, args);
	static foreach (helper; templateHelpers)
		if (helper.availableIn(helpers))
			renderer.registerFunction!(helper.function_)(helper.name);
	return renderer;
}

// The discovery helpers use the directory of the active discovery render.
private string _evalDirPath;

Render compileDiscoveryExpression(TemplateNode ast)
{
	return createRenderer(ast, TemplateHelpers.discovery);
}

string renderDiscoveryExpression(Render renderer, UniNode data, string directory)
{
	auto previousDirectory = _evalDirPath;
	_evalDirPath = directory;
	scope (exit) _evalDirPath = previousDirectory;
	return renderer.render(data);
}

private bool has_entry(string name)
{
	return exists(buildPath(_evalDirPath, name));
}

private bool has_file(string name)
{
	auto p = buildPath(_evalDirPath, name);
	return exists(p) && !isDir(p);
}

private bool has_dir(string name)
{
	auto p = buildPath(_evalDirPath, name);
	return exists(p) && isDir(p);
}

private string read_file(string path)
{
	auto expanded = expandTilde(path);
	enforce!PromptConfigException(expanded.isAbsolute, format(
		"read_file(\"%s\"): the path must be absolute or start with ~", path));
	try
		return readText(expanded);
	catch (FileException e)
		throw new PromptConfigException(format!"Cannot read prompt file '%s': %s"(expanded, e.msg), e);
	catch (UTFException e)
		throw new PromptConfigException(format!"Invalid UTF-8 in prompt file '%s': %s"(expanded, e.msg), e);
}


private string sections(UniNode varargs, UniNode kwargs)
{
	import std.algorithm : filter, map;
	import std.array : join;
	import std.string : strip;

	enforce!PromptConfigException(kwargs.length == 0, "sections takes only positional arguments");
	return varargs.getSequence.map!(value => value.get!string.strip)
		.filter!(value => value.length != 0).join("\n\n");
}

private UniNode min(UniNode varargs, UniNode kwargs)
{
	return numericExtreme!"<"(varargs, kwargs);
}

private UniNode max(UniNode varargs, UniNode kwargs)
{
	return numericExtreme!">"(varargs, kwargs);
}

private UniNode numericExtreme(string comparison)(UniNode values, UniNode kwargs)
{
	enforce!PromptConfigException(values.length > 0 && kwargs.length == 0,
		"min and max require one or more positional numbers");

	UniNode result;
	real extreme;
	foreach (index, value; values.getSequence)
	{
		enforce!PromptConfigException(value.isNumericNode, "min and max require numeric arguments");
		real number;
		switch (value.tag)
		{
			case UniNode.Tag.integer: number = value.get!long; break;
			case UniNode.Tag.uinteger: number = value.get!ulong; break;
			case UniNode.Tag.floating: number = value.get!double; break;
			default: assert(0);
		}
		enforce!PromptConfigException(!number.isNaN, "min and max do not accept NaN");
		if (index == 0 || mixin("number " ~ comparison ~ " extreme"))
		{
			result = value;
			extreme = number;
		}
	}
	return result;
}

private final class StrictTemplateRenderer : Render
{
	private const bool[string] knownNames;
	private bool checkEvaluatedNames;

	this(TemplateNode ast, const bool[string] knownNames, bool checkEvaluatedNames)
	{
		super(ast);
		this.knownNames = knownNames;
		this.checkEvaluatedNames = checkEvaluatedNames;
	}

	override void visit(IdentNode node)
	{
		if (checkEvaluatedNames && node.name.length != 0 && node.name !in knownNames)
			throw new PromptConfigException("Unknown template variable: " ~ node.name);
		super.visit(node);
	}
}

string renderStrictTemplate(TemplateNode ast, UniNode data, const bool[string] knownNames,
	TemplateHelpers helpers, bool checkEvaluatedNames = true,
	string delegate(string) resolveInclude = null, string[] included = null)
{
	auto renderer = createTemplateRenderer!StrictTemplateRenderer(ast, helpers, knownNames, checkEvaluatedNames);
	if (resolveInclude !is null)
	{
		string include(string name)
		{
			enforce!PromptConfigException(!included.canFind(name), "Recursive prompt include: " ~ name);
			return renderStrictTemplate(loadTemplate(resolveInclude(name)), data, knownNames,
				helpers, checkEvaluatedNames, resolveInclude, included ~ name);
		}
		renderer.registerFunction!include("include_prompt");
	}
	return renderer.render(data);
}

struct ParsedTemplateOverride
{
	TemplateNode ast;
	bool[string] locals;
	bool[string] localFunctions;
	bool[string] localMacros;
	string[] references;
	string[] assignmentReferences;

	struct Callable
	{
		string name;
		string kind;
	}
	Callable[] callables;

	bool isAmendment;

	void validateNames(const bool[string] knownNames, TemplateHelpers helpers)
	{
		import djinja.algo.functions : globalFunctions;
		import djinja.algo.filters : globalFilters;
		import djinja.algo.tests : globalTests;

		// Djinja registers functions, filters and tests in the same namespace.
		bool[string] globalCallables;
		static foreach (helper; templateHelpers)
			if (helper.availableIn(helpers))
				globalCallables[helper.name] = true;
		foreach (name; globalFunctions().keys ~ globalFilters().keys ~ globalTests().keys)
			globalCallables[name] = true;
		foreach (name; references)
			if (name !in knownNames && name !in locals)
				throw new PromptConfigException("Unknown template variable: " ~ name);
		foreach (name; assignmentReferences)
			if (name !in knownNames && name !in locals)
				throw new PromptConfigException("Unknown template variable: " ~ name);
		foreach (call; callables)
			if (call.name !in localMacros
				&& (call.kind == "macro" || (call.name !in globalCallables && call.name !in localFunctions)))
				throw new PromptConfigException("Unknown template " ~ call.kind ~ ": " ~ call.name);
	}
}

ParsedTemplateOverride parseTemplateOverride(TemplateNode ast)
{
	import djinja.ast.node;
	import std.traits : isArray, isAssociativeArray;

	ParsedTemplateOverride parsed;
	parsed.ast = ast;

	void visit(TemplateAstNode node)
	{
		if (node is null)
			return;

		void children(T)(T value)
		{
			static if (is(T : TemplateAstNode))
				visit(value);
			else static if (is(T == Nullable!U, U) && is(U : TemplateAstNode))
			{
				if (!value.isNull)
					visit(value.get);
			}
			else static if ((isArray!T || isAssociativeArray!T) && !is(T == string))
				foreach (child; value)
					children(child);
		}

		void collectCall(TemplateAstNode expression, string kind)
		{
			auto args = cast(DictNode) expression;
			auto nameNode = "name" in args.dict;
			auto name = nameNode is null ? null : cast(StringNode) *nameNode;
			enforce(name !is null && "varargs" in args.dict && "kwargs" in args.dict,
				"Template call requires a named callable");
			parsed.callables ~= ParsedTemplateOverride.Callable(name.str, kind);
			children(args.dict["varargs"]);
			children(args.dict["kwargs"]);
		}

		void collectArguments(Arg[] arguments)
		{
			foreach (argument; arguments)
			{
				parsed.locals[argument.name] = true;
				children(argument.defaultExpr);
			}
			parsed.locals["varargs"] = true;
			parsed.locals["kwargs"] = true;
		}

		if (auto templateNode = cast(TemplateNode) node)
			children(templateNode.stmt);
		else if (auto ident = cast(IdentNode) node)
		{
			if (ident.name.length > 0)
				parsed.references ~= ident.name;
			foreach (selector; ident.subIdents)
			{
				if (cast(CallArgsNode) selector)
					collectCall(selector, "callable");
				else
					children(selector);
			}
		}
		else if (auto binary = cast(BinOpNode) node)
		{
			import djinja.lexer : Operator;
			children(binary.lhs);
			if (binary.op == Operator.Filter || binary.op == Operator.Is)
				collectCall(binary.rhs, binary.op == Operator.Filter ? "filter" : "test");
			else
				children(binary.rhs);
		}
		else if (auto block = cast(BlockNode) node)
		{
			// Render.visit(BlockNode) supplies super to an overriding block.
			parsed.localFunctions["super"] = true;
			children(block.stmt);
		}
		else if (auto filterBlock = cast(FilterBlockNode) node)
		{
			collectCall(filterBlock.args.get, "block filter");
			children(filterBlock.block);
		}
		else if (auto target = cast(AssignableNode) node)
		{
			if (target.subIdents.length == 0)
				parsed.locals[target.name] = true;
			else
				parsed.assignmentReferences ~= target.name;
			children(target.subIdents);
		}
		else if (auto loop = cast(ForNode) node)
		{
			foreach (name; loop.keys)
				parsed.locals[name] = true;
			parsed.locals["loop"] = true;
			parsed.localFunctions["cycle"] = true;
			parsed.localFunctions["changed"] = true;
			if (loop.isRecursive)
				parsed.localFunctions["loop"] = true;
			children(loop.iterable);
			children(loop.cond);
			children(loop.block);
			children(loop.other);
		}
		else if (auto imported = cast(ImportNode) node)
		{
			foreach (name; imported.macrosNames)
				parsed.localMacros[name.become] = true;
			children(imported.tmplBlock);
		}
		else if (auto macroNode = cast(MacroNode) node)
		{
			parsed.localMacros[macroNode.name] = true;
			collectArguments(macroNode.args);
			children(macroNode.block);
		}
		else if (auto call = cast(CallNode) node)
		{
			parsed.localMacros["caller"] = true;
			parsed.callables ~= ParsedTemplateOverride.Callable(call.macroName, "macro");
			collectArguments(call.formArgs);
			children(call.factArgs);
			children(call.block);
		}
		else
		{
			static foreach (T; NodeTypes)
				if (auto typed = cast(T) node)
				{
					static foreach (i; 0 .. T.tupleof.length)
						children(typed.tupleof[i]);
					return;
				}
			assert(false, "Unknown template AST node");
		}
	}

	// Macro bodies can see bindings established after their declaration.
	visit(parsed.ast);
	parsed.isAmendment = parsed.references.canFind("default") || parsed.assignmentReferences.canFind("default");
	return parsed;
}

unittest // Numeric extrema accept a variable number of signed, unsigned, and floating-point values.
{
	UniNode data = UniNode(["unsigned_value": UniNode(7UL)]);
	auto ast = loadTemplate("{{ min(3, -2.5, unsigned_value, 1) }} {{ max(3, -2.5, unsigned_value, 1) }}");
	assert(createTemplateRenderer(ast, TemplateHelpers.common).render(data) == "-2.5 7");
}

unittest // Both numeric extrema reject empty calls and invalid arguments.
{
	import std.exception : assertThrown;

	UniNode data = UniNode(["missing_value": UniNode.init]);
	foreach (helper; ["min", "max"])
	{
		foreach (args; ["", "3, missing_value", `3, "4"`])
		{
			auto ast = loadTemplate("{{ " ~ helper ~ "(" ~ args ~ ") }}");
			assertThrown!PromptConfigException(createTemplateRenderer(ast, TemplateHelpers.common).render(data));
		}
	}
}

unittest // Both numeric extrema reject NaN in any position.
{
	import std.exception : assertThrown;

	enum setup = "{% set overflow = 10.0 ** 400 %}{% set nan_value = overflow - overflow %}";
	foreach (helper; ["min", "max"])
		foreach (args; ["nan_value, 3", "3, nan_value"])
		{
			auto ast = loadTemplate(setup ~ "{{ " ~ helper ~ "(" ~ args ~ ") }}");
			assertThrown!PromptConfigException(createTemplateRenderer(ast, TemplateHelpers.common).render(UniNode.emptyMapping));
		}
}

unittest // Strict validation recognizes the helpers registered for its context.
{
	import std.exception : collectException;

	foreach (helpers; [TemplateHelpers.common, TemplateHelpers.fileReading, TemplateHelpers.discovery])
	{
		auto ast = loadTemplate("{{ min(limit, 2) }}");
		auto names = ["limit": true];
		parseTemplateOverride(ast).validateNames(names, helpers);
		auto data = UniNode(["limit": UniNode(1)]);
		auto output = helpers == TemplateHelpers.discovery
			? renderDiscoveryExpression(compileDiscoveryExpression(ast), data, ".")
			: renderStrictTemplate(ast, data, names, helpers);
		assert(output == "1");

		void checkHelper(string call, string name, bool known)
		{
			auto parsed = parseTemplateOverride(loadTemplate("{{ " ~ call ~ " }}"));
			if (known)
				parsed.validateNames(null, helpers);
			else
			{
				auto error = collectException!PromptConfigException(parsed.validateNames(null, helpers));
				assert(error !is null && error.msg == "Unknown template callable: " ~ name);
			}
		}

		checkHelper("unknown_helper()", "unknown_helper", false);
		checkHelper(`read_file("/example")`, "read_file", helpers == TemplateHelpers.fileReading);
		checkHelper(`sections("a", "b")`, "sections", helpers == TemplateHelpers.fileReading);
		foreach (name; ["has_entry", "has_file", "has_dir"])
			checkHelper(name ~ `("example")`, name, helpers == TemplateHelpers.discovery);
	}
}

unittest // sections strips arguments, drops empty or whitespace-only items, and rejects kwargs.
{
	import std.exception : assertThrown;

	auto ast = loadTemplate(`{{ sections("  first \n", "", " \t\n ", "\nsecond  ", "third") }}`);
	assert(createTemplateRenderer(ast, TemplateHelpers.fileReading).render(UniNode.emptyMapping)
		== "first\n\nsecond\n\nthird");

	auto emptyAst = loadTemplate(`{{ sections("", "   \n\t ") }}`);
	assert(createTemplateRenderer(emptyAst, TemplateHelpers.fileReading).render(UniNode.emptyMapping) == "");

	auto kwargsAst = loadTemplate(`{{ sections("a", sep="\n") }}`);
	assertThrown!PromptConfigException(
		createTemplateRenderer(kwargsAst, TemplateHelpers.fileReading).render(UniNode.emptyMapping));
}

unittest // Discovery predicates use the directory of each render.
{
	import cydo.foundation.testing : TestDir;
	import std.file : mkdir, write;

	auto root = TestDir("discovery-predicates");
	auto other = TestDir("discovery-predicates-other");
	write(buildPath(root.path, "file"), "");
	mkdir(buildPath(root.path, "dir"));

	auto ast = loadTemplate(
		`{{ has_entry("file") }} {{ has_file("file") }} {{ has_dir("file") }}
{{ has_entry("dir") }} {{ has_file("dir") }} {{ has_dir("dir") }}
{{ has_entry("absent") }} {{ has_file("absent") }} {{ has_dir("absent") }}`);
	auto renderer = compileDiscoveryExpression(ast);
	enum expected = "true true false\ntrue false true\nfalse false false";
	assert(renderDiscoveryExpression(renderer, UniNode.init, root.path) == expected);
	assert(renderDiscoveryExpression(renderer, UniNode.init, other.path) ==
		"false false false\nfalse false false\nfalse false false");
	assert(renderDiscoveryExpression(renderer, UniNode.init, root.path) == expected);
}
