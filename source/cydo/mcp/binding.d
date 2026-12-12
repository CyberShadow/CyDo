/// Compile-time MCP tool binding.
///
/// Generates MCP tool metadata and dispatch logic from D interface
/// definitions with UDAs, analogous to ae.net.jsonrpc.binding.
module cydo.mcp.binding;

import cydo.protocol : Description;

import std.traits : FunctionTypeOf, isCallable, Parameters, ParameterDefaults, ParameterIdentifierTuple, ReturnType;

import cydo.foundation.json : JSONFragment, JSONOptional, jsonParse, toJson;
import ae.utils.meta : hasAttribute, getAttribute;

import cydo.mcp : McpName, McpResult;

// ---- JSON Schema structs ----

/// JSON Schema object, serialized via ae.utils.json.toJson.
/// Optional fields are omitted when at their default (null) value.
struct SchemaObj
{
	string type;
	@JSONOptional string description;
	@JSONOptional JSONFragment items;            /// Element schema for arrays (pre-serialized).
	@JSONOptional SchemaObj[string] properties;  /// Named property schemas for objects.
	@JSONOptional string[] required;             /// Required property names for objects.
}

/// A single MCP tool definition.
struct ToolDef
{
	string name;
	@JSONOptional string description;
	SchemaObj inputSchema;
}

/// Top-level tools/list response body.
struct ToolsList
{
	ToolDef[] tools;
}

// ---- Tool name resolution ----

/// Get the MCP tool name for a method.
/// Uses @McpName if present, otherwise the D method name.
template getMcpToolName(alias method, string defaultName)
{
	static if (hasAttribute!(McpName, method))
		enum getMcpToolName = getAttribute!(McpName, method).name;
	else
		enum getMcpToolName = defaultName;
}

// ---- Schema generation ----

/// Generate a SchemaObj for a D type.
/// Handles primitives, arrays, and structs (with @Description on fields).
SchemaObj jsonSchemaFor(T)()
{
	SchemaObj s;

	static if (is(T == string))
		s.type = "string";
	else static if (is(T == bool))
		s.type = "boolean";
	else static if (is(T == int) || is(T == long) || is(T == uint) || is(T == ulong))
		s.type = "integer";
	else static if (is(T == float) || is(T == double))
		s.type = "number";
	else static if (is(T : E[], E) && !is(T == string))
	{
		s.type = "array";
		s.items = JSONFragment(toJson(jsonSchemaFor!E()));
	}
	else static if (is(T == struct))
		return generateStructSchema!T();
	else
		static assert(false, "Unsupported MCP parameter type: " ~ T.stringof);

	return s;
}

/// Generate a SchemaObj for a struct type, including @Description on fields.
private SchemaObj generateStructSchema(T)()
{
	SchemaObj s;
	s.type = "object";

	static foreach (i, field; T.tupleof)
	{{
		enum fieldName = __traits(identifier, field);
		auto propSchema = jsonSchemaFor!(typeof(field))();

		static foreach (uda; __traits(getAttributes, field))
		{
			static if (is(typeof(uda) == Description))
				propSchema.description = uda.text;
		}

		s.properties[fieldName] = propSchema;
		s.required ~= fieldName;
	}}

	return s;
}

// ---- Tool metadata generation ----

/// Check if a member is a valid tool method (returns McpResult).
template isToolMethod(I, string memberName)
{
	static if (__traits(compiles, __traits(getMember, I, memberName)))
	{
		alias member = __traits(getMember, I, memberName);
		static if (isCallable!member)
			enum isToolMethod = is(ReturnType!member == McpResult);
		else
			enum isToolMethod = false;
	}
	else
		enum isToolMethod = false;
}

