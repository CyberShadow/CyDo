module cydo.domain.policy.permissions;

import core.time : Duration;
import std.logger : warningf;

import cydo.foundation.json : JSONFragment, OwnedJSONFragment, isOwnedJson, toJson;

import cydo.protocol : PermissionAllow, PermissionDeny;
import cydo.runtime.config : CodexApprovalPolicy;

import uninode.node : UniNode;

string makePermissionAllowJson(const(char)[] inputJson, bool forSession = false)
{
	return toJson(PermissionAllow("allow", JSONFragment(inputJson), forSession));
}

string makePermissionDenyJson(string message)
{
	return toJson(PermissionDeny("deny", message));
}

/// Convert a JSON string to a UniNode for use as a Djinja template context variable.
UniNode jsonToUniNode(const(char)[] json)
{
	import std.json : parseJSON, JSONValue, JSONType;

	UniNode convert(JSONValue v)
	{
		final switch (v.type)
		{
		case JSONType.null_:   return UniNode(null);
		case JSONType.string:  return UniNode(v.str);
		case JSONType.integer: return UniNode(v.integer);
		case JSONType.uinteger: return UniNode(v.uinteger);
		case JSONType.float_:  return UniNode(v.floating);
		case JSONType.true_:   return UniNode(true);
		case JSONType.false_:  return UniNode(false);
		case JSONType.array:
			UniNode[] seq;
			foreach (ref el; v.array)
				seq ~= convert(el);
			return UniNode(seq);
		case JSONType.object:
			UniNode[string] map;
			foreach (key, ref val; v.objectNoRef)
				map[key] = convert(val);
			return UniNode(map);
		}
	}

	try
		return convert(parseJSON(json));
	catch (Exception)
		return UniNode(null);
}

/// How a workspace decides on tool calls, from its configuration.
struct PermissionSettings
{
	/// "allow", "deny", "ask", "auto", or a Djinja expression rendering
	/// one of them; empty = defaultPermissionPolicy.
	string policy;
	/// Whether Claude Code's auto mode classifier judges the calls the
	/// policy leaves to it ("auto").
	bool autoMode;
	/// How long a permission prompt waits for a person before it denies;
	/// zero = indefinitely.
	Duration promptTimeout;
	CodexApprovalPolicy codexApprovalPolicy;
}

/// Why an agent asks the host about a tool call the policy has already
/// ruled on before it ran (see `ToolCallDecision`).
enum PermissionEscalation
{
	policyAsk,   /// the policy said "ask"
	classifier,  /// the auto mode classifier leaves the call to a person
	safetyCheck, /// the agent's own safety checks flag the call
}

/// A tool call put to a person.
struct PermissionPrompt
{
	string toolUseId;
	string toolName;
	OwnedJSONFragment input;
	/// Why the agent's safety checks or the tool put the call to a person.
	/// Empty when the policy asks.
	string reason;
	string toolServer;
	string toolSource;
	bool allowForSession;
	bool denyReason;
}

static assert(isOwnedJson!PermissionPrompt);

struct PermissionDecision
{
	bool allow;
	string message;
	bool forSession;
}

/// What a permission policy rules for one tool call.
enum ToolCallDecision
{
	allow,
	deny,
	ask,        /// prompt a person
	classifier, /// leave it to the auto mode classifier ("auto")
}

struct ToolCallRuling
{
	ToolCallDecision decision;
	string denyReason; /// for `deny`: shown to the agent
}

/// The policy of a workspace that configures none. A call the agent's
/// safety checks flag goes to a person, unless the task is not interactive:
/// nobody is expected to watch it, so the call is denied rather than left
/// waiting out the prompt timeout.
enum defaultPermissionPolicy =
	`{{ ("ask" if interactive else "deny") if dangerous else ("auto" if auto_mode else "allow") }}`;

