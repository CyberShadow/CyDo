/// MCP (Model Context Protocol) tool definitions.
///
/// Tools are defined as D interface methods with UDAs.
/// Compile-time introspection generates MCP metadata and dispatch logic.
module cydo.mcp;

/// Override the MCP tool name (default is the D method name).
struct McpName
{
	string name;
}

/// Result of an MCP tool call.
///
/// When returning structured content, use `McpResult.structured(json, isError)`
/// which sets `text` to the same JSON string — per the MCP spec, `content[0].text`
/// must equal `structuredContent` when both are present.
struct McpResult
{
	string text;
	bool isError;
	OwnedJSONFragment structuredContent; /// Optional structured JSON; must equal text when present.

	package(cydo) void delegate(bool delivered) settleDelivery;

	/// Construct a result with structured content. Sets text = json string
	/// so that content[0].text and structuredContent are identical per MCP spec.
	static McpResult structured(string json, bool isError = false)
	{
		return McpResult(json, isError, OwnedJSONFragment(json));
	}
}

import cydo.foundation.json : OwnedJSONFragment, isOwnedJson;

private import std.traits : FieldNameTuple;
static foreach (field; FieldNameTuple!McpResult)
	static if (field != "settleDelivery")
		static assert(isOwnedJson!(typeof(__traits(getMember, McpResult, field))));

/// Cancellation signal for a single dispatched tool call.
/// A disconnect can cancel the token after the handler has produced its result.
/// Handlers that opt in must treat cancellation after completion as a no-op.
final class ToolCallCancellation
{
	private bool cancelled_;
	private bool cancelledByDriver_;
	private void delegate() handler;

	@property bool cancelled() const { return cancelled_; }
	@property bool cancelledByDriver() const { return cancelledByDriver_; }

	void cancel(bool byDriver = false)
	{
		if (cancelled_)
			return;
		cancelled_ = true;
		cancelledByDriver_ = byDriver;
		auto callback = handler;
		handler = null;
		if (callback)
			callback();
	}

	void onCancel(void delegate() dg)
	{
		assert(!cancelled_ && handler is null && dg !is null);
		handler = dg;
	}
}