/// Generate ToolDef[] from an interface using compile-time introspection.
private ToolDef[] mcpToolDefs(I)()
{
	ToolDef[] tools;

	static foreach (memberName; __traits(allMembers, I))
	{
		static if (isToolMethod!(I, memberName))
		{{
			alias method = __traits(getMember, I, memberName);

			ToolDef tool;
			tool.name = getMcpToolName!(method, memberName);

			static if (hasAttribute!(Description, method))
				tool.description = getAttribute!(Description, method).text;

			tool.inputSchema = generateInputSchema!(I, memberName)();
			tools ~= tool;
		}}
	}

	return tools;
}

/// Generate the inputSchema for a method's parameters.
SchemaObj generateInputSchema(I, string memberName)()
{
	alias method = __traits(getMember, I, memberName);
	alias Params = Parameters!method;
	alias ParamNames = ParameterIdentifierTuple!method;
	alias Defaults = ParameterDefaults!method;

	SchemaObj s;
	s.type = "object";

	static if (Params.length == 0)
		return s;

	// Use __parameters to access parameter UDAs
	static if (is(FunctionTypeOf!method PT == __parameters))
	{
		static foreach (i, P; Params)
		{{
			enum paramName = ParamNames[i];
			auto propSchema = jsonSchemaFor!P();

			// Inject @Description from parameter UDAs
			static foreach (uda; __traits(getAttributes, PT[i .. i + 1]))
			{
				static if (is(typeof(uda) == Description))
					propSchema.description = uda.text;
			}

			s.properties[paramName] = propSchema;
			static if (is(Defaults[i] == void))  // no default → required
				s.required ~= paramName;
		}}
	}

	return s;
}

// ---- Tool dispatch ----

/// MCP tool dispatcher. Dispatches tools/call requests to interface methods.
struct McpToolDispatcher(I) if (is(I == interface))
{
	private I impl;

	this(I implementation)
	{
		this.impl = implementation;
	}

	/// Dispatch a tool call by name with JSON arguments.
	/// Returns the tool result.
	McpResult dispatch(string toolName, JSONFragment args)
	{
		switch (toolName)
		{
			static foreach (memberName; __traits(allMembers, I))
			{
				static if (isToolMethod!(I, memberName))
				{
					case getMcpToolName!(__traits(getMember, I, memberName), memberName):
						return callMethod!memberName(args);
				}
			}

			default:
				return McpResult("Unknown tool: " ~ toolName, true);
		}
	}

	private McpResult callMethod(string memberName)(JSONFragment args)
	{
		alias method = __traits(getMember, I, memberName);
		alias Params = Parameters!method;
		alias ParamNames = ParameterIdentifierTuple!method;
		alias Defaults = ParameterDefaults!method;

		static if (Params.length == 0)
		{
			return __traits(getMember, impl, memberName)();
		}
		else
		{
			// Parse named parameters from JSON object
			JSONFragment[string] argsObj;
			try
				argsObj = args.json.jsonParse!(JSONFragment[string]);
			catch (Exception e)
				return McpResult("Invalid arguments: " ~ e.msg, true);

			Params callArgs;
			static foreach (i, P; Params)
			{{
				enum paramName = ParamNames[i];
				auto val = paramName in argsObj;
				if (val is null)
				{
					static if (!is(Defaults[i] == void))
						callArgs[i] = Defaults[i];  // use default value
					else
						return McpResult("Missing required parameter: " ~ paramName, true);
				}
				else
				{
					try
						callArgs[i] = (*val).json.jsonParse!P;
					catch (Exception e)
						return McpResult("Invalid parameter '" ~ paramName ~ "': " ~ e.msg, true);
				}
			}}

			return __traits(getMember, impl, memberName)(callArgs);
		}
	}
}

/// Create a dispatcher for an interface implementation.
McpToolDispatcher!I mcpToolDispatcher(I)(I impl) if (is(I == interface))
{
	return McpToolDispatcher!I(impl);
}

// ---- Utilities ----