/// Evaluate a permission policy for one tool call. Returns "allow", "deny",
/// "ask", or "auto" (leave it to the auto mode classifier). `dangerous`:
/// the agent's own safety checks flag the call (e.g. a recursive delete of
/// a system directory) and want it confirmed. `interactive`: the task is of
/// an interactive type, one a person works in.
string evaluatePermissionPolicy(string policy, bool autoMode, string toolName,
	const(char)[] inputJson, bool dangerous, bool interactive)
{
	if (policy.length == 0)
		policy = defaultPermissionPolicy;
	if (isPermissionDecision(policy))
		return policy;

	// Evaluate as Djinja template expression
	try
	{
		import cydo.foundation.text.template_functions : createTemplateRenderer, loadTemplate, TemplateHelpers;
		import std.string : strip;

		auto renderer = createTemplateRenderer(loadTemplate(policy), TemplateHelpers.common);

		UniNode[string] ctx;
		ctx["tool_name"] = UniNode(toolName);
		ctx["input"] = jsonToUniNode(inputJson);
		ctx["auto_mode"] = UniNode(autoMode);
		ctx["dangerous"] = UniNode(dangerous);
		ctx["interactive"] = UniNode(interactive);

		string result = renderer.render(UniNode(ctx)).strip();

		if (isPermissionDecision(result))
			return result;

		warningf("Permission policy expression returned invalid value %(%s%), defaulting to deny", [result]);
		return "deny";
	}
	catch (Exception e)
	{
		warningf("Permission policy expression evaluation failed: %s", e.msg);
		return "deny";
	}
}

private bool isPermissionDecision(string value)
{
	return value == "allow" || value == "deny" || value == "ask" || value == "auto";
}

unittest // Permission policy expressions expose numeric helpers.
{
	assert(evaluatePermissionPolicy(
		`{{ "allow" if min(input.limit, 3) == 2 else "deny" }}`,
		false, "Bash", `{"limit":2}`, false, true) == "allow");
}

unittest
{
	// Arguments: policy, auto_mode, tool_name, input, dangerous, interactive.
	assert(evaluatePermissionPolicy("", false, "Bash", `{}`, false, true) == "allow");
	assert(evaluatePermissionPolicy("", true, "Bash", `{}`, false, true) == "auto");
	assert(evaluatePermissionPolicy("", false, "Bash", `{}`, true, true) == "ask");
	assert(evaluatePermissionPolicy("", false, "Bash", `{}`, false, false) == "allow");
	assert(evaluatePermissionPolicy("", false, "Bash", `{}`, true, false) == "deny");
	assert(evaluatePermissionPolicy("auto", false, "Bash", `{}`, false, true) == "auto");
	// A plain decision covers dangerous calls too.
	assert(evaluatePermissionPolicy("allow", false, "Bash", `{}`, true, false) == "allow");
	enum policy = `{{ "ask" if tool_name == "Bash" else ("auto" if auto_mode else "allow") }}`;
	assert(evaluatePermissionPolicy(policy, true, "Bash", `{}`, false, true) == "ask");
	assert(evaluatePermissionPolicy(policy, true, "Read", `{}`, false, true) == "auto");
	assert(evaluatePermissionPolicy(policy, false, "Read", `{}`, false, true) == "allow");
	enum rejectDangerous = `{{ "deny" if dangerous else "allow" }}`;
	assert(evaluatePermissionPolicy(rejectDangerous, false, "Bash", `{}`, true, true) == "deny");
	assert(evaluatePermissionPolicy(rejectDangerous, false, "Bash", `{}`, false, true) == "allow");
	enum askUnattended = `{{ "ask" if dangerous else "allow" }}`;
	assert(evaluatePermissionPolicy(askUnattended, false, "Bash", `{}`, true, false) == "ask");
}

unittest // Line prefixes are literal in permission templates.
{
	// The filter compares the literal text before returning a policy decision.
	enum policy = "{% macro literal_decision(text) %}"
		~ `{% endmacro return "allow" if text == "\n# text #\n## text ##\n$$ text $$\n$$$ text $$$" else "deny" %}`
		~ "{% filter literal_decision %}\n"
		~ "# text #\n## text ##\n$$ text $$\n$$$ text $$$"
		~ "{% endfilter %}";
	assert(evaluatePermissionPolicy(policy, false, "Bash", `{}`, false, true) == "allow");
}