/// Build the final tools/list JSON by substituting {{placeholders}} in tool
/// descriptions. Only tools whose names are in includeTools appear in the result.
/// Shared by the MCP server and --dump-context.
string buildToolsListJson(I)(string[string] vars, string[] includeTools)
{
	import std.algorithm : canFind;
	import cydo.foundation.text.template_functions : createTemplateRenderer, loadTemplate, TemplateHelpers;
	import uninode.serialization : serialize = serializeToUniNode;

	// Cache the template tool definitions (generated from interface on first call)
	static ToolDef[] templateTools;
	if (templateTools is null)
		templateTools = mcpToolDefs!I();

	auto data = serialize(vars);

	ToolDef[] result;
	foreach (ref tool; templateTools)
	{
		if (!includeTools.canFind(tool.name))
			continue;
		// Shallow copy — only description is modified; schema references are safe to share
		ToolDef copy = tool;
		if (copy.description.length > 0)
		{
			auto tmpl = loadTemplate(copy.description);
			copy.description = createTemplateRenderer(tmpl, TemplateHelpers.common).render(data);
		}
		result ~= copy;
	}

	return toJson(ToolsList(result));
}

unittest // MCP tool descriptions expose numeric helpers.
{
	interface TestTools
	{
		@Description("Use at most {{ min(5, 2) }} items.")
		McpResult example();
	}

	auto list = buildToolsListJson!TestTools(null, ["example"]).jsonParse!ToolsList;
	assert(list.tools.length == 1);
	assert(list.tools[0].description == "Use at most 2 items.");
}

unittest
{
	import ae.net.asockets : onNextTick, socketManager;
	import cydo.foundation.testing : drainPromiseNextTicks = drainNextTicks;
	import std.algorithm.searching : startsWith;
	import std.exception : collectException;

	interface TestTools
	{
		McpResult noArgs();
		McpResult withArg(int value);
	}

	final class ThrowingTools : TestTools
	{
		Exception failure;

		this(Exception failure)
		{
			this.failure = failure;
		}

		McpResult noArgs() { throw failure; }
		McpResult withArg(int value) { throw failure; }
	}

	auto failure = new Exception("simulated tool failure");
	auto dispatcher = mcpToolDispatcher!TestTools(new ThrowingTools(failure));

	auto malformed = dispatcher.dispatch("withArg", JSONFragment("{"));
	assert(malformed.isError && malformed.text.startsWith("Invalid arguments: "));
	auto invalid = dispatcher.dispatch("withArg", JSONFragment(`{"value":"invalid"}`));
	assert(invalid.isError && invalid.text.startsWith("Invalid parameter 'value': "));
	auto missing = dispatcher.dispatch("withArg", JSONFragment("{}"));
	assert(missing.isError && missing.text == "Missing required parameter: value");
	onNextTick(socketManager, () { dispatcher.dispatch("noArgs", JSONFragment("{}")); });
	auto noArgsFailure = collectException(drainPromiseNextTicks());
	onNextTick(socketManager, () { dispatcher.dispatch("withArg", JSONFragment(`{"value":1}`)); });
	auto withArgFailure = collectException(drainPromiseNextTicks());
	assert(noArgsFailure is failure);
	assert(withArgFailure is failure);
}

@("JSON ingress 6: MCP dispatch owns the title passed to a tool")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	interface TestTools
	{
		McpResult capture(string title, string payload);
	}

	final class CapturingTools : TestTools
	{
		string retainedTitle;

		McpResult capture(string title, string payload)
		{
			assert(payload.length == 1024 * 1024);
			retainedTitle = title;
			return McpResult("captured");
		}
	}

	auto tools = new CapturingTools;
	auto dispatcher = mcpToolDispatcher!TestTools(tools);
	auto args = `{"title":"short title","payload":"` ~ 'x'.repeat(1024 * 1024).array.idup ~ `"}`;
	auto argsBlock = GC.addrOf(args.ptr);
	assert(argsBlock !is null);
	auto result = dispatcher.dispatch("capture", JSONFragment(args));
	assert(!result.isError && tools.retainedTitle == "short title");
	assert(GC.addrOf(tools.retainedTitle.ptr) !is argsBlock, "MCP title aliases the argument object");
}
