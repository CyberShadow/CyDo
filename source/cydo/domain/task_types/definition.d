/// Task type definitions — schema, YAML loader, validation, and prompt rendering.

///
/// Task types define agent behavior, capabilities, and flow control.
/// See docs/task-types.md for the design document.
module cydo.domain.task_types.definition;

import std.typecons : Nullable;
import cydo.foundation.platform.features : Feature, Platform, currentPlatform, requireDriverSupport, requireFeature;
import cydo.protocol : TaskOverrides;
import djinja.ast.node : TemplateNode;
import uninode.serialization : serialize = serializeToUniNode;

version (unittest) import std.path : buildPath;

version (unittest) import cydo.foundation.testing : TestDir;

import configy.attributes : Key, Name, Optional, SetInfo;
import configy.read : ConfigParser;
import cydo.domain.task_types.status_file : defaultStatusFileExpr, evaluateStatusFile;
import cydo.domain.policy.unsandboxed_command : defaultUnsandboxedCommandExecutionExpr,
	evaluateUnsandboxedCommandExecution;

import cydo.foundation.text.template_functions : ParsedTemplateOverride, PromptConfigException,
	TemplateHelpers, loadTemplate, parseTemplateAst = parseTemplateOverride, renderStrictTemplate;
import cydo.runtime.config : modelSelectionWhitespaceError;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException, loadConfigYaml, parseConfigNode, readConfigText;

import std.algorithm : canFind, filter, map, reverse, sort;
import std.array : array, join;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.string : lineSplitter, strip;
import std.traits : FieldNameTuple;

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

enum OutputType : string
{
	report = "report",
	commit = "commit",
	worktree = "worktree",
}

struct DiskCleanupConfig
{
	@Optional bool on_exit = true;
	@Optional string daily;
	@Optional long threshold_bytes = 10_485_760;
}

private bool validDailyDiskCleanupTime(string time)
{
	return time.length == 0 || (time.length == 5 && time[2] == ':'
		&& time[0] >= '0' && time[0] <= '2' && time[1] >= '0' && time[1] <= '9'
		&& time[0 .. 2] <= "23" && time[3] >= '0' && time[3] <= '5'
		&& time[4] >= '0' && time[4] <= '9');
}

enum WorktreeMode : string
{
	inherit = "inherit",
	require = "require",
	fork = "fork",
}

/// Default agent expression — pass the parent's agent type through unchanged.
enum string defaultAgentExpr = "{{ parent_agent_type }}";

/// A Djinja template loaded from a YAML scalar. Keeping it distinct from
/// `string` forces every runtime consumer to render it explicitly.
struct DjinjaTemplate
{
private:
	string source_;

public:
	this(string source) pure
	{
		source_ = source;
	}

	static DjinjaTemplate fromString(string source)
	{
		return DjinjaTemplate(source);
	}

	void opAssign(string source)
	{
		source_ = source;
	}

	string render(string[string] vars) const
	{
		return substituteVars(source_, vars);
	}

	bool empty() const pure nothrow @safe @nogc
	{
		return source_.length == 0;
	}

	bool dynamic() const
	{
		return source_.canFind("{{");
	}

	/// Raw template source for validation, diagnostics, and configuration UI.
	string source() const pure nothrow @safe @nogc
	{
		return source_;
	}
}

struct ContinuationDef
{
	string task_type;
	bool keep_context;
	@Optional WorktreeMode worktree;
	@Optional string prompt_template;
	@Optional string description;
	@Optional bool enabled = true;
}

struct CreatableTaskDef
{
	string name;
	@Optional string task_type; // actual type to create (defaults to name)
	@Optional WorktreeMode worktree;
	@Optional string prompt_template;
	@Optional string result_note;
	@Optional string description;
	@Optional bool enabled = true;

	/// Resolve the actual task type (task_type field, or name if unset).
	string resolvedType() const
	{
		return task_type.length > 0 ? task_type : name;
	}
}

struct CreatableEntryPointDef
{
	string name; // entry point name from the YAML mapping key
	@Optional string description;
	@Optional bool enabled = true;
	@Optional @Name("default") bool default_;
}

struct UserEntryPointDef
{
	string name; // from YAML mapping key
	@Optional string task_type; // defaults to name
	string description; // required — shown in UI
	@Optional string prompt_template;
	@Optional WorktreeMode worktree;
	/// CyDo starts tasks here itself; the UI does not offer it.
	@Optional bool system;
	@Optional bool enabled = true;

	@Optional string[] workspaces;

	bool allowsWorkspace(string workspace) const
	{
		return workspaces.length == 0 || workspaces.canFind(workspace);
	}

	string resolvedType() const
	{
		return task_type.length > 0 ? task_type : name;
	}
}

TaskTypeDef applyTaskOverrides(TaskTypeDef def, const TaskOverrides overrides) pure
{
	if (!overrides.model_class.isNull)
		def.model_class = DjinjaTemplate(overrides.model_class.get);
	if (!overrides.read_only.isNull)
		def.read_only = overrides.read_only.get;
	if (!overrides.status_file.isNull)
		def.status_file = overrides.status_file.get ? "yes" : "no";
	if (!overrides.allow_native_subagents.isNull)
		def.allow_native_subagents = overrides.allow_native_subagents.get;
	if (!overrides.unsandboxed_command_execution.isNull)
		def.unsandboxed_command_execution = overrides.unsandboxed_command_execution.get;
	return def;
}

struct TaskTypeDef
{
	// Name (populated from YAML mapping key via @Key)
	string name;

	// Identity
	@Optional string icon;
	@Optional string agent_description;
	@Optional string tool_guidance;
	@Optional string system_prompt_template;

	// Capabilities
	DjinjaTemplate model_class = DjinjaTemplate("large");
	@Optional bool read_only;
	@Optional OutputType[] output_type;
	@Optional DiskCleanupConfig disk_cleanup;
	@Optional bool allow_native_subagents;
	@Optional SetInfo!bool allow_wait_until;
	string unsandboxed_command_execution = defaultUnsandboxedCommandExecutionExpr;
	string status_file = defaultStatusFileExpr;

	// Flow control
	@Optional @Key("name") CreatableTaskDef[] creatable_tasks;
	@Optional @Key("name") CreatableEntryPointDef[] creatable_entry_points;
	@Optional ContinuationDef[string] continuations;
	@Optional ContinuationDef on_yield; // auto-continuation on clean exit

	// Execution
	@Optional uint max_turns;
	DjinjaTemplate agent = DjinjaTemplate(defaultAgentExpr);
	@Optional SetInfo!(string[]) allowed_agents;

	// Memory
	@Optional bool memory;

	@Optional bool enabled = true;
}

/// Values every enabled task type inherits unless it sets its own.
struct TaskTypeDefaults
{
	@Optional DiskCleanupConfig disk_cleanup;
	@Optional SetInfo!bool allow_wait_until;
	string status_file = defaultStatusFileExpr;
	@Optional bool memory;
}

/// The TaskTypeDef fields `task_type_defaults` does not accept, and why.
private enum string[string] taskTypeDefaultExclusions = [
	"name": "identifies one type",
	"icon": "identifies one type",
	"agent_description": "identifies one type",
	"tool_guidance": "identifies one type",
	"enabled": "identifies one type",
	"system_prompt_template": "defines one role",
	"output_type": "defines one role",
	"read_only": "defines one role",
	"creatable_tasks": "defines the task graph",
	"creatable_entry_points": "defines the task graph",
	"continuations": "defines the task graph",
	"on_yield": "defines the task graph",
	"model_class": "every shipped type sets it, so a default would do nothing",
	"agent": "a default would stop sub-tasks following their parent's agent",
	"allowed_agents": "reads as a restriction, but a type's own list replaces it",
	"unsandboxed_command_execution": "config.yaml has the global switch",
	"allow_native_subagents": "a default of true invalidates types with creatable_tasks",
	"max_turns": "not enforced at runtime",
];

static foreach (field; FieldNameTuple!TaskTypeDef)
	static assert(__traits(hasMember, TaskTypeDefaults, field) != !!(field in taskTypeDefaultExclusions),
		"TaskTypeDef." ~ field ~ ": pick one: accept it in TaskTypeDefaults, or list it in "
		~ "taskTypeDefaultExclusions with a reason");

static foreach (field; taskTypeDefaultExclusions.keys)
	static assert(__traits(hasMember, TaskTypeDef, field),
		"taskTypeDefaultExclusions lists '" ~ field ~ "', which is not a TaskTypeDef field");

/// Each default must be a TaskTypeDef field of the same type and initial value,
/// so an absent block changes nothing.
static foreach (field; FieldNameTuple!TaskTypeDefaults)
{
	static assert(is(typeof(__traits(getMember, TaskTypeDefaults.init, field))
		== typeof(__traits(getMember, TaskTypeDef.init, field))));
	static assert(__traits(getMember, TaskTypeDefaults.init, field) == __traits(getMember, TaskTypeDef.init, field));
}

TaskTypeDef copyTaskTypeDefinition(ref const TaskTypeDef source) pure
{
	import std.traits : isAssociativeArray, isDynamicArray;

	TaskTypeDef result;
	static foreach (i; 0 .. TaskTypeDef.tupleof.length)
	{
		static if (is(typeof(result.tupleof[i]) == SetInfo!(string[])))
			result.tupleof[i] = SetInfo!(string[])(source.tupleof[i].value.dup, source.tupleof[i].set);
		else static if (is(typeof(result.tupleof[i]) == string))
			result.tupleof[i] = source.tupleof[i];
		else static if (isAssociativeArray!(typeof(result.tupleof[i])))
		{
			foreach (key, value; source.tupleof[i])
				result.tupleof[i][key] = value;
		}
		else static if (isDynamicArray!(typeof(result.tupleof[i])))
			result.tupleof[i] = source.tupleof[i].dup;
		else
			result.tupleof[i] = source.tupleof[i];
	}
	return result;
}

// Top-level wrapper struct for YAML parsing (configy requires a struct).
struct TaskTypesFile
{
	@Optional TaskTypeDefaults task_type_defaults;
	@Key("name") TaskTypeDef[] task_types;
	@Optional @Key("name") UserEntryPointDef[] user_entry_points;
	@Optional @Key("name") SingletonDef[] singletons;
}

struct SingletonAudience
{
	enum Kind { interactive, all, types }
	Kind kind;
	string[] types; /// Non-empty exactly when kind == Kind.types.

	enum interactive = SingletonAudience(Kind.interactive);
	enum all = SingletonAudience(Kind.all);

	static SingletonAudience fromYAML(scope ConfigParser!SingletonAudience parser)
	{
		import dyaml.node : NodeID;

		enum invalidMessage = "expected `interactive`, `all`, or a list of task type names";
		switch (parser.node.nodeID)
		{
			case NodeID.scalar:
				auto value = parser.parseAs!string;
				if (value == "interactive")
					return interactive;
				if (value == "all")
					return all;
				throw new Exception(invalidMessage);
			case NodeID.sequence:
				auto list = parser.parseAs!(string[]);
				if (list.length == 0)
					throw new Exception("offered_to list cannot be empty (use `task_type: \"\"` to disable)");
				bool[string] seen;
				foreach (item; list)
				{
					if (item in seen)
						throw new Exception(format("duplicate task type '%s' in offered_to", item));
					seen[item] = true;
				}
				return SingletonAudience(Kind.types, list);
			default:
				throw new Exception(invalidMessage);
		}
	}

	/// Whether a caller of `typeName` (interactive or not) is in the audience.
	bool admits(string typeName, bool callerInteractive) const
	{
		final switch (kind)
		{
			case Kind.interactive:
				return callerInteractive;
			case Kind.all:
				return true;
			case Kind.types:
				return types.canFind(typeName);
		}
	}
}

struct SingletonDef
{
	string name;
	string task_type;
	string prompt_template;
	string title;
	@Optional SingletonAudience offered_to = SingletonAudience.interactive;
	@Optional string description;
	@Optional string steward_domain;

	bool isSteward() const
	{
		return steward_domain.strip.length > 0;
	}
}

/// Combined result of loading task types (types + entry points).
struct TaskTypeConfig
{
	TaskTypeDef[] types;
	UserEntryPointDef[] entryPoints;
	SingletonDef[] singletons;
	TaskTypeDefaults defaults;
}

/// Look up a task type by name. Returns a pointer into the array, or null.
inout(TaskTypeDef)* byName(inout TaskTypeDef[] types, string name)
{
	foreach (ref t; types)
		if (t.name == name)
			return &t;
	return null;
}

/// Look up a creatable task def by name.
inout(CreatableTaskDef)* byName(inout CreatableTaskDef[] defs, string name)
{
	foreach (ref d; defs)
		if (d.name == name)
			return &d;
	return null;
}

/// Look up a creatable entry point def by name.
inout(CreatableEntryPointDef)* byName(inout CreatableEntryPointDef[] defs, string name)
{
	foreach (ref d; defs)
		if (d.name == name)
			return &d;
	return null;
}

/// Look up a user entry point def by name.
inout(UserEntryPointDef)* byName(inout UserEntryPointDef[] defs, string name)
{
	foreach (ref d; defs)
		if (d.name == name)
			return &d;
	return null;
}

inout(SingletonDef)* byName(inout SingletonDef[] defs, string name)
{
	foreach (ref d; defs)
		if (d.name == name)
			return &d;
	return null;
}

/// Returns the "interactive cluster": the set of types reachable from any
/// entry point type via keep_context continuations.
bool[string] interactiveTypeSet(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints)
{
	bool[string] result;
	void walk(string name)
	{
		if (name in result)
			return;
		result[name] = true;
		auto d = types.byName(name);
		if (d is null)
			return;
		foreach (_, ref c; d.continuations)
			if (c.keep_context)
				walk(c.task_type);
	}
	foreach (ref ep; entryPoints)
		walk(ep.resolvedType);
	return result;
}

/// Type changes in the task panel use public entry points as their roots.
/// System-only entry points cannot make a type eligible as a source or destination.
bool[string] taskTypeChangeInteractiveSet(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints)
{
	return interactiveTypeSet(types, entryPoints.filter!(entry => !entry.system).array);
}

string taskTypeChangeDestinationRefusal(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints,
	bool[string] interactive, string destination, bool hasWorktree)
{
	if (types.byName(destination) is null)
		return "Unknown task type: " ~ destination;
	if (destination !in interactive)
		return "Task type '" ~ destination ~ "' is not interactive";
	if (hasWorktree)
		return null;

	bool hasEntryPoint;
	foreach (ref entry; entryPoints)
	{
		if (entry.resolvedType != destination)
			continue;
		if (entry.worktree == WorktreeMode.inherit)
			return null;
		hasEntryPoint = true;
	}
	return hasEntryPoint ? "Task type '" ~ destination ~ "' needs a worktree, and this task has none" : null;
}

/// `destinations` are the entry points available in the task's workspace. The
/// source only has to be interactive somewhere, so that a task can leave a type
/// its workspace no longer offers.
string[] taskTypeChangeDestinations(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints,
	const(UserEntryPointDef)[] destinations, string source, bool hasWorktree)
{
	auto sources = taskTypeChangeInteractiveSet(types, entryPoints);
	if (source !in sources || types.byName(source) is null)
		return null;
	auto interactive = taskTypeChangeInteractiveSet(types, destinations);
	string[] options;
	foreach (ref type; types)
		if (type.name == source
			|| !taskTypeChangeDestinationRefusal(types, destinations, interactive, type.name, hasWorktree).length)
			options ~= type.name;
	return options;
}

unittest // Shipped destinations follow YAML order and the task's worktree availability.
{
	auto config = loadTaskTypes(packagedTaskTypesPath());
	auto available = config.entryPoints.filter!(entry => entry.allowsWorkspace("")).array;
	auto destinations = ["blank", "conversation", "plan_mode", "bug_mode", "write_mode"];
	assert(taskTypeChangeDestinations(config.types, config.entryPoints, available, "blank", false) == destinations);
	assert(taskTypeChangeDestinations(config.types, config.entryPoints, available, "blank", true) == destinations ~ "isolated");
	foreach (source; ["plan", "integrator"])
		assert(taskTypeChangeDestinations(config.types, config.entryPoints, available, source, true).length == 0);
}

@("The shipped Configure entry point is public and scoped to cydo-config")
unittest
{
	auto path = packagedTaskTypesPath();
	foreach (platform; [Platform.linux, Platform.windows])
	{
		auto catalog = composeTaskTypeLayers(readTaskTypeLayers([path]), platform);
		auto entry = catalog.entryPoints.byName("configure");
		assert(entry !is null && !entry.system && entry.resolvedType == "configure");
		assert(entry.workspaces == ["cydo-config"]);
	}
}

@("The shipped Configure system prompt directs the agent to AGENTS.md")
unittest
{
	import std.path : dirName;

	auto path = packagedTaskTypesPath();
	auto catalog = loadTaskTypes(path);
	auto type = catalog.types.byName("configure");
	assert(type !is null);
	auto prompt = loadTaskTypeSystemPrompt(*type, catalog.types, "configure", [dirName(path)],
		TaskAudience.userFacing, false, "/tasks/7/output.md", extraVars: ["tid": "7"]);
	assert(prompt.canFind("AGENTS.md"), prompt);
	assert(prompt.canFind("`/tasks/7`"), prompt);
	assert(prompt.lineSplitter.canFind("Your CyDo task ID is 7."), prompt);
	assert(!prompt.canFind("{{"), prompt);
}

unittest // Public entry points and their keep-context destinations can talk to the user.
{
	auto config = loadTaskTypes(packagedTaskTypesPath());
	foreach (name; ["write_mode", "isolated", "conversation", "plan_mode", "bug_mode"])
		assert(isUserFacingType(config.types, config.entryPoints, name), name);
}

unittest // Singletons and handoff destinations are excluded.
{
	auto config = loadTaskTypes(packagedTaskTypesPath());
	foreach (name; ["integrator", "plan"])
		assert(!isUserFacingType(config.types, config.entryPoints, name), name);
}

unittest // A system entry point does not make its keep-context destinations user-facing.
{
	auto types = [
		TaskTypeDef(name: "internal", continuations: [
			"continue": ContinuationDef(task_type: "destination", keep_context: true),
		]),
		TaskTypeDef(name: "destination"),
	];
	auto entries = [UserEntryPointDef(name: "internal", system: true)];
	assert(!isUserFacingType(types, entries, "internal"));
	assert(!isUserFacingType(types, entries, "destination"));
}

unittest // Entry point worktree requirements and keep-context reachability determine destinations.
{
	auto types = [
		TaskTypeDef(name: "start", continuations: [
			"change": ContinuationDef(task_type: "continuation", keep_context: true),
			"missing": ContinuationDef(task_type: "missing", keep_context: true),
		]),
		TaskTypeDef(name: "mixed"),
		TaskTypeDef(name: "forked"),
		TaskTypeDef(name: "continuation"),
		TaskTypeDef(name: "internal"),
	];
	auto entries = [
		UserEntryPointDef(name: "start"),
		UserEntryPointDef(name: "required", task_type: "mixed", worktree: WorktreeMode.require),
		UserEntryPointDef(name: "inherited", task_type: "mixed", worktree: WorktreeMode.inherit),
		UserEntryPointDef(name: "forked", worktree: WorktreeMode.fork),
		UserEntryPointDef(name: "internal", system: true),
	];
	assert(taskTypeChangeDestinations(types, entries, entries, "start", false) == ["start", "mixed", "continuation"]);
	assert(taskTypeChangeDestinations(types, entries, entries, "start", true) == ["start", "mixed", "forked", "continuation"]);
	assert(taskTypeChangeDestinations(types, entries, entries, "forked", false)
		== ["start", "mixed", "forked", "continuation"]);
	assert(taskTypeChangeDestinations(types, entries, entries, "missing", false).length == 0);
	assert(taskTypeChangeDestinations(types, entries, entries, "internal", true).length == 0);
	assert(taskTypeChangeDestinationRefusal(types, entries, taskTypeChangeInteractiveSet(types, entries),
		"internal", true) == "Task type 'internal' is not interactive");
}

/// Returns true if the type is in the public interactive cluster.
bool isUserFacingType(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints,
	string typeName)
{
	return (typeName in taskTypeChangeInteractiveSet(types, entryPoints)) !is null;
}

/// Who a task's conversation is with.
enum TaskAudience
{
	userFacing, /// A person converses with it.
	singleton,  /// Other tasks send requests to this service task.
	agentic,    /// System-spawned work.
}

/// Returns true if the given type name is in the interactive cluster.
/// These types are all permitted to call AskUserQuestion.
bool isInteractive(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints, string typeName)
{
	return (typeName in interactiveTypeSet(types, entryPoints)) !is null;
}

bool waitUntilAllowed(const TaskTypeDef[] types, const UserEntryPointDef[] entryPoints,
	const SingletonDef[] singletons, string typeName)
{
	import std.algorithm : any;

	if (auto def = types.byName(typeName))
		if (def.allow_wait_until.set)
			return def.allow_wait_until.value;
	return isInteractive(types, entryPoints, typeName)
		|| singletons.any!(s => s.task_type == typeName);
}

@("waitUntilAllowed defaults to interactive or singleton types and respects explicit overrides")
unittest
{
	TaskTypeDef interactiveType = TaskTypeDef(name: "chat");
	TaskTypeDef interactiveDisabled = TaskTypeDef(name: "chat_no_wait",
		allow_wait_until: SetInfo!bool(false, true));
	TaskTypeDef subtaskType = TaskTypeDef(name: "worker");
	TaskTypeDef subtaskEnabled = TaskTypeDef(name: "worker_wait",
		allow_wait_until: SetInfo!bool(true, true));
	TaskTypeDef singletonType = TaskTypeDef(name: "monitor");
	const types = [interactiveType, interactiveDisabled, subtaskType, subtaskEnabled, singletonType];
	const entryPoints = [
		UserEntryPointDef("chat", "chat"),
		UserEntryPointDef("chat_no_wait", "chat_no_wait"),
	];
	const singletons = [SingletonDef("monitor", "monitor")];

	assert(waitUntilAllowed(types, entryPoints, singletons, "chat"));
	assert(!waitUntilAllowed(types, entryPoints, singletons, "worker"));
	assert(waitUntilAllowed(types, entryPoints, singletons, "monitor"));
	assert(!waitUntilAllowed(types, entryPoints, singletons, "chat_no_wait"));
	assert(waitUntilAllowed(types, entryPoints, singletons, "worker_wait"));
}

const(SingletonDef)[] singletonsOfferedTo(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints,
	const(SingletonDef)[] singletons, string typeName)
{
	auto interactive = isInteractive(types, entryPoints, typeName);
	return singletons.filter!(s => s.task_type != typeName
		&& s.offered_to.admits(typeName, interactive)).array;
}

unittest
{
	TaskTypeDef interactiveTask;
	interactiveTask.name = "conversation";
	TaskTypeDef isolatedTask;
	isolatedTask.name = "isolated";
	TaskTypeDef integratorTask;
	integratorTask.name = "integrator";
	TaskTypeDef reviewerTask;
	reviewerTask.name = "reviewer";
	auto types = [interactiveTask, isolatedTask, integratorTask, reviewerTask];
	auto entryPoints = [UserEntryPointDef("chat", "conversation")];
	auto interactiveOnly = SingletonDef("review", "reviewer");
	auto integrator = SingletonDef("integrate", "integrator", "", "", SingletonAudience.all);
	auto reviewer = SingletonDef("review", "reviewer", "", "", SingletonAudience.all);

	assert(singletonsOfferedTo(types, entryPoints, [interactiveOnly, integrator],
		"conversation") == [interactiveOnly, integrator]);
	assert(singletonsOfferedTo(types, entryPoints, [interactiveOnly, integrator],
		"isolated") == [integrator]);

	// The all audience includes other singleton types outside the interactive cluster.
	assert(singletonsOfferedTo(types, entryPoints, [integrator, reviewer],
		"integrator") == [reviewer]);
	assert(singletonsOfferedTo(types, entryPoints, [integrator, reviewer],
		"reviewer") == [integrator]);

	entryPoints ~= [UserEntryPointDef("integrate", "integrator", system: true),
		UserEntryPointDef("review", "reviewer", system: true)];
	auto interactiveIntegrator = SingletonDef("integrate", "integrator");
	assert(singletonsOfferedTo(types, entryPoints, [interactiveIntegrator, interactiveOnly],
		"integrator") == [interactiveOnly]);
	assert(singletonsOfferedTo(types, entryPoints, [interactiveIntegrator, interactiveOnly],
		"reviewer") == [interactiveIntegrator]);

	TaskTypeDef autonomousA;
	autonomousA.name = "autonomousA";
	TaskTypeDef interactiveB;
	interactiveB.name = "interactiveB";
	TaskTypeDef unlistedAuto;
	unlistedAuto.name = "unlistedAuto";
	auto listTypes = types ~ [autonomousA, interactiveB, unlistedAuto];
	auto listEntryPoints = entryPoints ~ [UserEntryPointDef("b", "interactiveB")];
	auto listSingleton = SingletonDef("desk", "reviewer", "", "",
		SingletonAudience(SingletonAudience.Kind.types, ["autonomousA", "interactiveB"]));
	assert(singletonsOfferedTo(listTypes, listEntryPoints, [listSingleton], "autonomousA") == [listSingleton]);
	assert(singletonsOfferedTo(listTypes, listEntryPoints, [listSingleton], "interactiveB") == [listSingleton]);
	assert(singletonsOfferedTo(listTypes, listEntryPoints, [listSingleton], "conversation").length == 0);
	assert(singletonsOfferedTo(listTypes, listEntryPoints, [listSingleton], "unlistedAuto").length == 0);
	assert(singletonsOfferedTo(listTypes, listEntryPoints, [listSingleton], "integrator").length == 0);
	assert(singletonsOfferedTo(listTypes, listEntryPoints, [listSingleton], "reviewer").length == 0);
}

string formatCompactSingletonToolSummary(const(SingletonDef)[] singletons)
{
	return singletons.map!((s) {
		if (s.isSteward)
			return "- " ~ s.name ~ ": steward — " ~ s.steward_domain.strip.lineSplitter.front;
		return "- " ~ s.name ~ ": "
			~ (s.description.length ? s.description.lineSplitter.front : "");
	}).join("\n");
}

struct CreatableEntryPoint
{
	CreatableEntryPointDef edge;
	const(UserEntryPointDef) target;
}

unittest
{
	TaskTypeDef caller;
	caller.name = "caller";
	caller.creatable_entry_points = [
		CreatableEntryPointDef("a"),
		CreatableEntryPointDef("missing"),
		CreatableEntryPointDef("internal"),
		CreatableEntryPointDef("b", "X\nMore about X"),
	];
	TaskTypeDef worker;
	worker.name = "worker";
	auto types = [caller, worker];
	auto entryPoints = [
		UserEntryPointDef("b", "worker", "Start B"),
		UserEntryPointDef("internal", "worker", "Internal", "", WorktreeMode.inherit, true),
		UserEntryPointDef("a", "worker", "Start A\nMore about A"),
	];

	auto view = creatableEntryPointsOf(types, entryPoints, "caller");
	assert(view.map!(entry => entry.edge.name).array == ["a", "b"]);
	assert(view.map!(entry => entry.target.name).array == ["a", "b"]);
	assert(formatCompactCreatableEntryPointToolSummary(types, entryPoints, "caller") == "- a: Start A\n- b: X");
	assert(formatCompactCreatableEntryPointToolSummary(types, entryPoints, "worker") is null);
}

/// Return the type's edges to existing, non-system entry points.
CreatableEntryPoint[] creatableEntryPointsOf(const(TaskTypeDef)[] types,
	const(UserEntryPointDef)[] entryPoints, string typeName)
{
	CreatableEntryPoint[] result;
	if (auto type = types.byName(typeName))
		foreach (ref edge; type.creatable_entry_points)
		{
			auto target = entryPoints.byName(edge.name);
			if (target !is null && !target.system)
				result ~= CreatableEntryPoint(edge, *target);
		}
	return result;
}

string formatCompactCreatableEntryPointToolSummary(const(TaskTypeDef)[] types,
	const(UserEntryPointDef)[] entryPoints, string typeName)
{
	return creatableEntryPointsOf(types, entryPoints, typeName).map!((entry) {
		auto description = entry.edge.description.length ? entry.edge.description : entry.target.description;
		return "- " ~ entry.edge.name ~ (entry.edge.default_ ? " (default)" : "")
			~ ": " ~ (description.length ? description.lineSplitter.front : "");
	}).join("\n");
}

// ---------------------------------------------------------------------------
// Loader
// ---------------------------------------------------------------------------

import dyaml.node : Node, NodeID;

/// Load task types from one or more YAML files, merging them in order
/// (later files override earlier ones at the YAML level).
TaskTypeConfig loadTaskTypes(string[] paths...)
{
	string[] loadedPaths;
	return loadTaskTypeLayers(paths, loadedPaths);
}

package(cydo) TaskTypeConfig loadTaskTypeLayers(string[] paths, out string[] loadedPaths)
{
	auto sources = readTaskTypeLayers(paths);
	if (sources.length == 0)
		throw new ConfigFileException(ConfigErrorKind.invalid, paths.join(", "), "no task type files found");
	loadedPaths = sources.map!(source => source.path).array;
	return composeTaskTypeLayers(sources);
}

struct TaskTypeLayerSource
{
	string path;
	string text;
}

TaskTypeLayerSource[] readTaskTypeLayers(string[] paths)
{
	TaskTypeLayerSource[] sources;
	foreach (path; paths)
	{
		string text;
		if (readConfigText(path, text))
			sources ~= TaskTypeLayerSource(path, text);
	}
	return sources;
}

TaskTypeConfig composeTaskTypeLayers(TaskTypeLayerSource[] sources, Platform platform = currentPlatform)
{
	assert(sources.length > 0);
	return parseTaskTypeRoot(mergeTaskTypeLayers(sources), sources.map!(source => source.path).join(", "), platform);
}

package(cydo) Node mergeTaskTypeLayers(TaskTypeLayerSource[] sources, Node root = Node.init)
{
	foreach (ref source; sources)
	{
		auto node = loadConfigYaml(source.text, source.path);
		if (node.nodeID != NodeID.mapping)
			throw new ConfigFileException(ConfigErrorKind.invalid, source.path,
				atYamlNode(node, "task type YAML root must be a mapping"));
		root = root.nodeID == NodeID.invalid ? node : deepMerge(root, node);
	}
	return root;
}

package(cydo) TaskTypeConfig parseTaskTypeRoot(Node root, string paths, Platform platform = currentPlatform)
{
	// Bind the root as written first, so each error is reported once at its source.
	auto result = parseConfigNode!TaskTypesFile(root, paths);
	try
	{
		auto defaults = result.task_type_defaults;
		checkTaskTypeDefaults(defaults, root, platform);
		// Disabled types bind to the field defaults, so they pass.
		foreach (ref type; result.task_types)
			checkDiskCleanup(type.disk_cleanup, root["task_types"][type.name], "task_types." ~ type.name);
		if ("task_type_defaults" in root)
			result = parseConfigNode!TaskTypesFile(expandTaskTypeDefaults(root, result.task_types), paths);
		removeDisabled(result, root);
		foreach (ref def; result.task_types)
		{
			if (["yes", "ask"].canFind(def.unsandboxed_command_execution))
				requireFeature(Feature.unsandboxedCommand,
					format!"task_types['%s'].unsandboxed_command_execution"(def.name), platform);
			if (def.allow_wait_until.set && def.allow_wait_until.value)
				requireFeature(Feature.terminal,
					format!"task_types['%s'].allow_wait_until (WaitUntil)"(def.name), platform);
		}

		// Ensure "blank" type always exists even if not in any config file.
		if (result.task_types.byName("blank") is null)
		{
			TaskTypeDef blank;
			blank.name = "blank";
			blank.icon = "blank";
			blank.model_class = DjinjaTemplate("large");
			blank.allow_native_subagents = true;
			static foreach (field; FieldNameTuple!TaskTypeDefaults)
				__traits(getMember, blank, field) = __traits(getMember, defaults, field);
			result.task_types = blank ~ result.task_types;
		}
		if (result.user_entry_points.byName("blank") is null)
		{
			UserEntryPointDef ep;
			ep.name = "blank";
			ep.task_type = "blank";
			ep.description = "Plain agent session — just the agent, without CyDo's planning, delegation, or review";
			ep.prompt_template = "prompts/blank.md";
			result.user_entry_points = ep ~ result.user_entry_points;
		}

		SingletonDef[] singletons;
		foreach (ref singleton; result.singletons)
		{
			auto target = root["singletons"][singleton.name]["task_type"];
			enforce(result.user_entry_points.byName(singleton.name) is null,
				atYamlNode(target, "singletons: '" ~ singleton.name ~ "' is already an entry point"));
			if (singleton.task_type.length == 0)
				continue;
			enforce(result.task_types.byName(singleton.task_type) !is null,
				atYamlNode(target, "singletons: '" ~ singleton.name ~ "' has unknown task type '" ~ singleton.task_type ~ "'"));
			if (singleton.offered_to.kind == SingletonAudience.Kind.types)
			{
				auto offeredNode = root["singletons"][singleton.name]["offered_to"];
				foreach (offeredType; singleton.offered_to.types)
				{
					enforce(result.task_types.byName(offeredType) !is null,
						atYamlNode(offeredNode, format("singletons: '%s' offered_to names unknown task type '%s'",
							singleton.name, offeredType)));
					enforce(offeredType != singleton.task_type,
						atYamlNode(offeredNode, format("singletons: '%s' offered_to lists its own task type '%s'",
							singleton.name, offeredType)));
				}
			}
			UserEntryPointDef ep;
			ep.name = singleton.name;
			ep.task_type = singleton.task_type;
			ep.prompt_template = singleton.prompt_template;
			ep.system = true;
			result.user_entry_points ~= ep;
			singletons ~= singleton;
		}

		return TaskTypeConfig(result.task_types, result.user_entry_points, singletons, defaults);
	}
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, paths, e.msg);
}

unittest
{
	import std.exception : collectException;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto base = buildPath(scratch.path, "cydo-test-task-type-mapping-root-base.yaml");
	auto overlay = buildPath(scratch.path, "cydo-test-task-type-mapping-root-overlay.yaml");
	write(base, "task_types: {}\n");
	scope (exit) remove(base);
	write(overlay, "- invalid overlay\n");
	scope (exit) remove(overlay);
	auto error = collectException!ConfigFileException(loadTaskTypes(base, overlay));
	assert(error !is null && error.kind == ConfigErrorKind.invalid && error.path == overlay);
	assert(error.msg == overlay ~ ": invalid: " ~ overlay ~ ":1: task type YAML root must be a mapping");
}

unittest // A syntax error identifies the malformed layer.
{
	import std.exception : collectException;

	enum overlay = "syntax-overlay.yaml";
	auto error = collectException!ConfigFileException(composeTaskTypeLayers([
		TaskTypeLayerSource("base.yaml", "task_types: {}\n"),
		TaskTypeLayerSource(overlay, "# comment\ntask_types: ]\n"),
	]));
	assert(error !is null && error.kind == ConfigErrorKind.syntax && error.path == overlay);
	assert(error.msg.canFind("\n" ~ overlay ~ ":2,"), error.msg);
}

unittest // A YAML constructor failure identifies the malformed layer.
{
	import std.exception : collectException;

	enum overlay = "timestamp-overlay.yaml";
	auto error = collectException!ConfigFileException(composeTaskTypeLayers([
		TaskTypeLayerSource("base.yaml", "task_types: {}\n"),
		TaskTypeLayerSource(overlay, "task_types: !!timestamp garbage\n"),
	]));
	assert(error !is null && error.kind == ConfigErrorKind.syntax && error.path == overlay);
	assert(error.msg.canFind(overlay ~ ": syntax error: Unable to parse timestamp value: garbage"), error.msg);
}

unittest // Schema errors include the merged paths and the offending layer's YAML mark.
{
	import std.exception : collectException;
	import std.typecons : tuple;

	enum base = "schema-base.yaml";
	enum overlay = "schema-overlay.yaml";
	foreach (test; [tuple("read_only: [true]", "read_only"), tuple("bogus: true", "bogus")])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers([
			TaskTypeLayerSource(base, "task_types:\n  sample:\n    agent_description: Base\n"),
			TaskTypeLayerSource(overlay, "task_types:\n  sample:\n    " ~ test[0] ~ "\n"),
		]));
		assert(error !is null && error.kind == ConfigErrorKind.invalid, test[0]);
		assert(error.path == base ~ ", " ~ overlay, error.msg);
		assert(error.msg.canFind(overlay ~ "(2:") && error.msg.canFind(test[1]), error.msg);
	}
}

unittest // Scalar tag errors point to the overlay that supplied the value.
{
	import std.exception : collectException;
	import std.typecons : tuple;

	auto base = TaskTypeLayerSource("base.yaml", "task_types:\n  sample:\n    read_only: true\n    icon: base\n");
	foreach (test; [
		tuple("read_only: \"yes\"", "task_types.sample.read_only: Expected a value tagged !!bool"),
		tuple("icon: 5", "task_types.sample.icon: Expected a value tagged !!str"),
	])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers([
			base, TaskTypeLayerSource("overlay.yaml", "task_types:\n  sample:\n    " ~ test[0] ~ "\n"),
		]));
		assert(error !is null && error.kind == ConfigErrorKind.invalid, test[0]);
		assert(error.msg.canFind("overlay.yaml(2:"), error.msg);
		assert(error.msg.canFind(test[1]), error.msg);
	}
}

unittest // A null optional section is absent throughout task-type loading.
{
	auto config = composeTaskTypeLayers([
		TaskTypeLayerSource("null-entry-points.yaml", "task_types: {}\nuser_entry_points: ~\n"),
	]);
	assert(config.entryPoints.length == 1 && config.entryPoints[0].name == "blank");
}

unittest // A non-mapping override cannot replace a mapping.
{
	import std.exception : collectException;
	import std.typecons : tuple;

	enum base = "mapping-base.yaml";
	enum overlay = "mapping-overlay.yaml";
	foreach (test; [
		tuple("task_types: [true]\n", ":1: task_types: expected a mapping"),
		tuple("task_types:\n  sample: invalid\n", ":2: task_types.sample: expected a mapping"),
	])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers([
			TaskTypeLayerSource(base, "task_types:\n  sample: {}\n"),
			TaskTypeLayerSource(overlay, test[0]),
		]));
		assert(error !is null && error.kind == ConfigErrorKind.invalid, test[0]);
		assert(error.path == overlay && error.msg.canFind(overlay ~ test[1]), error.msg);
	}
}

@("Exit disk cleanup defaults on and can be disabled")
unittest
{
	auto config = composeTaskTypeLayers([TaskTypeLayerSource("base.yaml", q"END
task_types:
  absent: {}
  empty: {disk_cleanup: {}}
  explicit: {disk_cleanup: {on_exit: true}}
  disabled: {disk_cleanup: {on_exit: false}}
END")]);
	foreach (name; ["absent", "empty", "explicit"])
		assert(config.types.byName(name).disk_cleanup.on_exit);
	assert(!config.types.byName("disabled").disk_cleanup.on_exit);
}

@("Disk cleanup requires a mapping with known, correctly typed fields")
unittest
{
	import std.exception : collectException;

	foreach (value; ["on_exit", "{unknown: true}", "{on_exit: 23}"])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers([
			TaskTypeLayerSource("base.yaml", "task_types: {worker: {disk_cleanup: " ~ value ~ "}}\n"),
		]));
		assert(error !is null && error.kind == ConfigErrorKind.invalid, value);
		assert(error.msg.canFind("disk_cleanup"), error.msg);
	}
}

@("Task type layers can override and explicitly reset exit disk cleanup")
unittest
{
	auto base = TaskTypeLayerSource("base.yaml", "task_types: {worker: {disk_cleanup: {on_exit: true}}}\n");
	auto overlay = TaskTypeLayerSource("overlay.yaml", "task_types: {worker: {disk_cleanup: {on_exit: false}}}\n");
	auto reset = TaskTypeLayerSource("reset.yaml", "task_types: {worker: {disk_cleanup: {on_exit: true}}}\n");
	assert(!composeTaskTypeLayers([base, overlay]).types.byName("worker").disk_cleanup.on_exit);
	assert(composeTaskTypeLayers([base, overlay, reset]).types.byName("worker").disk_cleanup.on_exit);
}

@("Disk cleanup threshold defaults to 10 MiB and accepts values past 32 bits")
unittest
{
	auto config = composeTaskTypeLayers([TaskTypeLayerSource("base.yaml", q"END
task_types:
  absent: {}
  empty: {disk_cleanup: {}}
  disabled: {disk_cleanup: {on_exit: false}}
  wide: {disk_cleanup: {threshold_bytes: 4294967296}}
END")]);
	foreach (name; ["absent", "empty", "disabled"])
		assert(config.types.byName(name).disk_cleanup.threshold_bytes == 10_485_760);
	assert(config.types.byName("wide").disk_cleanup.threshold_bytes == 4_294_967_296L);
	assert(config.types.byName("wide").disk_cleanup.on_exit);
}

@("Disk cleanup threshold rejects values that are not positive 64-bit integers")
unittest
{
	import std.exception : collectException;

	foreach (value; ["0", "-1", "1.5", "true", "\"10\"", "\"9223372036854775808\""])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers([
			TaskTypeLayerSource("base.yaml",
				"task_types: {worker: {disk_cleanup: {threshold_bytes: " ~ value ~ "}}}\n"),
		]));
		assert(error !is null, value);
		assert(error.msg.canFind("threshold_bytes"), value ~ ": " ~ error.msg);
	}
}

// The YAML constructor rejects the integer before the field is known, so this
// diagnostic locates the value by line and column only.
@("Disk cleanup threshold rejects an integer that overflows YAML")
unittest
{
	import std.exception : collectException;

	auto error = collectException!ConfigFileException(composeTaskTypeLayers([
		TaskTypeLayerSource("base.yaml",
			"task_types: {worker: {disk_cleanup: {threshold_bytes: 9223372036854775808}}}\n"),
	]));
	assert(error !is null && error.kind == ConfigErrorKind.syntax);
	assert(error.msg.canFind("base.yaml:1,"), error.msg);
}

@("Task type layers override disk cleanup threshold and on_exit independently")
unittest
{
	auto base = TaskTypeLayerSource("base.yaml",
		"task_types: {worker: {disk_cleanup: {on_exit: false, threshold_bytes: 100}}}\n");
	auto threshold = TaskTypeLayerSource("threshold.yaml",
		"task_types: {worker: {disk_cleanup: {threshold_bytes: 200}}}\n");
	auto onExit = TaskTypeLayerSource("on-exit.yaml",
		"task_types: {worker: {disk_cleanup: {on_exit: true}}}\n");

	auto cleanup = composeTaskTypeLayers([base, threshold]).types.byName("worker").disk_cleanup;
	assert(!cleanup.on_exit && cleanup.threshold_bytes == 200);
	cleanup = composeTaskTypeLayers([base, onExit]).types.byName("worker").disk_cleanup;
	assert(cleanup.on_exit && cleanup.threshold_bytes == 100);
}

@("Task type layers preserve, override and clear the daily disk cleanup time")
unittest
{
	auto defaults = composeTaskTypeLayers([TaskTypeLayerSource("base.yaml", q"END
task_types:
  absent: {}
  empty: {disk_cleanup: {}}
  exit_only: {disk_cleanup: {on_exit: false}}
  daily_only: {disk_cleanup: {daily: '04:30'}}
END")]);
	foreach (name; ["absent", "empty"])
		assert(defaults.types.byName(name).disk_cleanup == DiskCleanupConfig(true, ""), name);
	assert(defaults.types.byName("exit_only").disk_cleanup == DiskCleanupConfig(false, ""));
	assert(defaults.types.byName("daily_only").disk_cleanup == DiskCleanupConfig(true, "04:30"));

	static TaskTypeLayerSource layer(string name, string cleanup)
	{
		return TaskTypeLayerSource(name, "task_types: {worker: {disk_cleanup: " ~ cleanup ~ "}}\n");
	}

	static DiskCleanupConfig compose(TaskTypeLayerSource[] layers...)
	{
		return composeTaskTypeLayers(layers.dup).types.byName("worker").disk_cleanup;
	}

	auto base = layer("base.yaml", "{on_exit: false, daily: '00:00', threshold_bytes: 90}");
	auto time = layer("time.yaml", "{daily: '23:59'}");
	auto exit = layer("exit.yaml", "{on_exit: true}");
	auto threshold = layer("threshold.yaml", "{threshold_bytes: 120}");
	auto clear = layer("clear.yaml", "{daily: ''}");

	assert(compose(base, time) == DiskCleanupConfig(false, "23:59", 90));
	assert(compose(base, exit) == DiskCleanupConfig(true, "00:00", 90));
	assert(compose(base, time, exit) == DiskCleanupConfig(true, "23:59", 90));
	assert(compose(base, exit, time) == DiskCleanupConfig(true, "23:59", 90));
	assert(compose(base, clear) == DiskCleanupConfig(false, "", 90));
	assert(compose(base, threshold) == DiskCleanupConfig(false, "00:00", 120));
	assert(compose(base, threshold, time) == DiskCleanupConfig(false, "23:59", 120));
	assert(compose(base, exit, clear) == DiskCleanupConfig(true, "", 90));
}

@("Loading rejects malformed daily disk cleanup times")
unittest
{
	import std.exception : collectException;

	static TaskTypeLayerSource daily(string value)
	{
		return TaskTypeLayerSource("base.yaml",
			"task_types: {worker: {disk_cleanup: {daily: " ~ value ~ "}}}\n");
	}

	foreach (time; ["''", "'00:00'", "'23:59'"])
		composeTaskTypeLayers([daily(time)]);
	foreach (time; ["'8:00'", "'24:00'", "'12:60'", "'12:00:00'", "' 12:00'"])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers([daily(time)]));
		assert(error !is null && error.msg == "base.yaml: invalid: base.yaml:1: task_types.worker.disk_cleanup.daily: "
			~ "must be empty or a local time in HH:MM format", error is null ? time : error.msg);
	}

	foreach (value; ["['12:00']", "{time: '12:00'}"])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers([daily(value)]));
		assert(error !is null && error.kind == ConfigErrorKind.invalid, value);
		assert(error.msg.canFind("disk_cleanup.daily"), error.msg);
	}
}

unittest // A later mapping cannot hide a conflicting scalar in an earlier layer.
{
	import std.exception : collectException;

	auto shipped = TaskTypeLayerSource("shipped.yaml",
		"task_types:\n  conversation:\n    creatable_tasks: {research: {}}\n  research: {}\n");
	auto user = TaskTypeLayerSource("user.yaml",
		"task_types:\n  conversation:\n    creatable_tasks: wrong\n");
	auto project = TaskTypeLayerSource("project.yaml",
		"task_types:\n  conversation:\n    creatable_tasks: {}\n");

	// Cover both conflict directions, including a scalar introduced at a new key.
	foreach (layers; [[shipped, user, project], [user, project]])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers(layers));
		assert(error !is null && error.kind == ConfigErrorKind.invalid);
		assert(error.path == user.path, error.msg);
		assert(error.msg.canFind("user.yaml:3: task_types.conversation.creatable_tasks"), error.msg);
	}
}

unittest // Null and empty mappings both preserve inherited task definitions.
{
	auto base = TaskTypeLayerSource("inherited.yaml",
		"task_types:\n  conversation:\n    read_only: true\n    creatable_tasks:\n"
		~ "      research: {}\n  research: {}\n");
	auto inherited = composeTaskTypeLayers([base]);
	auto conversation = inherited.types.byName("conversation");
	assert(conversation.read_only && conversation.creatable_tasks.length == 1);

	foreach (value; ["", " {}"])
	{
		auto overrideSource = TaskTypeLayerSource("override.yaml",
			"task_types:\n  conversation:" ~ value ~ "\n");
		assert(composeTaskTypeLayers([base, overrideSource]) == inherited);
	}
}

unittest // Null field overrides preserve inherited scalars and sequences.
{
	auto config = composeTaskTypeLayers([
		TaskTypeLayerSource("base.yaml",
			"task_types:\n  sample:\n    read_only: true\n    icon: base\n    output_type: [report]\n"),
		TaskTypeLayerSource("overlay.yaml",
			"task_types:\n  sample:\n    read_only: ~\n    icon: null\n    output_type:\n"),
	]);
	auto sample = config.types.byName("sample");
	assert(sample !is null);
	assert(sample.read_only);
	assert(sample.icon == "base");
	assert(sample.output_type == [OutputType.report]);
}

unittest // A mapping overlay fills in a null base definition.
{
	auto config = composeTaskTypeLayers([
		TaskTypeLayerSource("base.yaml", "task_types:\n  sample:\n"),
		TaskTypeLayerSource("overlay.yaml", "task_types:\n  sample:\n    icon: overlay\n"),
	]);
	auto sample = config.types.byName("sample");
	assert(sample !is null && sample.icon == "overlay");
}

unittest // Singleton offered_to parses scalar and list forms and validates listed type names.
{
	import std.exception : collectException;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "singleton-offered-to.yaml");

	// Valid list, scalar, and omitted forms.
	write(path,
		"task_types:\n  a: {}\n  b: {}\n  desk_role: {}\n"
		~ "singletons:\n"
		~ "  listed:\n    task_type: desk_role\n    prompt_template: p.md\n    title: Listed\n    offered_to: [a, b]\n"
		~ "  inter:\n    task_type: desk_role\n    prompt_template: p.md\n    title: Inter\n    offered_to: interactive\n"
		~ "  every:\n    task_type: desk_role\n    prompt_template: p.md\n    title: Every\n    offered_to: all\n"
		~ "  omitted:\n    task_type: desk_role\n    prompt_template: p.md\n    title: Omitted\n");
	auto config = loadTaskTypes(path);
	auto listed = config.singletons.byName("listed");
	assert(listed !is null && listed.offered_to.kind == SingletonAudience.Kind.types
		&& listed.offered_to.types == ["a", "b"]);
	assert(config.singletons.byName("inter").offered_to == SingletonAudience.interactive);
	assert(config.singletons.byName("every").offered_to == SingletonAudience.all);
	assert(config.singletons.byName("omitted").offered_to == SingletonAudience.interactive);

	// Invalid shapes, empty list, duplicate entries.
	foreach (offered; ["bogus", "{x: 1}", "[]", "[a, a]"])
	{
		write(path,
			"task_types:\n  a: {}\n  desk_role: {}\n"
			~ "singletons:\n  s:\n    task_type: desk_role\n    prompt_template: p.md\n"
			~ "    title: S\n    offered_to: " ~ offered ~ "\n");
		auto err = collectException!ConfigFileException(loadTaskTypes(path));
		assert(err !is null, offered);
		assert(err.msg.canFind(path ~ "(8:"), err.msg);
	}

	// Unknown type name in offered_to list.
	write(path,
		"task_types:\n  a: {}\n  desk_role: {}\n"
		~ "singletons:\n  s:\n    task_type: desk_role\n    prompt_template: p.md\n"
		~ "    title: S\n    offered_to: [a, ghost]\n");
	auto unknownErr = collectException!ConfigFileException(loadTaskTypes(path));
	assert(unknownErr !is null
		&& unknownErr.msg.canFind("singletons: 's' offered_to names unknown task type 'ghost'")
		&& unknownErr.msg.canFind(path ~ ":9"), unknownErr.msg);

	// Own task_type in offered_to list.
	write(path,
		"task_types:\n  a: {}\n  desk_role: {}\n"
		~ "singletons:\n  s:\n    task_type: desk_role\n    prompt_template: p.md\n"
		~ "    title: S\n    offered_to: [a, desk_role]\n");
	auto ownErr = collectException!ConfigFileException(loadTaskTypes(path));
	assert(ownErr !is null
		&& ownErr.msg.canFind("singletons: 's' offered_to lists its own task type 'desk_role'")
		&& ownErr.msg.canFind(path ~ ":9"), ownErr.msg);

	// Type disabled via enabled: false is rejected as unknown.
	write(path,
		"task_types:\n  a:\n    enabled: false\n  desk_role: {}\n"
		~ "singletons:\n  s:\n    task_type: desk_role\n    prompt_template: p.md\n"
		~ "    title: S\n    offered_to: [a]\n");
	auto disabledErr = collectException!ConfigFileException(loadTaskTypes(path));
	assert(disabledErr !is null
		&& disabledErr.msg.canFind("singletons: 's' offered_to names unknown task type 'a'"), disabledErr.msg);

	// Disabled singleton skips offered_to name validation.
	write(path,
		"task_types:\n  desk_role: {}\n"
		~ "singletons:\n  s:\n    task_type: \"\"\n    prompt_template: p.md\n"
		~ "    title: S\n    offered_to: [ghost]\n");
	auto disabledSingleton = loadTaskTypes(path);
	assert(disabledSingleton.singletons.length == 0);
}

unittest // Overlay offered_to replaces inherited scalar or list without concatenating.
{
	enum types = "task_types:\n  x: {}\n  y: {}\n  z: {}\n  desk_role: {}\n";
	auto makeLayer(string name, string offeredLine)
	{
		return TaskTypeLayerSource(name,
			types ~ "singletons:\n  s:\n    task_type: desk_role\n    prompt_template: p.md\n    title: S\n"
			~ offeredLine);
	}

	auto interToList = composeTaskTypeLayers([
		makeLayer("base.yaml", "    offered_to: interactive\n"),
		TaskTypeLayerSource("overlay.yaml", "singletons:\n  s:\n    offered_to: [x]\n"),
	]);
	assert(interToList.singletons.byName("s").offered_to == SingletonAudience(SingletonAudience.Kind.types, ["x"]));

	auto listToList = composeTaskTypeLayers([
		makeLayer("base.yaml", "    offered_to: [x, y]\n"),
		TaskTypeLayerSource("overlay.yaml", "singletons:\n  s:\n    offered_to: [z]\n"),
	]);
	assert(listToList.singletons.byName("s").offered_to == SingletonAudience(SingletonAudience.Kind.types, ["z"]));

	auto listToAll = composeTaskTypeLayers([
		makeLayer("base.yaml", "    offered_to: [x]\n"),
		TaskTypeLayerSource("overlay.yaml", "singletons:\n  s:\n    offered_to: all\n"),
	]);
	assert(listToAll.singletons.byName("s").offered_to == SingletonAudience.all);

	auto listToNull = composeTaskTypeLayers([
		makeLayer("base.yaml", "    offered_to: [x]\n"),
		TaskTypeLayerSource("overlay.yaml", "singletons:\n  s:\n    offered_to:\n"),
	]);
	assert(listToNull.singletons.byName("s").offered_to == SingletonAudience(SingletonAudience.Kind.types, ["x"]));
}

unittest // An absent layer is skipped while an existing dangling link is unreadable.
{
	import std.exception : collectException;
	import std.file : mkdir, rmdirRecurse, symlink, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto root = buildPath(scratch.path, "cydo-test-task-type-layer-read");
	mkdir(root);
	scope (exit) rmdirRecurse(root);
	auto base = buildPath(root, "base.yaml");
	auto missing = buildPath(root, "missing.yaml");
	auto dangling = buildPath(root, "dangling.yaml");
	write(base, "task_types:\n  sample: {}\n");
	assert(loadTaskTypes(base, missing).types.byName("sample") !is null);

	symlink(missing, dangling);
	auto error = collectException!ConfigFileException(loadTaskTypes(base, dangling));
	assert(error !is null && error.kind == ConfigErrorKind.unreadable && error.path == dangling);
}

unittest
{
	import std.exception : assertThrown, collectException;
	import std.file : remove, write;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "cydo-task-types-singleton-test.yaml");
	scope(exit) remove(path);
	enum types = "task_types:\n  lander:\n    model_class: large\n";
	enum singletonFields = "    prompt_template: p.md\n    title: Integrator\n";
	enum singleton = "singletons:\n  integrator:\n    task_type: lander\n" ~ singletonFields;

	write(path, types);
	auto config = loadTaskTypes(path);
	assert(config.singletons.length == 0);
	assert(config.entryPoints.byName("integrator") is null);

	write(path, types ~ singleton);
	config = loadTaskTypes(path);
	assert(config.singletons.length == 1);
	assert(config.singletons[0].name == "integrator");
	assert(config.singletons[0].title == "Integrator");
	auto ep = config.entryPoints.byName("integrator");
	assert(ep !is null);
	assert(ep.name == "integrator" && ep.resolvedType == "lander"
		&& ep.prompt_template == "p.md" && ep.system);
	assert(isInteractive(config.types, config.entryPoints, "lander"));

	write(path, types ~ "singletons:\n  integrator:\n    task_type: missing\n" ~ singletonFields);
	auto error = collectException(loadTaskTypes(path));
	assert(error !is null && error.msg == path ~ ": invalid: " ~ path
		~ ":6: singletons: 'integrator' has unknown task type 'missing'");

	enum collidingEntryPoint = "user_entry_points:\n  integrator:\n    task_type: lander\n"
		~ "    description: Lands\n";
	enum disabledSingleton = "singletons:\n  integrator:\n    task_type: \"\"\n" ~ singletonFields;
	foreach (declaration; [singleton, disabledSingleton])
	{
		write(path, types ~ collidingEntryPoint ~ declaration);
		error = collectException(loadTaskTypes(path));
		assert(error !is null && error.msg == path ~ ": invalid: " ~ path
			~ ":10: singletons: 'integrator' is already an entry point");
	}

	write(path, types ~ disabledSingleton);
	config = loadTaskTypes(path);
	assert(config.singletons.length == 0);
	assert(config.entryPoints.byName("integrator") is null);

	write(path, types ~ singleton ~ "  reviewer:\n    task_type: blank\n"
		~ "    prompt_template: review.md\n    title: Reviewer\n");
	config = loadTaskTypes(path);
	assert(config.singletons.length == 2);
	ep = config.entryPoints.byName("integrator");
	assert(ep !is null && ep.system);
	ep = config.entryPoints.byName("reviewer");
	assert(ep !is null && ep.system && ep.resolvedType == "blank" && ep.prompt_template == "review.md");

	write(path, types ~ "integrator:\n  task_type: lander\n  prompt_template: p.md\n");
	assertThrown(loadTaskTypes(path));
}

unittest
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto basePath = buildPath(scratch.path, "cydo-test-task-types-enabled.yaml");
	auto disabledPath = buildPath(scratch.path, "cydo-test-task-types-disabled.yaml");
	auto restoredPath = buildPath(scratch.path, "cydo-test-task-types-restored.yaml");
	enum base = q"YAML
task_types:
  parent:
    model_class: large
    creatable_tasks:
      worker:
        prompt_template: worker.md
      delegate:
        task_type: worker
        prompt_template: delegate.md
      backup:
        prompt_template: backup.md
    continuations:
      finish:
        task_type: worker
        prompt_template: finish.md
      fallback:
        task_type: backup
        prompt_template: fallback.md
    on_yield:
      task_type: worker
      prompt_template: yield.md
  worker:
    model_class: large
    agent_description: Original worker description
  backup:
    model_class: large
user_entry_points:
  worker:
    description: Start a worker
    prompt_template: worker.md
  start_worker:
    task_type: worker
    description: Start a worker by alias
    prompt_template: start-worker.md
  backup:
    description: Start a backup
    prompt_template: backup.md
YAML";
	write(basePath, base);
	scope(exit) remove(basePath);

	// An edge can be removed while its target and sibling edges stay available.
	write(disabledPath, "task_types:\n  parent:\n    creatable_tasks:\n      delegate:\n        enabled: false\n");
	scope(exit) remove(disabledPath);
	auto config = loadTaskTypes(basePath, disabledPath);
	auto parent = config.types.byName("parent");
	assert(parent.creatable_tasks.map!(edge => edge.name).array == ["worker", "backup"],
		parent.creatable_tasks.to!string);
	assert(config.types.byName("worker") !is null);

	write(disabledPath, "task_types:\n  parent:\n    continuations:\n      finish:\n        enabled: false\n");
	auto expected = loadTaskTypes(basePath);
	expected.types.byName("parent").continuations.remove("finish");
	assert(loadTaskTypes(basePath, disabledPath) == expected);

	write(disabledPath, "task_types:\n  parent:\n    on_yield:\n      enabled: false\n");
	expected = loadTaskTypes(basePath);
	expected.types.byName("parent").on_yield = ContinuationDef.init;
	assert(loadTaskTypes(basePath, disabledPath) == expected);

	write(disabledPath, "user_entry_points:\n  start_worker:\n    enabled: false\n");
	expected = loadTaskTypes(basePath);
	expected.entryPoints = expected.entryPoints.filter!(ep => ep.name != "start_worker").array;
	assert(loadTaskTypes(basePath, disabledPath) == expected);

	// A disabled type removes all routes to it, including aliases.
	write(disabledPath, "task_types:\n  worker:\n    enabled: false\n");
	config = loadTaskTypes(basePath, disabledPath);
	parent = config.types.byName("parent");
	assert(config.types.byName("worker") is null);
	assert(parent.creatable_tasks.map!(edge => edge.name ~ " -> " ~ edge.resolvedType).array
		== ["backup -> backup"], parent.creatable_tasks.to!string);
	assert("finish" !in parent.continuations);
	assert(parent.continuations["fallback"].task_type == "backup");
	assert(parent.on_yield.task_type.length == 0);
	assert(config.entryPoints.byName("worker") is null);
	assert(config.entryPoints.byName("start_worker") is null);
	assert(config.entryPoints.byName("backup") !is null);
	auto guidance = formatGeneratedTaskGuidance(config.types, "parent");
	assert(guidance.canFind("### Task `backup`"), guidance);
	assert(guidance.canFind("### Handoff `fallback`"), guidance);
	assert(!guidance.canFind("`worker`") && !guidance.canFind("`delegate`")
		&& !guidance.canFind("`finish`"), guidance);

	// Re-enabling in a later file keeps the original fields and routes.
	write(restoredPath, "task_types:\n  worker:\n    enabled: true\n");
	scope(exit) remove(restoredPath);
	config = loadTaskTypes(basePath, disabledPath, restoredPath);
	parent = config.types.byName("parent");
	assert(config.types.byName("worker").agent_description == "Original worker description");
	assert(parent.creatable_tasks.byName("worker").prompt_template == "worker.md");
	assert(parent.creatable_tasks.byName("delegate").prompt_template == "delegate.md");
	assert(parent.continuations["finish"].prompt_template == "finish.md");
	assert(parent.on_yield.task_type == "worker" && parent.on_yield.prompt_template == "yield.md");
	assert(config.entryPoints.byName("worker").prompt_template == "worker.md");
	assert(config.entryPoints.byName("start_worker").prompt_template == "start-worker.md");
}

unittest
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "cydo-test-task-types-unknown-target.yaml");
	write(path, "task_types:\n  parent:\n    model_class: large\n    creatable_tasks:\n"
		~ "      delegate:\n        task_type: missing\n        prompt_template: delegate.md\n");
	scope(exit) remove(path);
	auto config = loadTaskTypes(path);
	auto errors = validateTaskTypes(config.types, config.entryPoints, config.singletons, &isKnownTestAgent);
	assert(errors.canFind("parent: creatable_tasks 'delegate' references unknown type 'missing'"),
		errors.to!string);
}

unittest
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto basePath = buildPath(scratch.path, "cydo-test-creatable-entry-points.yaml");
	auto overlayPath = buildPath(scratch.path, "cydo-test-creatable-entry-points-overlay.yaml");
	write(basePath, q"YAML
task_types:
  caller:
    creatable_entry_points:
      a:
      b: {description: X, default: true}
      disabled_edge: {enabled: false}
  worker: {}
user_entry_points:
  a: {task_type: worker, description: Start A, prompt_template: worker.md}
  b: {task_type: worker, description: Start B, prompt_template: worker.md}
  disabled_edge: {task_type: worker, description: Start disabled edge target, prompt_template: worker.md}
YAML");
	scope(exit) remove(basePath);
	auto config = loadTaskTypes(basePath);
	assert(config.types.byName("caller").creatable_entry_points.map!(edge => edge.name).array == ["a", "b"]);
	assert(!config.types.byName("caller").creatable_entry_points.byName("a").default_);
	assert(config.types.byName("caller").creatable_entry_points.byName("b").default_);
	assert(config.entryPoints.byName("disabled_edge") !is null);
	assert(formatCompactCreatableEntryPointToolSummary(config.types, config.entryPoints, "caller")
		== "- a: Start A\n- b (default): X");

	string[] validationErrors()
	{
		return validateTaskTypes(config.types, config.entryPoints, config.singletons, &isKnownTestAgent);
	}

	write(overlayPath, "task_types:\n  caller:\n    creatable_entry_points:\n      a: {default: true}\n");
	scope(exit) remove(overlayPath);
	config = loadTaskTypes(basePath, overlayPath);
	auto errors = validationErrors();
	assert(errors == ["caller: multiple default creatable_entry_points: a, b"], errors.to!string);

	write(overlayPath, "task_types:\n  caller:\n    creatable_entry_points:\n      b: {enabled: false}\n");
	config = loadTaskTypes(basePath, overlayPath);
	assert(config.types.byName("caller").creatable_entry_points.map!(edge => edge.name).array == ["a"]);
	assert(!config.types.byName("caller").creatable_entry_points.byName("a").default_);
	assert(config.entryPoints.byName("b") !is null);
	errors = validationErrors();
	assert(errors.length == 0, errors.to!string);

	write(overlayPath, "task_types:\n  caller:\n    creatable_entry_points:\n"
		~ "      a: {default: true}\n      b: {default: false}\n");
	config = loadTaskTypes(basePath, overlayPath);
	assert(config.types.byName("caller").creatable_entry_points.byName("a").default_);
	assert(!config.types.byName("caller").creatable_entry_points.byName("b").default_);
	errors = validationErrors();
	assert(errors.length == 0, errors.to!string);

	write(overlayPath, "user_entry_points:\n  a: {enabled: false}\n");
	config = loadTaskTypes(basePath, overlayPath);
	assert(config.types.byName("caller").creatable_entry_points.map!(edge => edge.name).array == ["b"]);

	write(overlayPath, "task_types:\n  worker: {enabled: false}\n");
	config = loadTaskTypes(basePath, overlayPath);
	assert(config.types.byName("caller").creatable_entry_points.length == 0);
}

unittest
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "cydo-test-creatable-entry-points-validation.yaml");
	write(path, q"YAML
task_types:
  caller:
    creatable_entry_points:
      missing: {}
      background: {}
      internal: {}
  worker: {}
user_entry_points:
  internal: {task_type: worker, description: Internal entry point, system: true, prompt_template: internal.md}
singletons:
  background:
    task_type: worker
    prompt_template: background.md
    title: Background
    description: Background task
YAML");
	scope(exit) remove(path);
	auto config = loadTaskTypes(path);
	auto errors = validateTaskTypes(config.types, config.entryPoints, config.singletons, name => [name]);
	assert(errors == [
		"caller: creatable_entry_points 'missing' references unknown entry point",
		"caller: creatable_entry_points 'background' targets system entry point",
		"caller: creatable_entry_points 'internal' targets system entry point",
	], errors.to!string);
}

unittest
{
	import std.exception : assertThrown;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "cydo-test-task-types-malformed-target.yaml");
	scope (exit) remove(path);
	enum types = "task_types:\n  worker:\n    enabled: false\n";
	enum invalidTarget = "task_type: {'=': worker}\n";
	foreach (routes; [
		"  parent:\n    creatable_tasks:\n      delegate:\n        " ~ invalidTarget,
		"  parent:\n    continuations:\n      finish:\n        " ~ invalidTarget,
		"  parent:\n    on_yield:\n      " ~ invalidTarget,
		"user_entry_points:\n  start_worker:\n    description: Start worker\n    " ~ invalidTarget,
		"  parent:\n    creatable_tasks:\n      worker: []\n",
		"  parent:\n    creatable_entry_points:\n      start_worker:\n        bogus: 1\n",
		"  parent:\n    continuations:\n      worker: []\n",
		"  parent:\n    on_yield: []\n",
		"user_entry_points:\n  worker: []\n",
		"user_entry_points:\n  worker:\n",
		"  parent:\n    creatable_tasks: []\n",
		"  parent:\n    continuations: []\n",
		"user_entry_points: []\n",
		// Configy still rejects unknown keys and a non-boolean `enabled` in a disabled struct.
		"  backup:\n    agent_descripton: Backup\n    enabled: false\n",
		"  parent:\n    creatable_tasks:\n      delegate:\n        bogus: 1\n        enabled: false\n",
		"  parent:\n    continuations:\n      finish:\n        bogus: 1\n        enabled: false\n",
		"  parent:\n    on_yield:\n      bogus: 1\n      enabled: false\n",
		"user_entry_points:\n  start_worker:\n    bogus: 1\n    enabled: false\n",
		"  backup:\n    enabled: \"false\"\n",
		"  backup:\n    enabled: {'=': false}\n",
		// An enabled route to a disabled type is still validated in full.
		"  parent:\n    creatable_tasks:\n      worker:\n        worktree: []\n",
		"  parent:\n    creatable_tasks:\n      delegate:\n        task_type: worker\n        worktree: []\n",
		"  parent:\n    creatable_tasks:\n      delegate:\n        task_type: worker\n        bogus: 1\n",
		"  parent:\n    continuations:\n      finish:\n        task_type: worker\n        keep_context: []\n",
		"  parent:\n    on_yield:\n      task_type: worker\n      worktree: []\n",
		"user_entry_points:\n  start_worker:\n    task_type: worker\n",
		"user_entry_points:\n  start_worker:\n    task_type: worker\n    description: []\n",
		"user_entry_points:\n  worker:\n    prompt_template: worker.md\n",
	])
	{
		write(path, types ~ routes);
		assertThrown!ConfigFileException(loadTaskTypes(path), routes);
	}

	write(path, types ~ "  backup: {}\n  parent:\n    creatable_tasks:\n      worker:\n      backup:\n");
	auto config = loadTaskTypes(path);
	auto creatable = config.types.byName("parent").creatable_tasks;
	assert(creatable.length == 1 && creatable[0].resolvedType == "backup");

	// Configy skips the other fields of a disabled struct, so they may be invalid or missing.
	write(path, "task_types:\n  worker:\n    max_turns: many\n    creatable_tasks: []\n    enabled: false\n"
		~ "  parent:\n    continuations:\n      finish:\n        enabled: false\n"
		~ "user_entry_points:\n  start_worker:\n    enabled: false\n");
	config = loadTaskTypes(path);
	assert(config.types.byName("worker") is null);
	assert(config.types.byName("parent").continuations.length == 0);
	assert(config.entryPoints.byName("start_worker") is null);

	// Quoted numeric names can still target a disabled task type.
	write(path, "task_types:\n  \"42\":\n    enabled: false\n  parent:\n    creatable_tasks:\n"
		~ "      delegate:\n        task_type: \"42\"\n    continuations:\n      finish:\n        task_type: \"42\"\n"
		~ "    on_yield:\n      task_type: \"42\"\nuser_entry_points:\n  start:\n    task_type: \"42\"\n"
		~ "    description: Start\n");
	config = loadTaskTypes(path);
	auto parent = config.types.byName("parent");
	assert(config.types.byName("42") is null);
	assert(parent.creatable_tasks.length == 0 && parent.continuations.length == 0);
	assert(parent.on_yield == ContinuationDef.init);
	assert(config.entryPoints.byName("start") is null);
}

unittest // Removed legacy steward keys are rejected as unknown with source locations.
{
	import std.exception : collectException;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "removed-legacy-keys.yaml");

	foreach (key, yaml; [
		"requires_approval": "task_types:\n  worker: {}\n  parent:\n    continuations:\n      finish:\n        task_type: worker\n        requires_approval: true\n",
		"steward": "task_types:\n  worker:\n    steward: true\n",
		"steward_domain": "task_types:\n  worker:\n    steward_domain: quality\n",
		"knowledge_base": "task_types:\n  worker:\n    knowledge_base: .cydo/kb/\n",
		"serial": "task_types:\n  worker:\n    serial: true\n",
		"prompt_template": "task_types:\n  worker:\n    prompt_template: prompts/blank.md\n",
	])
	{
		write(path, yaml);
		auto err = collectException!ConfigFileException(loadTaskTypes(path));
		assert(err !is null, yaml);
		assert(err.msg.canFind(path) && err.msg.canFind(key), err.msg);
	}
}

unittest // Every creatable, handoff, and non-keep-context yield edge requires prompt_template.
{
	TaskTypeDef worker;
	worker.name = "worker";

	TaskTypeDef parent;
	parent.name = "parent";
	parent.creatable_tasks = [CreatableTaskDef("work", "worker")];
	parent.continuations = ["handoff": ContinuationDef("worker", false)];
	parent.on_yield = ContinuationDef("worker", false);

	auto errors = validateTaskTypes([parent, worker], [], [], (string name) => [name]);
	assert(errors.canFind("parent: creatable_tasks 'work' has no prompt_template"), errors.join("\n"));
	assert(errors.canFind("parent: continuation 'handoff' has no prompt_template"), errors.join("\n"));
	assert(errors.canFind("parent: on_yield has no prompt_template"), errors.join("\n"));
}

unittest
{
	import std.exception : collectException;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.typecons : tuple;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "cydo-test-task-types-required-targets.yaml");
	scope(exit) remove(path);
	foreach (test; [
		tuple("task_types:\n  blank:\n    model_class: large\n    enabled: false\n",
			4, "The blank task type cannot be disabled"),
		tuple("task_types:\n  blank:\n    model_class: large\nuser_entry_points:\n"
			~ "  blank:\n    description: Blank session\n    enabled: false\n",
			7, "The blank entry point cannot be disabled"),
		tuple("task_types:\n  lander:\n    model_class: large\n    enabled: false\n"
			~ "singletons:\n  integrator:\n    task_type: lander\n    prompt_template: p.md\n    title: Integrator\n",
			7, "singletons: 'integrator' has unknown task type 'lander'"),
	])
	{
		write(path, test[0]);
		auto error = collectException(loadTaskTypes(path));
		assert(error !is null, test[2]);
		assert(error.msg == format("%s: invalid: %s:%s: %s", path, path, test[1], test[2]), error.msg);
	}
}

private string atYamlNode(Node node, string reason)
{
	auto mark = node.startMark;
	if (mark.name == "<unknown>")
		return reason;
	return format("%s:%s: %s", mark.name, mark.line + 1, reason);
}

/// Configy parses only the `enabled` field of a disabled struct, so a disabled
/// `@Key` entry has an empty name. Configy decodes a keyed mapping into an
/// array in mapping order, so restore each name from the key at its index.
private void restoreDisabledNames(E)(E[] entries, Node mapping)
{
	auto pairs = mapping.get!(Node.Pair[]);
	assert(pairs.length == entries.length);
	foreach (i, ref entry; entries)
	{
		auto key = pairs[i].key.as!string;
		if (entry.enabled)
			assert(entry.name == key);
		else
			entry.name = key;
	}
}

/// Check values as written, before defaults expand. A bad value comes from a
/// scalar in `owner`, which keeps its mark when its parent mappings merge.
private void checkDiskCleanup(const DiskCleanupConfig config, lazy Node owner, string path)
{
	void check(bool valid, string field, string reason)
	{
		enforce(valid, atYamlNode(owner["disk_cleanup"][field],
			path ~ ".disk_cleanup." ~ field ~ ": " ~ reason));
	}
	check(config.threshold_bytes > 0, "threshold_bytes", "must be positive");
	check(validDailyDiskCleanupTime(config.daily), "daily", "must be empty or a local time in HH:MM format");
}

/// Report bad defaults at the block, before every type inherits them.
private void checkTaskTypeDefaults(const TaskTypeDefaults defaults, Node root, Platform platform)
{
	checkDiskCleanup(defaults.disk_cleanup, root["task_type_defaults"], "task_type_defaults");
	if (defaults.allow_wait_until.set && defaults.allow_wait_until.value)
		requireFeature(Feature.terminal, "task_type_defaults.allow_wait_until (WaitUntil)", platform);
	try
		foreach (interactive; [false, true])
			foreach (singleton; [false, true])
				evaluateStatusFile(defaults.status_file, "task_type_defaults", "blank", interactive, singleton);
	catch (Exception e)
		throw new Exception(atYamlNode(root["task_type_defaults"]["status_file"], e.msg));
}

/// Copy `root` with the defaults merged under each enabled type. `types` is the
/// binding of `root["task_types"]`, in mapping order. A disabled type's other
/// fields are not validated, so they may not be mergeable.
private Node expandTaskTypeDefaults(Node root, const TaskTypeDef[] types)
{
	auto defaults = root["task_type_defaults"];
	// Node.Pair[] is a reference into the caller's node.
	auto rootPairs = root.get!(Node.Pair[]).dup;
	foreach (ref rootPair; rootPairs)
	{
		if (rootPair.key.as!string != "task_types")
			continue;
		auto typePairs = rootPair.value.get!(Node.Pair[]).dup;
		assert(typePairs.length == types.length);
		foreach (i, ref pair; typePairs)
			if (types[i].enabled)
				pair.value = deepMerge(defaults, pair.value, "task_types." ~ pair.key.as!string);
		rootPair.value = Node(typePairs);
	}
	return Node(rootPairs);
}

/// Remove disabled definitions and every route that targets a disabled type.
/// Runs on the Configy result, so every node has already been validated.
private void removeDisabled(ref TaskTypesFile file, Node root)
{
	restoreDisabledNames(file.task_types, root["task_types"]);
	if (file.user_entry_points.length)
		restoreDisabledNames(file.user_entry_points, root["user_entry_points"]);

	bool[string] disabledTypes;
	foreach (ref type; file.task_types)
		if (!type.enabled)
		{
			enforce(type.name != "blank", atYamlNode(root["task_types"]["blank"]["enabled"],
				"The blank task type cannot be disabled"));
			disabledTypes[type.name] = true;
		}
	bool available(string target)
	{
		return (target in disabledTypes) is null;
	}

	bool[string] removedEntryPoints;
	foreach (ref entryPoint; file.user_entry_points)
	{
		enforce(entryPoint.enabled || entryPoint.name != "blank",
			atYamlNode(root["user_entry_points"]["blank"]["enabled"], "The blank entry point cannot be disabled"));
		if (!entryPoint.enabled || !available(entryPoint.resolvedType))
			removedEntryPoints[entryPoint.name] = true;
	}
	file.user_entry_points = file.user_entry_points
		.filter!(entryPoint => (entryPoint.name in removedEntryPoints) is null).array;

	file.task_types = file.task_types.filter!(type => type.enabled).array;
	foreach (ref type; file.task_types)
	{
		type.creatable_tasks = type.creatable_tasks
			.filter!(edge => edge.enabled && available(edge.resolvedType)).array;
		type.creatable_entry_points = type.creatable_entry_points
			.filter!(edge => edge.enabled && (edge.name in removedEntryPoints) is null).array;
		foreach (name, continuation; type.continuations.dup)
			if (!continuation.enabled || !available(continuation.task_type))
				type.continuations.remove(name);
		if (!type.on_yield.enabled || !available(type.on_yield.task_type))
			type.on_yield = ContinuationDef.init;
	}
}

unittest // Preserve the text of a task-type entry point description.
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "cydo-test-task-type-description.yaml");
	write(path, "task_types:\n  example:\n    model_class: large\n"
		~ "user_entry_points:\n  example:\n    task_type: example\n    description: no\n");
	scope(exit) remove(path);

	auto config = loadTaskTypes(path);
	auto entryPoint = config.entryPoints.byName("example");
	assert(entryPoint !is null);
	assert(entryPoint.description == "no", entryPoint.description);
}

/// Merge mappings recursively and preserve inherited values under null overlays.
/// Reject shape conflicts before another layer can hide them.
private Node deepMerge(Node base, Node overlay, string keyPath = "")
{
	enum nullTag = "tag:yaml.org,2002:null";
	if (overlay.tag == nullTag)
		return base;
	auto baseMapping = base.nodeID == NodeID.mapping;
	auto overlayMapping = overlay.nodeID == NodeID.mapping;
	if (!baseMapping && !overlayMapping || base.tag == nullTag)
		return overlay;
	if (baseMapping != overlayMapping)
	{
		auto value = baseMapping ? overlay : base;
		throw new ConfigFileException(ConfigErrorKind.invalid, value.startMark.name,
			atYamlNode(value, keyPath ~ ": expected a mapping"));
	}

	auto basePairs = base.get!(Node.Pair[]).dup;
	outer: foreach (ref oPair; overlay.get!(Node.Pair[]))
	{
		foreach (ref bPair; basePairs)
		{
			if (bPair.key == oPair.key)
			{
				auto key = oPair.key.nodeID == NodeID.scalar ? oPair.key.as!string : "<non-scalar key>";
				auto childPath = keyPath.length ? keyPath ~ "." ~ key : key;
				bPair.value = deepMerge(bPair.value, oPair.value, childPath);
				continue outer;
			}
		}
		basePairs ~= oPair;
	}
	return Node(basePairs);
}

// ---------------------------------------------------------------------------
// Agent resolution
// ---------------------------------------------------------------------------

/// Render an `agent:` expression against the task creation context.
/// Returns empty string when the substitution produces nothing — caller decides
/// how to surface that.
string resolveAgent(DjinjaTemplate expr, string parentAgentType, string workspace = "")
{
	if (expr.empty)
		expr = DjinjaTemplate(defaultAgentExpr);
	return expr.render([
		"parent_agent_type": parentAgentType,
		"workspace": workspace,
	]).strip;
}

/// Render a `model_class:` expression after the task's agent has been resolved.
string resolveModelClass(DjinjaTemplate expr, string workspace, string agent)
{
	auto model = expr.render(["workspace": workspace, "agent": agent]);
	if (auto error = modelSelectionWhitespaceError("model", model))
		throw new Exception(error);
	return model;
}

string resolveModelClass(const(TaskTypeDef)* def, string workspace, string agent)
{
	return def is null ? "" : resolveModelClass(def.model_class, workspace, agent);
}

// ---------------------------------------------------------------------------
// Validator
// ---------------------------------------------------------------------------

string[] validateTaskTypes(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints,
	const(SingletonDef)[] singletons, const(string)[] delegate(string) agentLeaves,
	string[] typesDirs = null, Platform platform = currentPlatform)
{
	import cydo.foundation.system.framing : validateTemplateSource;

	string[] errors;
	foreach (ref singleton; singletons)
	{
		if (singleton.steward_domain.length > 0 && !singleton.isSteward)
			errors ~= "singleton '" ~ singleton.name ~ "' has blank steward_domain";
		else if (!singleton.isSteward && singleton.description.strip.length == 0)
			errors ~= "singleton '" ~ singleton.name ~ "' has no description";
	}


	/// Check that a prompt_template file exists on disk and has no adjacent placeholders.
	void checkTemplateFile(string context, string tmpl)
	{
		if (tmpl.length == 0 || typesDirs.length == 0)
			return;
		string templateText;
		try
			templateText = promptTemplateSource(typesDirs, tmpl);
		catch (ConfigFileException e)
		{
			errors ~= format("%s: prompt_template '%s': %s", context, tmpl, e.msg);
			return;
		}
		if (templateText is null)
			errors ~= format("%s: prompt_template '%s' not found", context, tmpl);
		else if (auto err = validateTemplateSource(templateText))
			errors ~= format("%s: prompt_template '%s': %s", context, tmpl, err);
	}

	/// Validate a single ContinuationDef, returning any errors found.
	string[] validateContinuationDef(string context, ref const ContinuationDef cont)
	{
		string[] errs;
		if (types.byName(cont.task_type) is null)
			errs ~= format("%s: references unknown type '%s'", context, cont.task_type);
		if (cont.keep_context && cont.worktree != WorktreeMode.inherit)
			errs ~= format("%s: has keep_context and worktree: %s — keep_context requires worktree: inherit",
				context, cont.worktree);
		if (cont.keep_context && cont.prompt_template.length == 0)
			errs ~= format("%s: has keep_context but no prompt_template"
				~ " — mode switches need an entry prompt", context);
		checkTemplateFile(context, cont.prompt_template);
		return errs;
	}

	auto interactiveTypes = interactiveTypeSet(types, entryPoints);
	foreach (ref def; types)
	{
		if (!def.model_class.dynamic())
			if (auto error = modelSelectionWhitespaceError("model", def.model_class.source()))
				errors ~= format("%s: model_class: %s", def.name, error);
		try
			evaluateUnsandboxedCommandExecution(def.unsandboxed_command_execution,
				format("task type '%s'", def.name), def.name, (def.name in interactiveTypes) !is null);
		catch (Exception e)
			errors ~= e.msg;

		checkTemplateFile(def.name, def.system_prompt_template);

		// Check creatable_tasks references
		foreach (ref edge; def.creatable_tasks)
		{
			if (types.byName(edge.resolvedType) is null)
				errors ~= format("%s: creatable_tasks '%s' references unknown type '%s'",
					def.name, edge.name, edge.resolvedType);
			checkTemplateFile(format("%s: creatable_tasks '%s'", def.name, edge.name), edge.prompt_template);
		}

		foreach (ref edge; def.creatable_entry_points)
		{
			auto target = entryPoints.byName(edge.name);
			if (target is null)
				errors ~= format("%s: creatable_entry_points '%s' references unknown entry point",
					def.name, edge.name);
			else if (target.system)
				errors ~= format("%s: creatable_entry_points '%s' targets system entry point",
					def.name, edge.name);
		}

		auto defaults = def.creatable_entry_points.filter!(edge => edge.default_).map!(edge => edge.name).array;
		if (defaults.length > 1)
			errors ~= format("%s: multiple default creatable_entry_points: %s", def.name, defaults.join(", "));

		// Check continuation references
		foreach (cname, ref cont; def.continuations)
			errors ~= validateContinuationDef(
				format("%s: continuation '%s'", def.name, cname), cont);

		// Check on_yield
		if (def.on_yield.task_type.length > 0)
			errors ~= validateContinuationDef(format("%s: on_yield", def.name), def.on_yield);

		// output_type is validated by D enum deserialization — unknown values cause parse errors

		if (def.allow_native_subagents && def.creatable_tasks.length > 0)
			errors ~= format("%s: allow_native_subagents and creatable_tasks are mutually exclusive", def.name);
	}

	// Worktree/commit reachability: for each type that declares worktree or
	// commit output, verify it is never reachable from a user-visible type
	// via a path where no edge along the way has worktree: true.
	// Types can inherit a worktree from their parent (via keep_context or
	// continuation edges), so we track the has_worktree state along each path.
	{
		// BFS state encoded as "typeName|0" (no worktree) or "typeName|1" (has worktree).
		// Predecessor info: how did we reach this state?
		struct Pred { string fromKey; string edgeLabel; }
		Pred[string] visited;
		string[] queue;

		void enqueue(string toType, bool toWt, string fromKey, string edgeLabel)
		{
			auto k = toType ~ "|" ~ (toWt ? "1" : "0");
			if (k !in visited)
			{
				visited[k] = Pred(fromKey, edgeLabel);
				queue ~= k;
			}
		}

		// Seed from all entry point types with hasWorktree from the entry point config.
		foreach (ref ep; entryPoints)
			enqueue(ep.resolvedType, ep.worktree != WorktreeMode.inherit, "", "");

		while (queue.length > 0)
		{
			auto curKey = queue[0];
			queue = queue[1 .. $];
			auto sep = curKey.length - 2; // "|0" or "|1" at end
			auto curType = curKey[0 .. sep];
			auto curWt = curKey[sep + 1] == '1';

			auto def = types.byName(curType);
			if (def is null)
				continue;

			foreach (ref edge; def.creatable_tasks)
				enqueue(edge.resolvedType, curWt || edge.worktree != WorktreeMode.inherit, curKey,
					format("creatable '%s'", edge.name));

			foreach (cname, ref cont; def.continuations)
				enqueue(cont.task_type, curWt || cont.worktree != WorktreeMode.inherit, curKey,
					format("continuation '%s'", cname));

			if (def.on_yield.task_type.length > 0)
				enqueue(def.on_yield.task_type, curWt || def.on_yield.worktree != WorktreeMode.inherit,
					curKey, "on_yield");
		}

		// Report types with worktree/commit output that can be reached without a worktree.
		foreach (ref def; types)
		{
			bool needsWorktree = def.output_type.canFind(OutputType.commit)
				|| def.output_type.canFind(OutputType.worktree);
			if (!needsWorktree)
				continue;

			auto badKey = def.name ~ "|0";
			if (badKey !in visited)
				continue;

			// Reconstruct path for the error message.
			string[] parts;
			auto k = badKey;
			while (k.length > 0)
			{
				auto pi = k in visited;
				if (pi is null)
					break;
				auto tn = k[0 .. k.length - 2];
				if (pi.fromKey.length == 0)
				{
					parts ~= tn;
					break;
				}
				parts ~= tn ~ " (via " ~ pi.edgeLabel ~ ")";
				k = pi.fromKey;
			}
			parts.reverse();
			errors ~= format("type '%s' declares worktree/commit output but is reachable "
				~ "without a worktree: %s", def.name, parts.join(" → "));
		}
	}

	// Interactive types must have empty output_type (they produce no structured output)
	{
		foreach (ref def; types)
		{
			if (def.name in interactiveTypes && def.output_type.length > 0)
				errors ~= format("%s: interactive type should have output_type: [] but has [%s]",
					def.name, def.output_type.map!(o => cast(string) o).join(", "));
		}
	}

	// Interactive session integrity: types reachable from entry point types
	// via keep_context must not have !keep_context continuations,
	// because a Handoff would complete the interactive task and orphan
	// the user's session.
	{

		// Check that interactive types only have keep_context continuations
		foreach (ref def; types)
		{
			if (def.name !in interactiveTypes)
				continue;
			foreach (cname, ref cont; def.continuations)
			{
				if (!cont.keep_context)
					errors ~= format("%s: continuation '%s' is !keep_context but '%s' is "
						~ "reachable from an entry point type via keep_context — "
						~ "Handoff would orphan the interactive session",
						def.name, cname, def.name);
			}
			if (def.on_yield.task_type.length > 0)
				errors ~= format("%s: on_yield is not allowed on interactive types "
					~ "(reachable from entry point via keep_context)", def.name);
		}
	}

	// Prompt template invariant:
	// - Entry points MUST have description and prompt_template
	// - Every creatable, handoff, and non-keep-context yield edge MUST carry prompt_template
	{
		// Validate entry points
		foreach (ref ep; entryPoints)
		{
			if (!ep.system && ep.description.length == 0)
				errors ~= format("entry_point '%s': missing required description", ep.name);
			if (ep.prompt_template.length == 0)
				errors ~= format("entry_point '%s': missing required prompt_template", ep.name);
			if (types.byName(ep.resolvedType) is null)
				errors ~= format("entry_point '%s': references unknown type '%s'", ep.name, ep.resolvedType);
			checkTemplateFile(format("entry_point '%s'", ep.name), ep.prompt_template);
		}

		// Every creatable, handoff, and non-keep-context yield edge must carry prompt_template
		foreach (ref def; types)
		{
			foreach (ref edge; def.creatable_tasks)
			{
				if (types.byName(edge.resolvedType) !is null && edge.prompt_template.length == 0)
					errors ~= format("%s: creatable_tasks '%s' has no prompt_template", def.name, edge.name);
			}

			foreach (cname, ref cont; def.continuations)
			{
				if (cont.keep_context)
					continue;
				if (types.byName(cont.task_type) !is null && cont.prompt_template.length == 0)
					errors ~= format("%s: continuation '%s' has no prompt_template", def.name, cname);
			}

			// on_yield is also a continuation edge
			if (def.on_yield.task_type.length > 0 && !def.on_yield.keep_context)
			{
				if (types.byName(def.on_yield.task_type) !is null && def.on_yield.prompt_template.length == 0)
					errors ~= format("%s: on_yield has no prompt_template", def.name);
			}
		}
	}

	// Check for pure-continuation cycles (A→B→A with no modal break)
	foreach (ref def; types)
	{
		foreach (cname, ref cont; def.continuations)
		{
			if (auto cycle = detectCycle(types, cont.task_type, [def.name]))
				errors ~= format("%s: continuation '%s' creates cycle: %s",
					def.name, cname, cycle);
		}
	}

	// Check on_yield edges for cycles
	foreach (ref def; types)
	{
		if (def.on_yield.task_type.length > 0)
		{
			if (auto cycle = detectCycle(types, def.on_yield.task_type, [def.name]))
				errors ~= format("%s: on_yield creates cycle: %s", def.name, cycle);
		}
	}

	// Agent checks -------------------------------------------------------

	string unknownAgent(string name, lazy string source, lazy string fallback)
	{
		try
			requireDriverSupport(name, source, platform);
		catch (Exception e)
			return e.msg;
		return fallback;
	}

	// 1. Literal-agent check: hardcoded values (no '{{') must name a configured agent.
	foreach (ref def; types)
	{
		if (def.allowed_agents.set)
		{
			auto allowed = def.allowed_agents.value;
			if (allowed.length == 0)
				errors ~= def.name ~ ": allowed_agents must list at least one agent; omit it to allow all";
			foreach (name; allowed)
				if (agentLeaves(name) is null)
					errors ~= unknownAgent(name, format!"task_types['%s'].allowed_agents (%s)"(def.name, name),
						format("%s.allowed_agents: '%s' is not a configured agent", def.name, name));
			if (allowed.length && !def.agent.dynamic && !allowed.canFind(def.agent.source))
				errors ~= format("%s: agent '%s' is not in allowed_agents [%s]", def.name,
					def.agent.source, allowed.join(", "));
		}
		if (!def.agent.dynamic && agentLeaves(def.agent.source) is null)
			errors ~= unknownAgent(def.agent.source,
				format!"task_types['%s'].agent (%s)"(def.name, def.agent.source),
				format("%s: agent '%s' is not a configured agent", def.name, def.agent.source));
	}

	return errors ~ validateKeepContextAgentClusters(types, agentLeaves).values
		.map!(conflict => conflict.message).array;
}

package(cydo) struct KeepContextAgentConflict
{
	string message;
	string[] literals;
}

package(cydo) KeepContextAgentConflict[string] validateKeepContextAgentClusters(const(TaskTypeDef)[] types,
	const(string)[] delegate(string) agentLeaves)
{
	KeepContextAgentConflict[string] errors;
	// Hardcoded agents within a keep_context cluster must have the same members.
	string[string] ufParent;
	foreach (ref t; types)
		ufParent[t.name] = t.name;

	string ufFind(string x)
	{
		string root = x;
		while (ufParent[root] != root)
			root = ufParent[root];
		// path compression
		string cur = x;
		while (cur != root)
		{
			auto next = ufParent[cur];
			ufParent[cur] = root;
			cur = next;
		}
		return root;
	}

	void ufUnite(string a, string b)
	{
		auto ra = ufFind(a), rb = ufFind(b);
		if (ra != rb)
			ufParent[ra] = rb;
	}

	foreach (ref t; types)
	{
		foreach (_, ref cont; t.continuations)
			if (cont.keep_context && types.byName(cont.task_type) !is null)
				ufUnite(t.name, cont.task_type);
		if (t.on_yield.task_type.length > 0 && t.on_yield.keep_context
			&& types.byName(t.on_yield.task_type) !is null)
			ufUnite(t.name, t.on_yield.task_type);
	}

	// Group types by cluster root
	string[][string] clusterMembers;
	foreach (ref t; types)
		clusterMembers[ufFind(t.name)] ~= t.name;

	foreach (root, ref members; clusterMembers)
	{
		if (members.length < 2)
			continue;

		string[] literals;
		string[string] hardcodedAgents;
		foreach (m; members)
		{
			auto dp = types.byName(m);
			if (dp.agent.dynamic)
				continue;
			auto literal = dp.agent.source;
			literals ~= literal;
			if (agentLeaves(literal) !is null)
				hardcodedAgents[m] = literal;
		}

		// Check for disagreement
		import std.algorithm : any, canFind;
		auto configuredLiterals = hardcodedAgents.values;
		if (configuredLiterals.length < 2)
			continue;
		auto referenceMembers = agentLeaves(configuredLiterals[0]);
		if (!configuredLiterals[1 .. $].any!((literal) {
			auto candidate = agentLeaves(literal);
			return candidate.length != referenceMembers.length
				|| candidate.any!(name => !referenceMembers.canFind(name));
		}))
			continue;

		sort(members);
		string[] disagreements;
		foreach (m; members)
			if (auto p = m in hardcodedAgents)
				disagreements ~= m ~ "='" ~ *p ~ "'";
		errors[root] = KeepContextAgentConflict(
			format("keep_context cluster {%s}: hardcoded agent values disagree (%s)",
				members.join(", "), disagreements.join(", ")),
			literals);
	}

	return errors;
}

string[] validateTaskTypes(const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints,
	const(SingletonDef)[] singletons, const(string)[] function(string) agentLeaves,
	string[] typesDirs = null)
{
	return validateTaskTypes(types, entryPoints, singletons,
		(string name) => agentLeaves(name), typesDirs);
}

/// Compute which types are "tree-read-only": the type itself is read_only,
/// and every descendant reachable without a fork edge is also read_only.
/// A fork edge provides isolation, so the subtree behind it doesn't matter.
bool[string] computeTreeReadOnly(const(TaskTypeDef)[] types)
{
	bool[string] cache;
	bool[string] inProgress;

	bool isTreeRO(string typeName)
	{
		if (auto p = typeName in cache)
			return *p;
		if (typeName in inProgress)
			return true; // optimistic for cycles of read_only types

		inProgress[typeName] = true;
		scope(exit) inProgress.remove(typeName);

		auto def = types.byName(typeName);
		if (def is null || !def.read_only)
		{
			cache[typeName] = false;
			return false;
		}

		foreach (ref edge; def.creatable_tasks)
			if (edge.worktree != WorktreeMode.fork && !isTreeRO(edge.resolvedType))
			{
				cache[typeName] = false;
				return false;
			}

		foreach (cname, ref cont; def.continuations)
			if (cont.worktree != WorktreeMode.fork && !isTreeRO(cont.task_type))
			{
				cache[typeName] = false;
				return false;
			}

		if (def.on_yield.task_type.length > 0)
			if (def.on_yield.worktree != WorktreeMode.fork && !isTreeRO(def.on_yield.task_type))
			{
				cache[typeName] = false;
				return false;
			}

		cache[typeName] = true;
		return true;
	}

	foreach (ref def; types)
		isTreeRO(def.name);

	return cache;
}

/// Unlike computeReachesWorktree, only inherit edges propagate, only require
/// edges terminate the search, and fork edges are ignored.
bool[string] computeReachesRequiredWorktree(const(TaskTypeDef)[] types)
{
	return computeWorktreeReachability(types, false);
}

private bool[string] computeWorktreeReachability(const(TaskTypeDef)[] types, bool includeFork)
{
	bool[string] reaches;
	foreach (ref def; types)
		reaches[def.name] = false;

	bool reachesWorktree(WorktreeMode mode, string target)
	{
		return mode == WorktreeMode.require
			|| (mode == WorktreeMode.fork && includeFork)
			|| (mode == WorktreeMode.inherit && reaches.get(target, false));
	}

	bool hasWorktreeEdge(ref const TaskTypeDef def)
	{
		foreach (ref edge; def.creatable_tasks)
			if (reachesWorktree(edge.worktree, edge.resolvedType))
				return true;

		foreach (ref edge; def.continuations)
			if (reachesWorktree(edge.worktree, edge.task_type))
				return true;

		return def.on_yield.task_type.length > 0
			&& reachesWorktree(def.on_yield.worktree, def.on_yield.task_type);
	}

	bool changed;
	do
	{
		changed = false;
		foreach (ref def; types)
			if (!reaches[def.name] && hasWorktreeEdge(def))
			{
				reaches[def.name] = true;
				changed = true;
			}
	} while (changed);

	return reaches;
}

version (unittest) package(cydo) string packagedTaskTypesPath()
{
	import cydo.foundation.testing : repositoryTestPath;

	return repositoryTestPath("defs/task-types.yaml");
}

unittest // Creatable inherit edges resolve their targets and propagate transitively.
{
	auto reaches = computeReachesRequiredWorktree([
		TaskTypeDef(name: "root", creatable_tasks: [
			CreatableTaskDef(name: "start", task_type: "middle"),
		]),
		TaskTypeDef(name: "middle", creatable_tasks: [CreatableTaskDef(name: "needs-worktree")]),
		TaskTypeDef(name: "needs-worktree", creatable_tasks: [
			CreatableTaskDef(name: "leaf", worktree: WorktreeMode.require),
		]),
		TaskTypeDef(name: "leaf"),
	]);
	assert(reaches.get("root", false));
}

unittest // Keep-context continuations and on_yield can each reach a require edge.
{
	auto reaches = computeReachesRequiredWorktree([
		TaskTypeDef(name: "switcher", continuations: [
			"switch": ContinuationDef(task_type: "worker", keep_context: true),
		]),
		TaskTypeDef(name: "yielder", on_yield: ContinuationDef(task_type: "worker")),
		TaskTypeDef(name: "worker", creatable_tasks: [
			CreatableTaskDef(name: "leaf", worktree: WorktreeMode.require),
		]),
		TaskTypeDef(name: "leaf"),
	]);
	assert(reaches.get("switcher", false));
	assert(reaches.get("yielder", false));
}

unittest // Both members of a cycle reach the require edge in either input order.
{
	auto a = TaskTypeDef(name: "a", creatable_tasks: [CreatableTaskDef(name: "b")]);
	auto b = TaskTypeDef(name: "b", creatable_tasks: [
		CreatableTaskDef(name: "a"),
		CreatableTaskDef(name: "leaf", worktree: WorktreeMode.require),
	]);
	auto leaf = TaskTypeDef(name: "leaf");

	foreach (types; [[a, b, leaf], [b, a, leaf]])
	{
		auto reaches = computeReachesRequiredWorktree(types);
		assert(reaches.get("a", false));
		assert(reaches.get("b", false));
	}
}

unittest // Fork edges neither create a requirement nor propagate one.
{
	auto reaches = computeReachesRequiredWorktree([
		TaskTypeDef(name: "fork-to-leaf", creatable_tasks: [
			CreatableTaskDef(name: "leaf", worktree: WorktreeMode.fork),
		]),
		TaskTypeDef(name: "fork-to-worker", creatable_tasks: [
			CreatableTaskDef(name: "worker", worktree: WorktreeMode.fork),
		]),
		TaskTypeDef(name: "worker", creatable_tasks: [
			CreatableTaskDef(name: "leaf", worktree: WorktreeMode.require),
		]),
		TaskTypeDef(name: "leaf"),
	]);
	assert(reaches.get("worker", false));
	assert(!reaches.get("fork-to-leaf", false));
	assert(!reaches.get("fork-to-worker", false));
}

unittest // Exactly the shipped types whose workflows can require a worktree.
{
	auto config = loadTaskTypes(packagedTaskTypesPath());
	auto reaches = computeReachesRequiredWorktree(config.types);
	auto eligible = reaches.keys.filter!(name => reaches[name]).array;
	eligible.sort();
	assert(eligible == ["bug_mode", "conversation", "plan_mode", "steward", "write_mode"],
		eligible.to!string);
}

@("Shipped task edges never create a writable child in main")
unittest
{
	auto config = loadTaskTypes(packagedTaskTypesPath());
	// Each type can be reached in main and in a worktree through different edges.
	struct Placement
	{
		string taskType;
		bool hasWorktree;
	}
	Placement[] pending;
	foreach (ref entry; config.entryPoints)
		if (entry.enabled)
			pending ~= Placement(entry.resolvedType, entry.worktree != WorktreeMode.inherit);
	foreach (ref singleton; config.singletons)
		pending ~= Placement(singleton.task_type, false);

	bool[Placement] seen;
	while (pending.length > 0)
	{
		auto placement = pending[$ - 1];
		pending.length--;
		if (placement in seen)
			continue;
		seen[placement] = true;
		auto type = config.types.byName(placement.taskType);
		assert(type !is null, placement.taskType);

		void follow(string edge, string target, WorktreeMode mode, bool keepContext)
		{
			auto hasWorktree = placement.hasWorktree || (!keepContext && mode != WorktreeMode.inherit);
			auto child = config.types.byName(target);
			assert(child !is null, target);
			assert(keepContext || hasWorktree || child.read_only,
				format!"%s → %s creates writable %s in main"(type.name, edge, target));
			pending ~= Placement(target, hasWorktree);
		}

		foreach (ref edge; type.creatable_tasks)
			if (edge.enabled)
				follow(edge.name, edge.resolvedType, edge.worktree, false);
		foreach (name, ref edge; type.continuations)
			if (edge.enabled)
				follow(name, edge.task_type, edge.worktree, edge.keep_context);
		if (type.on_yield.enabled && type.on_yield.task_type.length > 0)
			follow("on_yield", type.on_yield.task_type, type.on_yield.worktree, type.on_yield.keep_context);
	}
}

/// Compute which task types can transitively reach a worktree (require or fork)
/// via any edge (creatable_tasks, continuations, on_yield). Types that reach a
/// worktree need writable git dirs in their sandbox so they can integrate
/// worktree results (cherry-pick, merge).
bool[string] computeReachesWorktree(const(TaskTypeDef)[] types)
{
	return computeWorktreeReachability(types, true);
}

unittest // An exit from a cycle makes every member reachable, in either order.
{
	auto a = TaskTypeDef(name: "a", creatable_tasks: [CreatableTaskDef(name: "b")]);
	auto leaf = TaskTypeDef(name: "leaf");
	foreach (mode; [WorktreeMode.require, WorktreeMode.fork])
	{
		auto b = TaskTypeDef(name: "b", creatable_tasks: [
			CreatableTaskDef(name: "a"),
			CreatableTaskDef(name: "leaf", worktree: mode),
		]);
		foreach (types; [[a, b, leaf], [b, a, leaf]])
		{
			auto reaches = computeReachesWorktree(types);
			assert(reaches["a"]);
			assert(reaches["b"]);
			assert(!reaches["leaf"]);
		}
	}
}

/// Detect unconditional cycles in continuation chains.
/// A cycle is only problematic if every type in the loop has exactly one
/// continuation (no agent decision). Types with multiple continuations
/// represent decision points where the agent chooses — these break cycles.
private string detectCycle(const(TaskTypeDef)[] types, string current, string[] visited)
{
	if (visited.canFind(current))
	{
		// Check if any type in the cycle has multiple continuations
		// (a decision point that makes the cycle conditional)
		foreach (name; visited)
		{
			auto d = types.byName(name);
			if (d !is null && d.continuations.length > 1)
				return null; // conditional cycle, OK
		}
		return visited.join(" → ") ~ " → " ~ current;
	}

	auto def = types.byName(current);
	if (def is null)
		return null;

	foreach (_, ref cont; def.continuations)
	{
		if (auto cycle = detectCycle(types, cont.task_type, visited ~ current))
			return cycle;
	}
	if (def.on_yield.task_type.length > 0)
	{
		if (auto cycle = detectCycle(types, def.on_yield.task_type, visited ~ current))
			return cycle;
	}
	return null;
}

// ---------------------------------------------------------------------------
// Prompt Rendering
// ---------------------------------------------------------------------------

/// The source of the prompt template `name`: the file from the first
/// directory of `dirs` that has it, or null if none does. A `{{ default }}`
/// in it stands for the source of the same template further down `dirs`, so
/// that an override can extend what it overrides instead of replacing it.
string promptTemplateSource(const(string)[] dirs, string name)
{
	import std.path : buildPath;
	import std.utf : UTFException, validate;

	if (name.canFind('\0'))
		throw new ConfigFileException(ConfigErrorKind.invalid, name, "prompt path contains a NUL byte");
	foreach (i, dir; dirs)
	{
		auto path = buildPath(dir, name);
		string source;
		if (!readConfigText(path, source))
			continue;
		if (source.length == 0)
			return "";
		try
			validate(source);
		catch (UTFException e)
			throw new ConfigFileException(ConfigErrorKind.invalid, path, e.msg);

		return expandTemplateDefault(source, path, name, promptTemplateSource(dirs[i + 1 .. $], name));
	}
	return null;
}

struct TaskOverrideDrop
{
	string field;
	string reason;
}

struct TaskOverrideCarry
{
	TaskOverrides kept;
	TaskOverrideDrop[] dropped;
}

struct TaskTemplateDefaults
{
	string prompt_template;
	string system_prompt_template;
}

struct TaskTemplateAmendments
{
	bool prompt_template;
	bool system_prompt_template;
}

TaskOverrideCarry carryOverridesToType(TaskOverrides overrides, const TaskTypeDef newType,
	TaskTemplateDefaults previous, TaskTemplateDefaults destination,
	TaskTemplateAmendments amendments = TaskTemplateAmendments.init) pure
{
	TaskOverrideCarry result;
	result.kept = overrides;
	if (!overrides.allow_native_subagents.isNull && overrides.allow_native_subagents.get
		&& newType.creatable_tasks.length > 0)
	{
		result.kept.allow_native_subagents.nullify();
		result.dropped ~= TaskOverrideDrop("allow_native_subagents", "the new type has creatable tasks");
	}
	static foreach (field; ["prompt_template", "system_prompt_template"])
	{{
		auto source = __traits(getMember, overrides, field);
		if (!source.isNull)
		{
			string reason;
			auto before = __traits(getMember, previous, field);
			auto after = __traits(getMember, destination, field);
			if (__traits(getMember, amendments, field))
			{
				if (after is null)
					reason = "no default " ~ field ~ " in " ~ newType.name ~ " to extend";
			}
			else if ((before is null) != (after is null) || before != after)
				reason = "full replacement written for a different default";
			if (reason.length > 0)
			{
				__traits(getMember, result.kept, field).nullify();
				result.dropped ~= TaskOverrideDrop(field, reason);
			}
		}
	}}
	return result;
}

private string expandTemplateDefault(string source, string path, string name, lazy string inheritedSource)
{
	import std.regex : ctRegex, matchAll, replaceAll;

	static immutable defaultPlaceholder = ctRegex!`\{\{\s*default\s*\}\}`;
	if (source.matchAll(defaultPlaceholder).empty)
		return source;
	auto inherited = inheritedSource;
	if (inherited is null)
		throw new ConfigFileException(ConfigErrorKind.invalid, path, format(
			"extends {{ default }}, but nothing further down the prompt search path has '%s'", name));
	return source.replaceAll!(m => inherited)(defaultPlaceholder);
}

unittest
{
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto root = buildPath(scratch.path, "cydo-test-prompt-template-source");
	scope(exit) rmdirRecurse(root);
	auto project = buildPath(root, "project");
	auto user = buildPath(root, "user");
	auto shipped = buildPath(root, "shipped");
	foreach (dir; [project, user, shipped])
		mkdirRecurse(buildPath(dir, "prompts"));
	auto dirs = [project, user, shipped];

	write(buildPath(shipped, "prompts/a.md"), "shipped {{x}}");
	assert(promptTemplateSource(dirs, "prompts/a.md") == "shipped {{x}}");
	assert(promptTemplateSource(dirs, "prompts/missing.md") is null);

	// An override replaces what it overrides ...
	write(buildPath(user, "prompts/a.md"), "user");
	assert(promptTemplateSource(dirs, "prompts/a.md") == "user");
	// ... unless it extends it, at every level.
	write(buildPath(user, "prompts/a.md"), "{{ default }}\nuser");
	write(buildPath(project, "prompts/a.md"), "project\n{{default}}");
	assert(promptTemplateSource(dirs, "prompts/a.md") == "project\nshipped {{x}}\nuser");

	write(buildPath(user, "prompts/b.md"), "{{ default }}");
	assertThrown(promptTemplateSource(dirs, "prompts/b.md"));
}

struct PromptTemplate
{
	string text;
	private TemplateNode ast;
}

PromptTemplate parsePromptTemplateText(string text)
{
	try
		return PromptTemplate(text, loadTemplate(text));
	catch (PromptConfigException e)
		throw new PromptConfigException(e.msg ~ " in " ~ text, e);
}

string renderPromptTemplate(const PromptTemplate template_, string[string] vars)
{
	try
		// DJinja's visitor takes a mutable AST but keeps render state in the renderer.
		return renderPromptTemplate(cast(TemplateNode) template_.ast, vars, true);
	catch (PromptConfigException e)
		throw new PromptConfigException(e.msg ~ " in " ~ template_.text, e);
}

/// Render a prompt template: `{{key}}` placeholders take their values from
/// the given map, and `{{ read_file("path") }}` is the text of that file.
string substituteVars(string text, string[string] vars)
{
	return renderPromptTemplate(parsePromptTemplateText(text), vars);
}

unittest // Line prefixes are literal in task templates.
{
	assert(substituteVars("# {{ value }} #\n## text ##\n$$ text $$\n$$$ text $$$",
		["value": "rendered"])
		== "# rendered #\n## text ##\n$$ text $$\n$$$ text $$$");
}

unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;
	import std.string : replace;

	enum templateText = "Before {{ missing_var }} after";
	auto error = collectException(substituteVars(templateText, ["present_var": "value"]));
	assert(error !is null, "Expected an exception for an undefined template variable");
	assert(error.msg.canFind(templateText), error.msg);
	assert(error.msg.replace(templateText, "").canFind("missing_var"), error.msg);
}

unittest
{
	import std.exception : assertThrown;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto path = buildPath(scratch.path, "cydo-test-read-file-for-template.md");
	write(path, "literal {{not_a_var}}\n");
	scope(exit) remove(path);

	// Function calls parse as identifiers with an empty name.
	assert(substituteVars("a {{x}}\n{{ read_file(path) }}b", ["x": "1", "path": path])
		== "a 1\nliteral {{not_a_var}}\nb");
	assertThrown(substituteVars(`{{ read_file("relative.md") }}`, null));
	assertThrown!PromptConfigException(substituteVars(`{{ read_file(path) }}`,
		["path": buildPath(scratch.path, "missing.md")]));
}

@("Template configuration errors cover task directory failure rows 1–3 and 5–10")
unittest
{
	import std.exception : assertThrown, collectException;
	import std.file : write;
	import std.path : buildPath;
	import uninode.node : UniNodeException;

	auto scratch = TestDir("tt");
	auto missing = buildPath(scratch.path, "missing");
	auto invalid = buildPath(scratch.path, "invalid");
	write(invalid, "\xff");
	auto vars = ["tid": "7"];
	foreach (template_; [
		"{{ tid",
		"{{ 99999999999999999999 }}",
		"\xff",
		"{{ tidd }}",
		"{{ tid + 1 }}",
		"{{ range(tid) }}",
		"{{ range(1.5) }}",
		`{{ read_file("x") }}`,
		`{{ read_file("` ~ missing ~ `") }}`,
		`{{ read_file("` ~ scratch.path ~ `") }}`,
		`{{ read_file("` ~ invalid ~ `") }}`,
	])
		assertThrown!PromptConfigException(substituteVars(template_, vars), template_);

	auto error = collectException!PromptConfigException(substituteVars("{{ range(tid) }}", vars));
	assert(error !is null);
	auto renderingError = cast(PromptConfigException) error.next;
	assert(renderingError !is null && cast(UniNodeException) renderingError.next !is null, error.msg);
}

struct TaskTemplateSource
{
	string text;
	string inherited;
	string overrideField;
	private ParsedTemplateOverride parsedOverride;
}

TaskTemplateSource resolvePromptSource(ref const TaskTypeDef def, string[] typesDirs,
	string edgeTemplate = "", Nullable!string sourceOverride = Nullable!string.init)
{
	return resolveTemplateSource(typesDirs, edgeTemplate, sourceOverride, "First message template for task type '" ~ def.name ~ "'");
}

bool hasTaskSystemPrompt(const(TaskTypeDef)* typeDef, Nullable!string sourceOverride) pure
{
	return typeDef !is null || !sourceOverride.isNull;
}

TaskTemplateSource resolveSystemPromptSource(ref const TaskTypeDef def, string[] typesDirs,
	Nullable!string sourceOverride = Nullable!string.init)
{
	return resolveTemplateSource(typesDirs, def.system_prompt_template, sourceOverride,
		"System prompt template for task type '" ~ def.name ~ "'");
}

private TaskTemplateSource resolveTemplateSource(string[] typesDirs, string name,
	Nullable!string sourceOverride, string field)
{
	auto inherited = () => name.length > 0 ? promptTemplateSource(typesDirs, name) : null;
	if (sourceOverride.isNull)
		return TaskTemplateSource(inherited());
	auto source = sourceOverride.get;
	auto parsed = parseTaskTemplateOverride(source, field);
	if (!parsed.isAmendment)
		return TaskTemplateSource(source, null, field, parsed);
	auto defaultSource = inherited();
	if (defaultSource is null)
		throw new ConfigFileException(ConfigErrorKind.invalid, field, format(
			"extends {{ default }}, but nothing further down the prompt search path has '%s'", name));
	return TaskTemplateSource(source, defaultSource, field, parsed);
}

private ParsedTemplateOverride parseTemplateOverride(string source)
{
	return parseTemplateAst(loadTemplate(source));
}

private ParsedTemplateOverride parseTaskTemplateOverride(string source, string field)
{
	try
		return parseTemplateOverride(source);
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, field, e.msg);
}

TaskTemplateAmendments taskTemplateAmendments(TaskOverrides overrides)
{
	TaskTemplateAmendments result;
	static foreach (field; ["prompt_template", "system_prompt_template"])
	{{
		auto source = __traits(getMember, overrides, field);
		if (!source.isNull)
			__traits(getMember, result, field) = parseTaskTemplateOverride(source.get, field).isAmendment;
	}}
	return result;
}

private bool[string] promptVariableNames(string[string] vars)
{
	bool[string] names;
	foreach (name; vars.byKey)
		names[name] = true;
	return names;
}

private string renderPromptTemplate(TemplateNode ast, string[string] vars, bool checkEvaluatedNames,
	string delegate(string) resolveInclude = null)
{
	import djinja.exception : JinjaException;
	import uninode.node : UniNodeException;

	auto data = serialize(vars);
	auto names = checkEvaluatedNames ? promptVariableNames(vars) : null;
	try
		return renderStrictTemplate(ast, data, names, TemplateHelpers.fileReading, checkEvaluatedNames, resolveInclude);
	// Djinja and its value model report template input errors separately.
	catch (JinjaException e)
		throw new PromptConfigException("Cannot render template: " ~ e.msg, e);
	catch (UniNodeException e)
		throw new PromptConfigException("Cannot render template: " ~ e.msg, e);
}

private string validateTemplateOverride(ParsedTemplateOverride parsed, string defaultSource, string[string] vars)
{
	if (parsed.isAmendment)
	{
		enforce(defaultSource !is null, "Template references default, but has no default to extend");
		vars["default"] = substituteVars(defaultSource, vars);
	}
	parsed.validateNames(promptVariableNames(vars), TemplateHelpers.fileReading);
	return renderPromptTemplate(parsed.ast, vars, false);
}

private string renderTaskTemplate(TaskTemplateSource source, string[string] vars)
{
	if (source.overrideField.length == 0)
		return substituteVars(source.text, vars);
	try
		return validateTemplateOverride(source.parsedOverride, source.inherited, vars);
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, source.overrideField, e.msg);
}

string renderPrompt(ref const TaskTypeDef def, string description, string[] typesDirs,
	string outputFile = "", string edgeTemplate = "", string[string] extraVars = null)
{
	auto source = resolvePromptSource(def, typesDirs, edgeTemplate);
	return renderPromptSource(description, source, outputFile, extraVars);
}

string renderPromptSource(string description, TaskTemplateSource source,
	string outputFile = "", string[string] extraVars = null)
{
	import std.path : dirName;
	if (source.text is null && source.overrideField.length == 0)
		return description;

	string[string] vars;
	vars["task_description"] = description;
	if (outputFile.length > 0)
	{
		vars["output_file"] = outputFile;
		vars["output_dir"] = dirName(outputFile);
	}
	foreach (k, v; extraVars)
		vars[k] = v;
	return renderTaskTemplate(source, vars);
}

/// Render the system prompt master with the optional role prompt.
string renderSystemPromptSource(ref const TaskTypeDef def, string[] typesDirs,
	TaskTemplateSource source, string outputFile = "", string[string] extraVars = null)
{
	import std.path : dirName;

	auto hasRole = source.text !is null || source.overrideField.length != 0;
	if (!hasRole)
		enforce!PromptConfigException(def.system_prompt_template.length == 0, format(
			"Task type '%s' role template '%s' not found.", def.name, def.system_prompt_template));
	foreach (key; ["generated_guidance", "interactive", "suggestions", "stewards", "status_file",
			"singleton_session"])
		if (key !in extraVars)
			throw new Exception(format(
				"Task type '%s' requires %s when loading a system prompt.",
				def.name, key));
	string[string] vars;
	vars["task_type"] = def.name;
	if (outputFile.length > 0)
	{
		vars["output_file"] = outputFile;
		vars["output_dir"] = dirName(outputFile);
	}
	foreach (k, v; extraVars)
		vars[k] = v;
	vars["role_prompt"] = hasRole ? renderTaskTemplate(source, vars) : "";
	return renderSystemPromptMaster(def.name, typesDirs, vars);
}

package(cydo) string renderSystemPromptMaster(string taskType, string[] typesDirs, string[string] vars)
{
	import std.algorithm : splitter;
	import std.path : buildPath, isAbsolute;

	string resolveInclude(string name)
	{
		enforce!PromptConfigException(name.length && !name.isAbsolute
			&& !name.splitter('/').canFind(".."), "Invalid prompt template path: " ~ name);
		auto source = promptTemplateSource(typesDirs, name);
		enforce!PromptConfigException(source !is null, format(
			"Cannot resolve prompt template '%s'. Searched: %s", name,
			typesDirs.map!(dir => buildPath(dir, name)).join(", ")));
		return source;
	}

	enum masterName = "system_prompts/master.md";
	auto masterText = promptTemplateSource(typesDirs, masterName);
	enforce!PromptConfigException(masterText !is null, format(
		"Task type '%s' could not resolve system prompt master template. Searched: %s",
		taskType, typesDirs.map!(dir => buildPath(dir, masterName)).join(", ")));
	return renderPromptTemplate(loadTemplate(masterText), vars, true, &resolveInclude);
}

/// Ensure MEMORY.md exists for a task that uses project memory.
void ensureProjectMemory(const(TaskTypeDef)* def, string projectPath)
{
	import std.file : mkdirRecurse, write;
	import cydo.foundation.platform.fs : exists = pathExists;
	import std.path : buildPath;

	if (def is null || !def.memory || projectPath.length == 0)
		return;

	auto memoryDir = buildPath(projectPath, ".cydo", "memory");
	auto memoryFile = buildPath(memoryDir, "MEMORY.md");
	if (!exists(memoryFile))
	{
		mkdirRecurse(memoryDir);
		write(memoryFile, "");
	}
}

/// Read and frame current project memory without creating files.
string readProjectMemory(const(TaskTypeDef)* def, string projectPath, string[] typesDirs)
{
	import std.file : readText;
	import cydo.foundation.platform.fs : exists = pathExists;
	import std.path : buildPath;
	import std.utf : UTFException;

	if (def is null || !def.memory || projectPath.length == 0)
		return null;

	auto memoryDir = buildPath(projectPath, ".cydo", "memory");
	auto memoryFile = buildPath(memoryDir, "MEMORY.md");
	string raw;
	try
		raw = exists(memoryFile) ? readText(memoryFile) : null;
	catch (UTFException e)
		throw new PromptConfigException("Invalid UTF-8 in project memory '" ~ memoryFile ~ "': " ~ e.msg, e);
	auto contents = raw.strip.length == 0
		? "(Memory is currently empty.)"
		: raw;

	auto preamble = promptTemplateSource(typesDirs, "system_prompts/memory_preamble.md");
	if (preamble is null)
		return "[CYDO PROJECT MEMORY]\n" ~ contents ~ "\n[/CYDO PROJECT MEMORY]\n";

	return substituteVars(preamble, [
		"memory_dir": memoryDir,
		"memory_contents": contents,
	]);
}

string loadProjectMemory(const(TaskTypeDef)* def, string projectPath, string[] typesDirs)
{
	ensureProjectMemory(def, projectPath);
	return readProjectMemory(def, projectPath, typesDirs);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto tmp = buildPath(scratch.path, "cydo-test-loadprojectmemory");
	scope (exit) { if (exists(tmp)) rmdirRecurse(tmp); }
	mkdirRecurse(tmp);

	TaskTypeDef defOn;
	defOn.memory = true;
	TaskTypeDef defOff;
	defOff.memory = false;

	// null def → null
	assert(loadProjectMemory(null, tmp, []) is null);
	// def.memory false → null
	assert(loadProjectMemory(&defOff, tmp, []) is null);
	// projectPath empty → null
	assert(loadProjectMemory(&defOn, "", []) is null);

	// MEMORY.md absent → created on demand, placeholder injected
	auto memDir = buildPath(tmp, ".cydo", "memory");
	auto memFile = buildPath(memDir, "MEMORY.md");
	assert(!exists(memFile));
	auto absent = loadProjectMemory(&defOn, tmp, []);
	assert(absent !is null);
	assert(exists(memFile)); // file was created
	assert(absent.canFind("[CYDO PROJECT MEMORY]"), absent);
	assert(absent.canFind("(Memory is currently empty.)"), absent);

	// MEMORY.md empty → placeholder
	write(memFile, "");
	auto empty = loadProjectMemory(&defOn, tmp, []);
	assert(empty.canFind("(Memory is currently empty.)"), empty);

	// MEMORY.md whitespace-only → placeholder
	write(memFile, "   \n  ");
	auto ws = loadProjectMemory(&defOn, tmp, []);
	assert(ws.canFind("(Memory is currently empty.)"), ws);

	// MEMORY.md non-empty → verbatim contents
	write(memFile, "- entry one\n");
	auto result = loadProjectMemory(&defOn, tmp, []);
	assert(result !is null);
	assert(result.canFind("[CYDO PROJECT MEMORY]"), result);
	assert(result.canFind("entry one"), result);
	assert(result.canFind("[/CYDO PROJECT MEMORY]"), result);

	// with preamble template → substitution
	auto defsDir = buildPath(tmp, "defs");
	mkdirRecurse(buildPath(defsDir, "system_prompts"));
	write(buildPath(defsDir, "system_prompts", "memory_preamble.md"),
		"{{memory_dir}}\n---\n{{memory_contents}}");
	auto withPreamble = loadProjectMemory(&defOn, tmp, [defsDir]);
	assert(withPreamble.canFind(memDir), withPreamble);
	assert(withPreamble.canFind("entry one"), withPreamble);
}

// ---------------------------------------------------------------------------
// Agent field unit tests
// ---------------------------------------------------------------------------

version (unittest) private const(string)[] isKnownTestAgent(string name)
{
	return ["claude", "codex", "copilot", "pi"].canFind(name) ? [name] : null;
}

version (unittest) private const(string)[] isConfiguredCustomTestAgent(string name)
{
	return name == "work-claude" ? [name] : null;
}

version (unittest) private const(string)[] rejectAllTestAgents(string name)
{
	return null;
}

unittest // 1. loadTaskTypes injects defaultAgentExpr when no agent: field is present
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto tmp = buildPath(scratch.path, "cydo-test-agent-default-inject");
	scope (exit) { if (exists(tmp)) rmdirRecurse(tmp); }
	mkdirRecurse(tmp);

	auto yamlPath = buildPath(tmp, "task-types.yaml");
	write(yamlPath, "task_types:\n  foo:\n    model_class: large\n");

	auto config = loadTaskTypes(yamlPath);

	auto foo = config.types.byName("foo");
	assert(foo !is null);
	assert(foo.agent.source == defaultAgentExpr, foo.agent.source);

	auto blank = config.types.byName("blank");
	assert(blank !is null);
	assert(blank.agent.source == defaultAgentExpr, blank.agent.source);
}

unittest // 2. resolveAgent substitutes parent_agent_type correctly
{
	assert(resolveAgent(DjinjaTemplate(defaultAgentExpr), "claude") == "claude");
	assert(resolveAgent(DjinjaTemplate(defaultAgentExpr), "") == "");
	assert(resolveAgent(DjinjaTemplate("codex"), "claude") == "codex");
	assert(resolveAgent(DjinjaTemplate("{{ workspace }}-{{ parent_agent_type }}"),
		"codex", "work")
		== "work-codex");
	assert(resolveModelClass(DjinjaTemplate(
		"{{ 'best' if agent == 'claude-personal' else 'large' }}"),
		"work", "claude-personal") == "best");
	assert(resolveModelClass(DjinjaTemplate(
		"{{ 'best' if agent == 'claude-personal' else 'large' }}"),
		"work", "codex") == "large");
}

unittest // Task configuration expressions expose numeric helpers.
{
	assert(resolveAgent(DjinjaTemplate("{{ parent_agent_type }}-{{ min(5, 2) }}"), "worker") == "worker-2");
	assert(resolveModelClass(DjinjaTemplate("{{ agent }}-{{ min(5, 2) }}"), "work", "worker") == "worker-2");
}

unittest // 3. Validator emits error for unconfigured hardcoded literal
{
	TaskTypeDef t;
	t.name = "foo";
	t.model_class = "large";
	t.agent = "codeex"; // typo

	auto errors = validateTaskTypes([t], [], [], &isKnownTestAgent);
	assert(errors.canFind("foo: agent 'codeex' is not a configured agent"), errors.to!string);
}

unittest // 3b. Validator accepts configured custom agent names and rejects raw drivers
{
	TaskTypeDef custom;
	custom.name = "custom";
	custom.model_class = "large";
	custom.agent = "work-claude";

	auto errors = validateTaskTypes([custom], [], [], &isConfiguredCustomTestAgent);
	assert(!errors.canFind("custom: agent 'work-claude' is not a configured agent"),
		errors.to!string);

	TaskTypeDef driver;
	driver.name = "driver";
	driver.model_class = "large";
	driver.agent = "claude";

	errors = validateTaskTypes([driver], [], [], &isConfiguredCustomTestAgent);
	assert(errors.canFind("driver: agent 'claude' is not a configured agent"),
		errors.to!string);
}

unittest // 26. Validator accepts an open-ended model_class label
{
	TaskTypeDef t;
	t.name = "foo";
	t.model_class = "best";
	t.agent = "claude";

	auto errors = validateTaskTypes([t], [], [], &isKnownTestAgent);
	assert(errors.length == 0, errors.to!string);
}

@("Task type validation rejects a padded literal model_class")
unittest
{
	TaskTypeDef t;
	t.name = "worker";
	t.agent = "claude";
	t.model_class = " sonnet ";
	auto errors = validateTaskTypes([t], [], [], &isKnownTestAgent);
	assert(errors.length == 1, errors.to!string);
	assert(errors[0].canFind("Remove leading or trailing whitespace"), errors[0]);
}

@("Task type model resolution rejects a padded template result")
unittest
{
	import std.exception : collectException;

	foreach (expression; ["{{ ' sonnet' }}", "{{ 'sonnet ' }}"])
	{
		auto error = collectException(resolveModelClass(DjinjaTemplate(expression), "local", "claude"));
		assert(error !is null && error.msg.canFind("Remove leading or trailing whitespace"), expression);
	}
	assert(resolveModelClass(DjinjaTemplate("{{ '' }}"), "local", "claude") == "");
}

unittest // 4. Validator errors on keep_context cluster with disagreeing hardcoded agents (with entry points)
{
	TaskTypeDef triage;
	triage.name = "triage";
	triage.model_class = "large";
	triage.agent = "claude";
	ContinuationDef cont;
	cont.task_type = "implement";
	cont.keep_context = true;
	cont.prompt_template = "switch.md"; // prevent prompt_template error
	triage.continuations["go"] = cont;

	TaskTypeDef implement;
	implement.name = "implement";
	implement.model_class = "large";
	implement.agent = "codex";

	UserEntryPointDef ep;
	ep.name = "start";
	ep.task_type = "triage";
	ep.description = "Start triage";
	ep.prompt_template = "start.md";

	auto errors = validateTaskTypes([triage, implement], [ep], [], &isKnownTestAgent);
	import std.algorithm : any;
	assert(errors.any!(e => e.canFind("keep_context cluster")
		&& e.canFind("triage") && e.canFind("implement")), errors.to!string);
}

unittest // 5. Validator enforces keep_context cluster even without any entry points reaching it
{
	TaskTypeDef a;
	a.name = "atype";
	a.model_class = "large";
	a.agent = "claude";
	ContinuationDef cont;
	cont.task_type = "btype";
	cont.keep_context = true;
	cont.prompt_template = "switch.md";
	a.continuations["go"] = cont;

	TaskTypeDef b;
	b.name = "btype";
	b.model_class = "large";
	b.agent = "codex";

	// Separate type targeted by entry point — not in the cluster
	TaskTypeDef root;
	root.name = "root";
	root.model_class = "large";
	root.agent = defaultAgentExpr;

	UserEntryPointDef ep;
	ep.name = "start";
	ep.task_type = "root";
	ep.description = "Start";
	ep.prompt_template = "start.md";

	auto errors = validateTaskTypes([a, b, root], [ep], [], &isKnownTestAgent);
	import std.algorithm : any;
	assert(errors.any!(e => e.canFind("keep_context cluster")
		&& e.canFind("atype") && e.canFind("btype")), errors.to!string);
}

unittest // 6. Validator allows {{ parent_agent_type }} / defaultAgentExpr even when predicate rejects the raw string
{
	TaskTypeDef implement;
	implement.name = "implement";
	implement.model_class = "large";
	implement.agent = defaultAgentExpr; // dynamic — not hardcoded

	auto errors = validateTaskTypes([implement], [], [], &rejectAllTestAgents);
	assert(!errors.canFind("implement: agent '{{ parent_agent_type }}' is not a configured agent"),
		errors.to!string);
}

unittest // 7. Validator errors when on_yield keep_context connects disagreeing hardcoded agents
{
	TaskTypeDef a;
	a.name = "atype";
	a.model_class = "large";
	a.agent = "claude";
	ContinuationDef oyield;
	oyield.task_type = "btype";
	oyield.keep_context = true;
	oyield.prompt_template = "switch.md";
	a.on_yield = oyield;

	TaskTypeDef b;
	b.name = "btype";
	b.model_class = "large";
	b.agent = "codex";

	auto errors = validateTaskTypes([a, b], [], [], &isKnownTestAgent);
	import std.algorithm : any;
	assert(errors.any!(e => e.canFind("keep_context cluster")
		&& e.canFind("atype") && e.canFind("btype")), errors.to!string);
}

unittest
{
	auto types = [TaskTypeDef(name: "integrator")];
	auto singletons = [SingletonDef(name: "integrate", task_type: "integrator",
		description: "  ")];

	auto warnings = validateTaskTypes(types, [], singletons, &isKnownTestAgent);
	assert(warnings.canFind("singleton 'integrate' has no description"));

	singletons[0].description = "Integrate changes.";
	warnings = validateTaskTypes(types, [], singletons, &isKnownTestAgent);
	assert(!warnings.canFind("singleton 'integrate' has no description"));
}

/// Render a continuation's prompt template. The continuation must have a
/// prompt_template set (enforced by validation for keep_context continuations).
string renderContinuationPrompt(ref ContinuationDef contDef, string fallback, string[] typesDirs,
	string[string] extraVars = null)
{
	if (contDef.prompt_template.length == 0)
		return fallback;

	auto text = promptTemplateSource(typesDirs, contDef.prompt_template);
	enforce(text !is null, "Continuation prompt template not found: " ~ contDef.prompt_template);

	if (extraVars.length > 0)
		text = substituteVars(text, extraVars);
	return text;
}

/// Get description for an edge: edge description, then first line of target's
/// agent_description, then target's name.
private string edgeDesc(string contDesc, const(TaskTypeDef)* targetDef)
{
	if (contDesc.length > 0) return contDesc;
	if (targetDef !is null && targetDef.agent_description.length > 0)
		return targetDef.agent_description.strip.lineSplitter.front.to!string;
	return targetDef !is null ? targetDef.name : "";
}

private enum compactToolGuidanceNote = "Refer to the session instructions for when to use each.";

private string formatCompactIdToolSummary(string[] ids)
{
	if (ids.length == 0)
		return null;

	string result;
	foreach (id; ids)
		result ~= format("- %s\n", id);
	result ~= "\n" ~ compactToolGuidanceNote;
	return result;
}

private void appendDetailedGuidanceEntry(ref string result, string heading,
	string id, string targetType, string description, const(TaskTypeDef)* targetDef)
{
	result ~= format("### %s `%s`\n", heading, id);
	if (targetType.length > 0)
		result ~= format("Target task type: `%s`\n", targetType);
	if (description.length > 0)
		result ~= "When to use it: " ~ description ~ "\n";
	if (targetDef !is null && targetDef.agent_description.length > 0)
		result ~= "\n" ~ targetDef.agent_description.strip ~ "\n";
	if (targetDef !is null && targetDef.tool_guidance.length > 0)
		result ~= "\nTool guidance:\n" ~ targetDef.tool_guidance.strip ~ "\n";
	result ~= "\n";
}

/// Format an IDs-only summary of keep_context continuations for a task type.
/// Used to fill the {{switchmodes}} placeholder in the SwitchMode tool description.
string formatCompactSwitchModeToolSummary(const(TaskTypeDef)[] allTypes, string typeName)
{
	auto def = allTypes.byName(typeName);
	if (def is null || def.continuations.length == 0)
		return null;

	string[] ids;
	foreach (cname, ref cont; def.continuations)
	{
		if (cont.keep_context)
			ids ~= cname;
	}
	return formatCompactIdToolSummary(ids);
}

/// Format an IDs-only summary of !keep_context continuations for a task type.
/// Used to fill the {{handoffs}} placeholder in the Handoff tool description.
string formatCompactHandoffToolSummary(const(TaskTypeDef)[] allTypes, string typeName)
{
	auto def = allTypes.byName(typeName);
	if (def is null || def.continuations.length == 0)
		return null;

	string[] ids;
	foreach (cname, ref cont; def.continuations)
	{
		if (!cont.keep_context)
			ids ~= cname;
	}
	return formatCompactIdToolSummary(ids);
}

/// Format an IDs-only summary of available child task edges for a parent type.
/// Used to fill the {{creatable_task_types}} placeholder in MCP tool descriptions.
string formatCompactCreatableTaskTypeToolSummary(const(TaskTypeDef)[] allTypes,
	string parentTypeName)
{
	auto parentDef = allTypes.byName(parentTypeName);
	if (parentDef is null || parentDef.creatable_tasks.length == 0)
		return null;

	string[] ids;
	foreach (ref edge; parentDef.creatable_tasks)
		ids ~= edge.name;
	return formatCompactIdToolSummary(ids);
}

private enum string createSubTasksPolicy =
	"Every child starts a fresh session and does not inherit this conversation or "
	~ "any other task's conversation. Make each Task prompt self-contained with all "
	~ "necessary context, including requirements, relevant findings and artifact paths, "
	~ "constraints, and completion criteria.\n\n"
	~ "Do not redo or reassign work already covered by a live child; give intentionally "
	~ "overlapping children distinct purposes. Use child results without repeating their "
	~ "work by default; review or independently verify them when the workflow, uncertainty, "
	~ "or risk warrants it.\n\n"
	~ "Sub-tasks that inherit your worktree take turns with you in it. They start when you wait in a CyDo "
	~ "call or end your turn. You continue when they wait or finish. Finish your edits before delegating "
	~ "to one. Use forked sub-tasks such as spike or verify for checks that should run in parallel. "
	~ "A tool that waits for output from a sub-task sharing your worktree can prevent it from starting.\n\n"
	~ "Example: you wait in Task for tasks 12 and 13 and in a parallel Ask (qid=40) to task 9. "
	~ "Task 13 asks you two questions and task 9 replies. Both calls return together. Task has "
	~ "`result: {tasks: [12, 13], status: \"in_progress\"}` and questions 41 and 42 in `events`. Ask has the reply to "
	~ "qid=40. Do not create tasks 12 and 13 again. Answer 41 returns `delivered` because you still owe 42. "
	~ "Answer 42 waits for tasks 12 and 13 and returns with the next event." ~ "\n\n";

private string audienceNote(ref const SingletonDef singleton, const TaskTypeDef* def)
{
	final switch (singleton.offered_to.kind)
	{
		case SingletonAudience.Kind.all:
			return "";
		case SingletonAudience.Kind.interactive:
			return " Your sub-tasks cannot send to it.";
		case SingletonAudience.Kind.types:
			if (def !is null)
				foreach (ref edge; def.creatable_tasks)
					if (singleton.offered_to.types.canFind(edge.resolvedType))
						return "";
			return " Your sub-tasks cannot send to it.";
	}
}

/// Build the full task/mode/handoff guidance injected into session instructions.
string formatGeneratedTaskGuidance(const(TaskTypeDef)[] allTypes, string typeName,
	const(SingletonDef)[] singletons = null, string stewardWorkflow = null)
{
	auto def = allTypes.byName(typeName);
	if (def is null)
		return "";

	string result;
	if (def.creatable_tasks.length > 0)
	{
		result ~= "## Create Sub-Tasks\n\n" ~ createSubTasksPolicy;
		foreach (ref edge; def.creatable_tasks)
		{
			auto targetDef = allTypes.byName(edge.resolvedType);
			if (targetDef is null)
				continue;
			appendDetailedGuidanceEntry(result, "Task", edge.name,
				edge.resolvedType, edgeDesc(edge.description, targetDef), targetDef);
		}
	}

	auto ordinarySingletons = singletons.filter!(s => !s.isSteward).array;
	auto stewards = singletons.filter!(s => s.isSteward).array;

	if (ordinarySingletons.length > 0)
	{
		result ~= "## Singletons\n\n";
		foreach (ref singleton; ordinarySingletons)
		{
			result ~= "### " ~ singleton.name ~ "\n\n" ~ singleton.description.strip
				~ audienceNote(singleton, def) ~ "\n\n";
		}
	}

	if (stewards.length > 0)
	{
		result ~= "## Stewards\n\n";
		if (stewardWorkflow.strip.length > 0)
			result ~= stewardWorkflow.strip ~ "\n\n";
		foreach (ref singleton; stewards)
		{
			result ~= "### " ~ singleton.name ~ "\n\n" ~ singleton.steward_domain.strip;
			if (singleton.description.strip.length > 0)
				result ~= "\n\n" ~ singleton.description.strip;
			auto note = audienceNote(singleton, def).strip;
			if (note.length > 0)
				result ~= "\n\n" ~ note;
			result ~= "\n\n";
		}
	}

	if (def.continuations.length > 0)
	{
		string switchModes;
		string handoffs;
		foreach (cname, ref cont; def.continuations)
		{
			auto targetDef = allTypes.byName(cont.task_type);
			auto desc = edgeDesc(cont.description, targetDef);
			if (cont.keep_context)
				appendDetailedGuidanceEntry(switchModes, "Mode", cname,
					cont.task_type, desc, targetDef);
			else
				appendDetailedGuidanceEntry(handoffs, "Handoff", cname,
					cont.task_type, desc, targetDef);
		}
		if (switchModes.length > 0)
			result ~= "## Switch Modes\n\n" ~ switchModes;
		if (handoffs.length > 0)
			result ~= "## Handoffs\n\n" ~ handoffs;
	}

	return result.strip.length > 0 ? result.strip ~ "\n" : "";
}

unittest
{
	TaskTypeDef task;
	task.name = "isolated";
	auto types = [task];
	auto offered = [
		SingletonDef("integrate", "integrator", "", "", SingletonAudience.all,
			"Integrate changes.\nReport the resulting commit."),
		SingletonDef("review", "reviewer", "", "", SingletonAudience.all,
			"Review changes.\nReport actionable findings."),
		SingletonDef("triage", "triager", "", "", SingletonAudience.interactive,
			"Triage failures."),
	];

	assert(formatGeneratedTaskGuidance(types, task.name, offered)
		== "## Singletons\n\n"
		~ "### integrate\n\nIntegrate changes.\nReport the resulting commit.\n\n"
		~ "### review\n\nReview changes.\nReport actionable findings.\n\n"
		~ "### triage\n\nTriage failures. Your sub-tasks cannot send to it.\n");
	assert(formatGeneratedTaskGuidance(types, task.name, []) == "");
}

/// Build the generated vars required by renderSystemPromptSource() for task guidance.
string[string] buildTaskGuidancePromptVars(const(TaskTypeDef)[] allTypes, string typeName,
	const(SingletonDef)[] singletons, TaskAudience audience, bool suggestions, string[] typesDirs = null,
	string outputFile = "", string[string] extraVars = null, string statusFile = "")
{
	import std.algorithm : any;
	import std.path : buildPath, dirName;

	bool hasStewards = singletons.any!(s => s.isSteward);
	auto interactiveStr = audience == TaskAudience.userFacing ? "true" : "";
	auto suggestionsStr = suggestions ? "true" : "";
	auto stewardsStr = hasStewards ? "true" : "";
	string stewardWorkflow;
	if (hasStewards)
	{
		auto workflowSource = promptTemplateSource(typesDirs, "system_prompts/stewards.md");
		enforce!PromptConfigException(workflowSource !is null, format(
			"Task type '%s' could not resolve steward workflow template system_prompts/stewards.md. Searched: %s",
			typeName, typesDirs.map!(dir => buildPath(dir, "system_prompts/stewards.md")).join(", ")));
		string[string] workflowVars = [
			"interactive": interactiveStr,
			"suggestions": suggestionsStr,
			"stewards": stewardsStr,
		];
		if (outputFile.length > 0)
		{
			workflowVars["output_file"] = outputFile;
			workflowVars["output_dir"] = dirName(outputFile);
		}
		foreach (k, v; extraVars)
			workflowVars[k] = v;
		stewardWorkflow = substituteVars(workflowSource, workflowVars);
	}
	return [
		"generated_guidance": formatGeneratedTaskGuidance(allTypes, typeName, singletons, stewardWorkflow),
		"interactive": interactiveStr,
		"suggestions": suggestionsStr,
		"stewards": stewardsStr,
		"status_file": statusFile,
		"singleton_session": audience == TaskAudience.singleton ? "true" : "",
	];
}

/// Load a task type system prompt with generated task/mode/handoff guidance.
string loadTaskTypeSystemPrompt(ref const TaskTypeDef def, const(TaskTypeDef)[] allTypes,
	string typeName, string[] typesDirs, TaskAudience audience, bool suggestions, string outputFile = "",
	string[string] extraVars = null, const(SingletonDef)[] singletons = null,
	Nullable!string sourceOverride = Nullable!string.init,
	TaskTemplateSource* sourceUsed = null, string statusFile = "")
{
	auto vars = buildTaskGuidancePromptVars(allTypes, typeName, singletons, audience, suggestions,
		typesDirs, outputFile, extraVars, statusFile);
	foreach (k, v; extraVars)
		vars[k] = v;
	auto source = resolveSystemPromptSource(def, typesDirs, sourceOverride);
	if (sourceUsed !is null)
		*sourceUsed = source;
	return renderSystemPromptSource(def, typesDirs, source, outputFile, vars);
}

unittest
{
	TaskTypeDef parent;
	parent.name = "parent";
	parent.creatable_tasks = [
		CreatableTaskDef("execute", "implement", WorktreeMode.inherit, "", "",
			"Implement the requested change."),
	];
	parent.continuations = [
		"switch": ContinuationDef("review", true, WorktreeMode.inherit, "",
			"Continue in the same session."),
		"handoff": ContinuationDef("verify", false, WorktreeMode.inherit, "",
			"Start verification in a fresh session."),
	];

	TaskTypeDef implement;
	implement.name = "implement";
	implement.agent_description = "Write the code change.";
	implement.tool_guidance = "Edit files and return a clean diff.";

	TaskTypeDef review;
	review.name = "review";
	review.agent_description = "Review the implementation carefully.";
	review.tool_guidance = "Focus on defects first.";

	TaskTypeDef verify;
	verify.name = "verify";
	verify.agent_description = "Run the verification steps.";
	verify.tool_guidance = "Report failures precisely.";

	auto types = [parent, implement, review, verify];

	auto creatable = formatCompactCreatableTaskTypeToolSummary(types, "parent");
	assert(creatable == "- execute\n\n" ~ compactToolGuidanceNote, creatable);
	assert(!creatable.canFind("Write the code change."), creatable);
	assert(!creatable.canFind("Edit files and return a clean diff."), creatable);

	auto switchModes = formatCompactSwitchModeToolSummary(types, "parent");
	assert(switchModes == "- switch\n\n" ~ compactToolGuidanceNote, switchModes);
	assert(!switchModes.canFind("Review the implementation carefully."), switchModes);
	assert(!switchModes.canFind("Focus on defects first."), switchModes);

	auto handoffs = formatCompactHandoffToolSummary(types, "parent");
	assert(handoffs == "- handoff\n\n" ~ compactToolGuidanceNote, handoffs);
	assert(!handoffs.canFind("Run the verification steps."), handoffs);
	assert(!handoffs.canFind("Report failures precisely."), handoffs);
}

unittest
{
	enum createSubTasksHeading = "## Create Sub-Tasks\n\n";
	auto expectedCreateSubTasksPolicy =
		"Every child starts a fresh session and does not inherit this conversation or "
		~ "any other task's conversation. Make each Task prompt self-contained with all "
		~ "necessary context, including requirements, relevant findings and artifact paths, "
		~ "constraints, and completion criteria.\n\n"
		~ "Do not redo or reassign work already covered by a live child; give intentionally "
		~ "overlapping children distinct purposes. Use child results without repeating their "
		~ "work by default; review or independently verify them when the workflow, uncertainty, "
		~ "or risk warrants it.\n\n"
		~ "Sub-tasks that inherit your worktree take turns with you in it. They start when you wait in a CyDo "
		~ "call or end your turn. You continue when they wait or finish. Finish your edits before delegating "
		~ "to one. Use forked sub-tasks such as spike or verify for checks that should run in parallel. "
		~ "A tool that waits for output from a sub-task sharing your worktree can prevent it from starting.\n\n"
		~ "Example: you wait in Task for tasks 12 and 13 and in a parallel Ask (qid=40) to task 9. "
		~ "Task 13 asks you two questions and task 9 replies. Both calls return together. Task has "
		~ "`result: {tasks: [12, 13], status: \"in_progress\"}` and questions 41 and 42 in `events`. Ask has the reply to "
		~ "qid=40. Do not create tasks 12 and 13 again. Answer 41 returns `delivered` because you still owe 42. "
		~ "Answer 42 waits for tasks 12 and 13 and returns with the next event." ~ "\n\n";

	TaskTypeDef parent;
	parent.name = "parent";
	parent.creatable_tasks = [
		CreatableTaskDef("execute", "implement", WorktreeMode.inherit, "", "",
			"Implement the requested change."),
	];
	parent.continuations = [
		"switch": ContinuationDef("review", true, WorktreeMode.inherit, "",
			"Continue in the same session."),
		"handoff": ContinuationDef("verify", false, WorktreeMode.inherit, "",
			"Start verification in a fresh session."),
	];

	TaskTypeDef implement;
	implement.name = "implement";
	implement.agent_description = "Write the code change.";
	implement.tool_guidance = "Edit files and return a clean diff.";

	TaskTypeDef review;
	review.name = "review";
	review.agent_description = "Review the implementation carefully.";
	review.tool_guidance = "Focus on defects first.";

	TaskTypeDef verify;
	verify.name = "verify";
	verify.agent_description = "Run the verification steps.";
	verify.tool_guidance = "Report failures precisely.";

	TaskTypeDef sparseParent;
	sparseParent.name = "sparse-parent";
	sparseParent.creatable_tasks = [
		CreatableTaskDef("bare", "sparse-child", WorktreeMode.inherit, "", "", ""),
	];

	TaskTypeDef sparseChild;
	sparseChild.name = "sparse-child";

	TaskTypeDef continuationOnly;
	continuationOnly.name = "continuation-only";
	continuationOnly.continuations = [
		"continue": ContinuationDef("continuation-target", true,
			WorktreeMode.inherit, "", ""),
	];

	TaskTypeDef continuationTarget;
	continuationTarget.name = "continuation-target";

	TaskTypeDef noOutgoing;
	noOutgoing.name = "no-outgoing";

	auto types = [parent, implement, review, verify, sparseParent, sparseChild,
		continuationOnly, continuationTarget, noOutgoing];
	foreach (ref def; types)
	{
		if (def.creatable_tasks.length == 0)
			continue;

		auto generated = formatGeneratedTaskGuidance(types, def.name);
		auto expectedSectionStart = createSubTasksHeading
			~ expectedCreateSubTasksPolicy ~ "### Task";
		assert(generated.length >= expectedSectionStart.length, generated);
		assert(generated[0 .. expectedSectionStart.length] == expectedSectionStart,
			generated);

		auto renderedPolicy = generated[createSubTasksHeading.length ..
			createSubTasksHeading.length + expectedCreateSubTasksPolicy.length];
		assert(renderedPolicy == expectedCreateSubTasksPolicy, generated);
		assert(!renderedPolicy.canFind("If the harness restarts"), renderedPolicy);
		assert(!renderedPolicy.canFind("Accepted multi-task batches"), renderedPolicy);
		assert(!renderedPolicy.canFind("After this session exits"), renderedPolicy);
	}

	auto guidance = formatGeneratedTaskGuidance(types, "parent");
	assert(guidance.canFind("## Create Sub-Tasks"), guidance);
	assert(guidance.canFind("### Task `execute`"), guidance);
	assert(guidance.canFind("Target task type: `implement`"), guidance);
	assert(guidance.canFind("Write the code change."), guidance);
	assert(guidance.canFind("Edit files and return a clean diff."), guidance);
	assert(guidance.canFind("## Switch Modes"), guidance);
	assert(guidance.canFind("### Mode `switch`"), guidance);
	assert(guidance.canFind("Review the implementation carefully."), guidance);
	assert(guidance.canFind("Focus on defects first."), guidance);
	assert(guidance.canFind("## Handoffs"), guidance);
	assert(guidance.canFind("### Handoff `handoff`"), guidance);
	assert(guidance.canFind("Run the verification steps."), guidance);
	assert(guidance.canFind("Report failures precisely."), guidance);

	auto sparseGuidance = formatGeneratedTaskGuidance(types, "sparse-parent");
	assert(sparseGuidance.canFind("### Task `bare`"), sparseGuidance);
	assert(sparseGuidance.canFind("Target task type: `sparse-child`"), sparseGuidance);

	auto continuationGuidance = formatGeneratedTaskGuidance(types, "continuation-only");
	assert(continuationGuidance.canFind("## Switch Modes"), continuationGuidance);
	assert(continuationGuidance.canFind("### Mode `continue`"), continuationGuidance);
	assert(!continuationGuidance.canFind("## Create Sub-Tasks"), continuationGuidance);
	assert(!continuationGuidance.canFind("## Handoffs"), continuationGuidance);

	assert(formatGeneratedTaskGuidance(types, "no-outgoing") == "");
}

unittest // formatGeneratedTaskGuidance appends the sub-task note based on audience and creatable targets.
{
	TaskTypeDef childListed;
	childListed.name = "child_listed";
	TaskTypeDef childUnlisted;
	childUnlisted.name = "child_unlisted";

	TaskTypeDef callerWithListedChild;
	callerWithListedChild.name = "caller_listed";
	callerWithListedChild.creatable_tasks = [CreatableTaskDef("sub", "child_listed")];

	TaskTypeDef callerWithUnlistedChild;
	callerWithUnlistedChild.name = "caller_unlisted";
	callerWithUnlistedChild.creatable_tasks = [CreatableTaskDef("sub", "child_unlisted")];

	auto types = [callerWithListedChild, callerWithUnlistedChild, childListed, childUnlisted];
	auto listSingleton = SingletonDef("desk", "role", "", "",
		SingletonAudience(SingletonAudience.Kind.types, ["caller_listed", "caller_unlisted", "child_listed"]),
		"Help with desk tasks.");
	auto interactiveSingleton = SingletonDef("inter", "role", "", "",
		SingletonAudience.interactive, "Interactive only.");
	auto allSingleton = SingletonDef("every", "role", "", "",
		SingletonAudience.all, "Everyone.");

	auto gListed = formatGeneratedTaskGuidance(types, "caller_listed", [listSingleton]);
	assert(gListed.canFind("Help with desk tasks.\n"), gListed);
	assert(!gListed.canFind("Your sub-tasks cannot send to it."), gListed);

	auto gUnlisted = formatGeneratedTaskGuidance(types, "caller_unlisted", [listSingleton]);
	assert(gUnlisted.canFind("Help with desk tasks. Your sub-tasks cannot send to it.\n"), gUnlisted);

	auto gInter = formatGeneratedTaskGuidance(types, "caller_listed", [interactiveSingleton]);
	assert(gInter.canFind("Interactive only. Your sub-tasks cannot send to it.\n"), gInter);

	auto gAll = formatGeneratedTaskGuidance(types, "caller_listed", [allSingleton]);
	assert(gAll.canFind("Everyone.\n") && !gAll.canFind("Your sub-tasks cannot send to it."), gAll);
}

unittest // Steward singletons parse, demote via overlay, validate, and render guidance and compact summaries.
{
	import std.exception : collectException;
	import std.file : mkdirRecurse, write;
	import std.path : buildPath;

	// Loader & overlay demotion.
	auto base = TaskTypeLayerSource("base.yaml",
		"task_types:\n  role: {}\n  caller: {}\n"
		~ "singletons:\n  docs:\n    task_type: role\n    prompt_template: p.md\n"
		~ "    title: Docs\n    offered_to: [caller]\n    steward_domain: \"  User docs.\\n  More details.  \"\n");
	auto loaded = composeTaskTypeLayers([base]);
	auto docs = loaded.singletons.byName("docs");
	assert(docs !is null && docs.isSteward);

	auto demotedNoDesc = composeTaskTypeLayers([
		base,
		TaskTypeLayerSource("overlay.yaml", "singletons:\n  docs:\n    steward_domain: \"\"\n"),
	]);
	assert(!demotedNoDesc.singletons.byName("docs").isSteward);
	auto demotedNoDescErrs = validateTaskTypes(demotedNoDesc.types, demotedNoDesc.entryPoints,
		demotedNoDesc.singletons, (string name) => [name]);
	assert(demotedNoDescErrs.canFind("singleton 'docs' has no description"), demotedNoDescErrs.join("\n"));

	auto demotedWithDesc = composeTaskTypeLayers([
		base,
		TaskTypeLayerSource("overlay.yaml",
			"singletons:\n  docs:\n    steward_domain: \"\"\n    description: Ordinary docs desk.\n"),
	]);
	assert(!demotedWithDesc.singletons.byName("docs").isSteward);
	auto demotedWithDescErrs = validateTaskTypes(demotedWithDesc.types, demotedWithDesc.entryPoints,
		demotedWithDesc.singletons, (string name) => [name]);
	assert(demotedWithDescErrs.length == 0, demotedWithDescErrs.join("\n"));

	// Validator rules.
	TaskTypeDef role;
	role.name = "role";
	TaskTypeDef caller;
	caller.name = "caller";
	auto stewardNoDesc = SingletonDef("docs", "role", "p.md", "Docs", SingletonAudience.all, "", "Docs domain.");
	assert(validateTaskTypes([role, caller], [], [stewardNoDesc], (string name) => [name]).length == 0);

	auto ordinaryNoDesc = SingletonDef("desk", "role", "p.md", "Desk", SingletonAudience.all, "", "");
	auto ordinaryErrs = validateTaskTypes([role, caller], [], [ordinaryNoDesc], (string name) => [name]);
	assert(ordinaryErrs.canFind("singleton 'desk' has no description"), ordinaryErrs.join("\n"));

	auto blankDomain = SingletonDef("blank", "role", "p.md", "Blank", SingletonAudience.all, "", "  ");
	auto blankErrs = validateTaskTypes([role, caller], [], [blankDomain], (string name) => [name]);
	assert(blankErrs.canFind("singleton 'blank' has blank steward_domain"), blankErrs.join("\n"));

	// formatCompactSingletonToolSummary uses the first domain line for stewards.
	auto s1 = SingletonDef("docs", "role", "", "", SingletonAudience(SingletonAudience.Kind.types, ["caller"]),
		"", "  User docs.\nSecond line.  ");
	auto s2 = SingletonDef("security", "role", "", "", SingletonAudience.all,
		"Extra instructions.", "Security domain.");
	auto ordinary = SingletonDef("integrator", "role", "", "", SingletonAudience.interactive,
		"Lands commits.\nDetails.");
	auto compact = formatCompactSingletonToolSummary([ordinary, s1, s2]);
	assert(compact == "- integrator: Lands commits.\n- docs: steward — User docs.\n- security: steward — Security domain.", compact);

	// formatGeneratedTaskGuidance splits ## Singletons and ## Stewards in config order.
	auto guidance = formatGeneratedTaskGuidance([role, caller], "caller", [ordinary, s1, s2], "Workflow body.");
	assert(guidance == "## Singletons\n\n"
		~ "### integrator\n\nLands commits.\nDetails. Your sub-tasks cannot send to it.\n\n"
		~ "## Stewards\n\nWorkflow body.\n\n"
		~ "### docs\n\nUser docs.\nSecond line.\n\nYour sub-tasks cannot send to it.\n\n"
		~ "### security\n\nSecurity domain.\n\nExtra instructions.\n", guidance);

	// Steward domain ending in a fenced code block keeps the audience note in its own paragraph.
	auto fenced = SingletonDef("fenced", "role", "", "", SingletonAudience(SingletonAudience.Kind.types, ["caller"]),
		"", "Example:\n```\ncode\n```");
	auto fencedGuidance = formatGeneratedTaskGuidance([role, caller], "caller", [fenced], "Workflow.");
	assert(fencedGuidance.canFind("\n```\n\nYour sub-tasks cannot send to it.\n"), fencedGuidance);
	assert(!fencedGuidance.canFind("``` Your sub-tasks"), fencedGuidance);

	// buildTaskGuidancePromptVars & loadTaskTypeSystemPrompt: stewards var, missing file error, override.
	auto scratch = TestDir("stewards");
	auto baseDir = buildPath(scratch.path, "base");
	auto userDir = buildPath(scratch.path, "user");
	mkdirRecurse(buildPath(baseDir, "system_prompts"));
	mkdirRecurse(buildPath(userDir, "system_prompts"));
	write(buildPath(baseDir, "system_prompts", "master.md"), "{{role_prompt}}\n{{generated_guidance}}");
	write(buildPath(baseDir, "system_prompts", "role.md"), "Role{% if stewards %} HAS_STEWARDS{% endif %}");

	caller.system_prompt_template = "system_prompts/role.md";

	// No stewards: stewards.md is absent and nothing throws; stewards var is "".
	auto noStewardVars = buildTaskGuidancePromptVars([role, caller], "caller", [ordinary], TaskAudience.agentic, false, [baseDir]);
	assert(noStewardVars["stewards"] == "");
	auto renderedNoStewards = loadTaskTypeSystemPrompt(caller, [role, caller], "caller", [baseDir],
		TaskAudience.agentic, false, "", null, [ordinary]);
	assert(!renderedNoStewards.canFind("HAS_STEWARDS") && !renderedNoStewards.canFind("## Stewards"), renderedNoStewards);

	// Stewards offered but stewards.md missing: throws PromptConfigException naming the file.
	auto missingErr = collectException!PromptConfigException(
		loadTaskTypeSystemPrompt(caller, [role, caller], "caller", [baseDir], TaskAudience.agentic, false, "", null, [s1]));
	assert(missingErr !is null && missingErr.msg.canFind("system_prompts/stewards.md"),
		missingErr is null ? "expected PromptConfigException" : missingErr.msg);

	// Shipped stewards.md present: renders workflow and sets stewards == "true".
	write(buildPath(baseDir, "system_prompts", "stewards.md"), "Shipped steward workflow.");
	auto stewardVars = buildTaskGuidancePromptVars([role, caller], "caller", [s1], TaskAudience.agentic, false, [baseDir]);
	assert(stewardVars["stewards"] == "true");
	auto renderedWithSteward = loadTaskTypeSystemPrompt(caller, [role, caller], "caller", [baseDir],
		TaskAudience.agentic, false, "", null, [s1]);
	assert(renderedWithSteward.canFind("Role HAS_STEWARDS"), renderedWithSteward);
	assert(renderedWithSteward.canFind("Shipped steward workflow."), renderedWithSteward);

	// Higher dir override replaces shipped stewards.md and renders template variables/conditionals.
	write(buildPath(userDir, "system_prompts", "stewards.md"),
		"User steward workflow{% if interactive %} (interactive){% endif %} dir={{output_dir}}.");
	auto renderedOverride = loadTaskTypeSystemPrompt(caller, [role, caller], "caller", [userDir, baseDir],
		TaskAudience.userFacing, false, "/tmp/task/output.md", null, [s1]);
	assert(renderedOverride.canFind("User steward workflow (interactive) dir=/tmp/task.")
		&& !renderedOverride.canFind("{%") && !renderedOverride.canFind("{{output_dir}}")
		&& !renderedOverride.canFind("Shipped steward workflow."), renderedOverride);
}

unittest // Shipped defs with steward type and an overlay steward singleton route guidance and oversee prompt.
{
	import std.file : readText;
	import std.path : dirName;

	auto packagedPath = packagedTaskTypesPath();
	auto defsDir = dirName(packagedPath);

	// Shipped defs alone: steward type validates, no shipped type has ## Stewards.
	auto shipped = loadTaskTypes(packagedPath);
	assert(shipped.types.byName("steward") !is null);
	auto shippedErrors = validateTaskTypes(shipped.types, shipped.entryPoints, shipped.singletons,
		(string name) => [name], [defsDir]);
	assert(shippedErrors.length == 0, shippedErrors.join("\n"));
	foreach (ref def; shipped.types)
	{
		auto offered = singletonsOfferedTo(shipped.types, shipped.entryPoints, shipped.singletons, def.name);
		auto vars = buildTaskGuidancePromptVars(shipped.types, def.name, offered, TaskAudience.agentic, false, [defsDir]);
		assert(!vars["generated_guidance"].canFind("## Stewards"), def.name);
	}

	auto overseeWithout = loadTaskTypeSystemPrompt(*shipped.types.byName("oversee"), shipped.types,
		"oversee", [defsDir], TaskAudience.agentic, false, "/tmp/out/output.md", null,
		singletonsOfferedTo(shipped.types, shipped.entryPoints, shipped.singletons, "oversee"));
	assert(!overseeWithout.canFind("Consult stewards"), overseeWithout);
	assert(overseeWithout.canFind("Your only levers are sub-tasks and Ask."), overseeWithout);

	// With docs_steward overlay on task_type: steward, offered_to: [plan_mode, oversee].
	auto withSteward = composeTaskTypeLayers([
		TaskTypeLayerSource(packagedPath, readText(packagedPath)),
		TaskTypeLayerSource("overlay.yaml",
			"singletons:\n"
			~ "  docs_steward:\n"
			~ "    task_type: steward\n"
			~ "    prompt_template: prompts/steward.md\n"
			~ "    title: Documentation steward\n"
			~ "    offered_to: [plan_mode, oversee]\n"
			~ "    steward_domain: User-facing documentation.\n"),
	]);
	auto overlayErrors = validateTaskTypes(withSteward.types, withSteward.entryPoints,
		withSteward.singletons, (string name) => [name], [defsDir]);
	assert(overlayErrors.length == 0, overlayErrors.join("\n"));

	foreach (included; ["plan_mode", "oversee"])
	{
		auto offered = singletonsOfferedTo(withSteward.types, withSteward.entryPoints,
			withSteward.singletons, included);
		auto vars = buildTaskGuidancePromptVars(withSteward.types, included, offered, TaskAudience.agentic, false, [defsDir]);
		assert(vars["generated_guidance"].canFind("## Stewards")
			&& vars["generated_guidance"].canFind("### docs_steward"), included);
	}

	foreach (excluded; ["conversation", "write_mode", "isolated", "decompose", "plan",
		"implement", "review", "verify", "integrator", "steward"])
	{
		auto offered = singletonsOfferedTo(withSteward.types, withSteward.entryPoints,
			withSteward.singletons, excluded);
		auto vars = buildTaskGuidancePromptVars(withSteward.types, excluded, offered, TaskAudience.agentic, false, [defsDir]);
		assert(!vars["generated_guidance"].canFind("## Stewards"), excluded);
	}

	auto overseeWith = loadTaskTypeSystemPrompt(*withSteward.types.byName("oversee"), withSteward.types,
		"oversee", [defsDir], TaskAudience.agentic, false, "/tmp/out/output.md", null,
		singletonsOfferedTo(withSteward.types, withSteward.entryPoints, withSteward.singletons, "oversee"));
	import std.string : indexOf;
	assert(overseeWith.canFind("Consult stewards") && overseeWith.canFind("steward follow-ups"), overseeWith);
	assert(overseeWith.canFind("Your only levers are sub-tasks, Ask, and\n  Request (to stewards)."), overseeWith);
	auto failIdx = overseeWith.indexOf("If either flags issues");
	auto consultIdx = overseeWith.indexOf("4a. **Consult stewards**");
	assert(failIdx >= 0 && consultIdx >= 0 && failIdx < consultIdx, overseeWith);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;

	auto scratch = TestDir("tt");
	auto tmp = buildPath(scratch.path, "cydo-test-loadsystemprompt-master");
	scope (exit) { if (exists(tmp)) rmdirRecurse(tmp); }
	mkdirRecurse(buildPath(tmp, "system_prompts"));

	write(buildPath(tmp, "system_prompts", "role.md"),
		"Role prompt {{custom}} {{output_file}}");
	write(buildPath(tmp, "system_prompts", "master.md"),
		"MASTER\n{{role_prompt}}\nGUIDE\n{{generated_guidance}}\nDIR {{output_dir}}");

	TaskTypeDef def;
	def.name = "implement";
	def.system_prompt_template = "system_prompts/role.md";

	TaskTypeDef parent;
	parent.name = "parent";
	parent.creatable_tasks = [
		CreatableTaskDef("execute", "implement", WorktreeMode.inherit, "", "",
			"Implement the requested change."),
	];

	auto rendered = loadTaskTypeSystemPrompt(def, [parent, def], "parent", [tmp], TaskAudience.agentic, false,
		buildPath(tmp, "out", "result.md"), ["custom": "value"]);
	assert(rendered.canFind("MASTER"), rendered);
	assert(rendered.canFind("Role prompt value"), rendered);
	assert(rendered.canFind("### Task `execute`"), rendered);
	assert(rendered.canFind("Target task type: `implement`"), rendered);
	assert(rendered.canFind(buildPath(tmp, "out")), rendered);
}

unittest // The shipped master renders sections in order and teaches suggestion tags only when both flags are set.
{
	import std.file : readText;
	import std.path : dirName;
	import std.string : endsWith, indexOf, startsWith;
	import std.typecons : tuple;

	auto config = loadTaskTypes(packagedTaskTypesPath());
	auto defsDir = dirName(packagedTaskTypesPath());
	auto def = *config.types.byName("plan");
	auto output = "/tmp/result.md";
	auto role = substituteVars(readText(buildPath(defsDir, def.system_prompt_template)),
		["output_file": output, "output_dir": dirName(output)]);

	auto enabled = loadTaskTypeSystemPrompt(def, config.types, def.name, [defsDir], TaskAudience.userFacing, true, output);
	assert(enabled.startsWith(role.strip), enabled);
	assert(!enabled.canFind("\n\n\n"), enabled);
	assert(enabled.endsWith("\n") && !enabled.endsWith("\n\n"), enabled);
	assert(enabled.canFind("<suggestion>dispatch this as a sub-task</suggestion>"), enabled);

	auto guidancePos = enabled.indexOf("## CyDo Task And Tool Guidance");
	auto filesPos = enabled.indexOf("## Linking Local Files");
	auto commitsPos = enabled.indexOf("## Referring to Commits");
	auto tasksPos = enabled.indexOf("## Referring to CyDo Tasks");
	auto suggestionsBoundary = enabled.indexOf("\n\n## Suggesting Replies");
	assert(guidancePos > 0 && filesPos > guidancePos && commitsPos > filesPos
		&& tasksPos > commitsPos && suggestionsBoundary > tasksPos, enabled);

	auto expectedDisabled = enabled[0 .. suggestionsBoundary] ~ "\n";
	assert(!expectedDisabled.canFind("## Suggesting Replies"), expectedDisabled);
	assert(!expectedDisabled.canFind("<suggestion"), expectedDisabled);
	foreach (flags; [tuple(TaskAudience.agentic, true), tuple(TaskAudience.userFacing, false),
		tuple(TaskAudience.agentic, false)])
	{
		auto disabled = loadTaskTypeSystemPrompt(def, config.types, def.name, [defsDir],
			flags[0], flags[1], output);
		assert(disabled == expectedDisabled, disabled);
	}
}

@("Blank renders shipped guidance and respects the suggestion flags")
unittest
{
	import std.path : dirName;
	import std.string : startsWith;

	auto path = packagedTaskTypesPath();
	auto catalog = loadTaskTypes(path);
	auto def = *catalog.types.byName("blank");
	assert(def.system_prompt_template.length == 0);
	auto offered = singletonsOfferedTo(catalog.types, catalog.entryPoints, catalog.singletons, def.name);
	assert(offered.length > 0);

	foreach (singletons; [offered, null])
		foreach (interactive; [false, true])
			foreach (suggestions; [false, true])
			{
				auto rendered = loadTaskTypeSystemPrompt(def, catalog.types, def.name, [dirName(path)],
					interactive ? TaskAudience.userFacing : TaskAudience.agentic, suggestions,
					singletons: singletons);
				auto firstHeading = singletons.length > 0
					? "## CyDo Task And Tool Guidance" : "## Linking Local Files";
				assert(rendered.startsWith(firstHeading), rendered);
				assert(!rendered.canFind("\n\n\n"), rendered);
				assert(rendered.canFind("## Linking Local Files"), rendered);
				assert(rendered.canFind("## Referring to Commits"), rendered);
				assert(rendered.canFind("## Referring to CyDo Tasks"), rendered);
				assert(rendered.canFind("## Suggesting Replies") == (interactive && suggestions), rendered);
			}
}

@("A missing configured role fails unless an explicit empty role replaces it")
unittest
{
	import std.exception : collectException;
	import std.file : mkdirRecurse, write;

	auto scratch = TestDir("prompt-role");
	auto masterDir = buildPath(scratch.path, "system_prompts");
	mkdirRecurse(masterDir);
	write(buildPath(masterDir, "master.md"), "Master: {{ role_prompt }}");
	auto def = TaskTypeDef(name: "worker", system_prompt_template: "missing.md");
	auto dirs = [scratch.path];

	auto error = collectException!PromptConfigException(
		loadTaskTypeSystemPrompt(def, [def], def.name, dirs, TaskAudience.agentic, false));
	assert(error !is null);
	assert(error.msg.canFind(def.system_prompt_template), error.msg);

	auto rendered = loadTaskTypeSystemPrompt(def, [def], def.name, dirs, TaskAudience.agentic, false,
		sourceOverride: Nullable!string(""));
	assert(rendered == "Master: ", rendered);
}

unittest // The shipped master omits the guidance heading when generated_guidance is empty.
{
	import std.file : readText;
	import std.path : dirName;

	auto config = loadTaskTypes(packagedTaskTypesPath());
	auto defsDir = dirName(packagedTaskTypesPath());
	auto def = *config.types.byName("integrator");
	assert(formatGeneratedTaskGuidance(config.types, def.name).length == 0);

	auto output = "/tmp/result.md";
	auto role = substituteVars(readText(buildPath(defsDir, def.system_prompt_template)),
		["output_file": output, "output_dir": dirName(output)]).strip;
	auto expected = [
		role,
		readText(buildPath(defsDir, "system_prompts", "master", "local_files.md")).strip,
		readText(buildPath(defsDir, "system_prompts", "master", "commits.md")).strip,
		readText(buildPath(defsDir, "system_prompts", "master", "task_links.md")).strip,
	].join("\n\n") ~ "\n";

	auto rendered = loadTaskTypeSystemPrompt(def, config.types, def.name, [defsDir], TaskAudience.agentic, false, output);
	assert(rendered == expected, rendered);
	assert(!rendered.canFind("## CyDo Task And Tool Guidance"), rendered);
}

unittest // Master sections support layered overrides, nested includes, and fail-fast validation.
{
	import std.exception : collectException;
	import std.file : mkdirRecurse, readText, write;
	import std.path : dirName;

	auto overlay = TestDir("prompt-sections");
	auto defsDir = dirName(packagedTaskTypesPath());
	auto dirs = [overlay.path, defsDir];
	auto commitsPath = buildPath(overlay.path, "system_prompts", "master", "commits.md");
	mkdirRecurse(dirName(commitsPath));

	auto def = TaskTypeDef(name: "custom", system_prompt_template: "role.md");
	write(buildPath(overlay.path, "role.md"), "Role text\n");
	string render(string guidance = "")
	{
		return loadTaskTypeSystemPrompt(def, [def], def.name, dirs, TaskAudience.userFacing, false,
			extraVars: ["generated_guidance": guidance]);
	}

	auto localFiles = readText(buildPath(defsDir, "system_prompts", "master", "local_files.md")).strip;
	auto commits = readText(buildPath(defsDir, "system_prompts", "master", "commits.md")).strip;
	auto taskLinks = readText(buildPath(defsDir, "system_prompts", "master", "task_links.md")).strip;
	assert(render() == ["Role text", localFiles, commits, taskLinks].join("\n\n") ~ "\n");

	// Empty section override removes only that section with no triple newline.
	write(commitsPath, "");
	assert(render() == ["Role text", localFiles, taskLinks].join("\n\n") ~ "\n");

	// {{ default }} extends the shipped section.
	write(commitsPath, "{{ default }}\nExtra commit rule.");
	assert(render() == ["Role text", localFiles, commits ~ "\n\nExtra commit rule.", taskLinks].join("\n\n") ~ "\n");

	// Nested include_prompt renders with the same variables.
	write(commitsPath, `{{ include_prompt("nested.md") }}`);
	write(buildPath(overlay.path, "nested.md"), "Nested: {{ role_prompt | trim }}");
	assert(render() == ["Role text", localFiles, "Nested: Role text", taskLinks].join("\n\n") ~ "\n");

	// Missing include fails fast and lists every searched path.
	write(commitsPath, `{{ include_prompt("absent.md") }}`);
	auto missingErr = collectException!PromptConfigException(render());
	assert(missingErr !is null);
	foreach (dir; dirs)
		assert(missingErr.msg.canFind(buildPath(dir, "absent.md")), missingErr.msg);

	// Self-inclusion is rejected as recursive.
	write(commitsPath, `{{ include_prompt("system_prompts/master/commits.md") }}`);
	auto recursiveErr = collectException!PromptConfigException(render());
	assert(recursiveErr !is null && recursiveErr.msg.canFind("Recursive prompt include"),
		recursiveErr is null ? "no exception" : recursiveErr.msg);

	// Parent traversal and absolute paths are rejected.
	foreach (badPath; ["../x.md", "/etc/hosts"])
	{
		write(commitsPath, `{{ include_prompt("` ~ badPath ~ `") }}`);
		auto pathErr = collectException!PromptConfigException(render());
		assert(pathErr !is null && pathErr.msg.canFind("Invalid prompt template path"),
			pathErr is null ? "no exception for " ~ badPath : pathErr.msg);
	}

	// Unknown variable inside a section throws.
	write(commitsPath, "{{ nonexistent_section_var }}");
	auto varErr = collectException!PromptConfigException(render());
	assert(varErr !is null && varErr.msg.canFind("Unknown template variable"),
		varErr is null ? "no exception" : varErr.msg);

	// Malformed numeric literal inside an included section normalizes to PromptConfigException.
	write(commitsPath, "{{ 99999999999999999999 }}");
	auto overflowErr = collectException!PromptConfigException(render());
	assert(overflowErr !is null && overflowErr.msg.canFind("Invalid numeric literal"),
		overflowErr is null ? "no exception" : overflowErr.msg);
}

unittest // The shipped master renders the status section only for a supplied path.
{
	import std.path : dirName;

	auto config = loadTaskTypes(packagedTaskTypesPath());
	auto def = *config.types.byName("plan");
	auto dirs = [dirName(packagedTaskTypesPath())];
	auto taskDir = TestDir("status-master");
	auto path = buildPath(taskDir.path, "STATUS.md");

	auto enabled = loadTaskTypeSystemPrompt(def, config.types, def.name, dirs, TaskAudience.agentic, false,
		outputFile: buildPath(dirName(path), "output.md"), statusFile: path);
	assert(enabled.canFind("## Status File\n\nKeep a short Markdown status in `" ~ path ~ "`"), enabled);

	auto disabled = loadTaskTypeSystemPrompt(def, config.types, def.name, dirs, TaskAudience.agentic, false,
		outputFile: buildPath(dirName(path), "output.md"), statusFile: "");
	assert(!disabled.canFind("## Status File") && !disabled.canFind(path), disabled);
}

unittest // A project's status section replaces the shipped section in the shared master.
{
	import std.file : mkdirRecurse, write;
	import std.path : dirName;

	auto project = TestDir("status-prompt");
	auto projectDefs = buildPath(project.path, ".cydo", "defs");
	auto section = buildPath(projectDefs, "system_prompts", "master", "status_file.md");
	mkdirRecurse(dirName(section));
	write(section, `{% if status_file %}Project progress goes in {{ status_file }}.{% endif %}`);

	auto config = loadTaskTypes(packagedTaskTypesPath());
	auto def = *config.types.byName("plan");
	auto dirs = [projectDefs, dirName(packagedTaskTypesPath())];
	auto path = buildPath(project.path, "STATUS.md");
	auto rendered = loadTaskTypeSystemPrompt(def, config.types, def.name, dirs, TaskAudience.agentic, false,
		outputFile: buildPath(dirName(path), "output.md"), statusFile: path);
	assert(rendered.canFind("Project progress goes in " ~ path ~ "."), rendered);
	assert(!rendered.canFind("## Status File"), rendered);
}

unittest // System prompt role templates and master sections receive task_type.
{
	import std.array : replace;
	import std.file : mkdirRecurse, readText, write;
	import std.path : dirName;

	auto overlay = TestDir("prompt-task-type");
	auto defsDir = dirName(packagedTaskTypesPath());
	auto dirs = [overlay.path, defsDir];
	auto commitsPath = buildPath(overlay.path, "system_prompts", "master", "commits.md");
	mkdirRecurse(dirName(commitsPath));
	write(commitsPath, `{% if task_type == "plan" %}ONLY_FOR_PLAN{% endif %}`);

	auto catalog = loadTaskTypes(packagedTaskTypesPath());
	auto planDef = *catalog.types.byName("plan");
	auto reviewDef = *catalog.types.byName("review");
	auto commitsText = readText(buildPath(defsDir, "system_prompts", "master", "commits.md")).strip;

	auto planBaseline = loadTaskTypeSystemPrompt(planDef, catalog.types, planDef.name, [defsDir],
		TaskAudience.userFacing, false, "/tmp/result.md");
	auto reviewBaseline = loadTaskTypeSystemPrompt(reviewDef, catalog.types, reviewDef.name, [defsDir],
		TaskAudience.userFacing, false, "/tmp/result.md");
	assert(planBaseline.canFind("\n\n" ~ commitsText ~ "\n\n"), planBaseline);
	assert(reviewBaseline.canFind("\n\n" ~ commitsText ~ "\n\n"), reviewBaseline);

	auto planRendered = loadTaskTypeSystemPrompt(planDef, catalog.types, planDef.name, dirs,
		TaskAudience.userFacing, false, "/tmp/result.md");
	auto reviewRendered = loadTaskTypeSystemPrompt(reviewDef, catalog.types, reviewDef.name, dirs,
		TaskAudience.userFacing, false, "/tmp/result.md");
	assert(planRendered == planBaseline.replace(commitsText, "ONLY_FOR_PLAN"), planRendered);
	assert(reviewRendered == reviewBaseline.replace("\n\n" ~ commitsText, ""), reviewRendered);

	auto customDef = TaskTypeDef(name: "custom_role", system_prompt_template: "role.md");
	write(buildPath(overlay.path, "role.md"), "Role for {{ task_type }}");
	auto localFiles = readText(buildPath(defsDir, "system_prompts", "master", "local_files.md")).strip;
	auto taskLinks = readText(buildPath(defsDir, "system_prompts", "master", "task_links.md")).strip;
	auto customRendered = loadTaskTypeSystemPrompt(customDef, [customDef], customDef.name, dirs,
		TaskAudience.agentic, false);
	assert(customRendered == ["Role for custom_role", localFiles, taskLinks].join("\n\n") ~ "\n",
		customRendered);
}

unittest // Each required system prompt variable must be supplied, even if its value is empty.
{
	import std.exception : collectException;

	auto def = TaskTypeDef(name: "test");
	auto source = TaskTemplateSource(text: "Role prompt");
	foreach (missing; ["generated_guidance", "interactive", "suggestions", "stewards", "status_file",
			"singleton_session"])
	{
		auto vars = ["generated_guidance": "", "interactive": "", "suggestions": "", "stewards": "", "status_file": "",
			"singleton_session": ""];
		vars.remove(missing);
		auto error = collectException(renderSystemPromptSource(def, null, source, "", vars));
		assert(error !is null, missing);
		assert(error.msg == "Task type 'test' requires " ~ missing ~ " when loading a system prompt.", error.msg);
	}
}

@("A missing system prompt master reports the searched path")
unittest
{
	import std.exception : collectException;
	import std.file : write;

	auto scratch = TestDir("prompt-master");
	write(buildPath(scratch.path, "role.md"), "Role prompt");
	auto def = TaskTypeDef(name: "implement", system_prompt_template: "role.md");

	auto error = collectException!PromptConfigException(
		loadTaskTypeSystemPrompt(def, [def], def.name, [scratch.path], TaskAudience.agentic, false));
	assert(error !is null);
	assert(error.msg.canFind("system prompt master template"), error.msg);
	assert(error.msg.canFind(buildPath(scratch.path, "system_prompts", "master.md")), error.msg);
}

unittest
{
	auto def = TaskTypeDef(name: "worker", unsandboxed_command_execution: "maybe");
	auto errors = validateTaskTypes([def], [], [], &isKnownTestAgent);
	assert(errors.canFind!(e => e.canFind("task type 'worker': unsandboxed commands")));
}

unittest
{
	import cydo.foundation.json : jsonParse;

	auto inherited = TaskTypeDef(name: "worker", system_prompt_template: "role.md");
	inherited.read_only = true;
	inherited.allow_native_subagents = true;
	inherited.unsandboxed_command_execution = "ask";
	auto unchanged = applyTaskOverrides(inherited, TaskOverrides.init);
	assert(resolveModelClass(unchanged.model_class, "", "") == "large");
	assert(unchanged.read_only && unchanged.allow_native_subagents);
	assert(unchanged.unsandboxed_command_execution == "ask");

	auto overrides = jsonParse!TaskOverrides(
		`{"model_class":"small","read_only":false,"allow_native_subagents":false,"unsandboxed_command_execution":"no"}`);
	auto patched = applyTaskOverrides(inherited, overrides);
	assert(resolveModelClass(patched.model_class, "", "") == "small");
	assert(!patched.read_only && !patched.allow_native_subagents);
	assert(patched.unsandboxed_command_execution == "no");
	assert(patched.name == "worker");
	assert(patched.system_prompt_template == "role.md");
}

unittest
{
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.process : thisProcessID;
	import std.conv : to;

	auto scratch = TestDir("tr");
	auto root = scratch.path;
	write(buildPath(root, "prompt.md"), "task {{ description }}");
	write(buildPath(root, "edge.md"), "edge {{ description }}");
	write(buildPath(root, "role.md"), "base role");
	auto type = TaskTypeDef(system_prompt_template: "role.md");

	auto vars = ["description": "description"];
	auto prompt = resolvePromptSource(type, [root], "prompt.md", Nullable!string("before {{ default }} after"));
	assert(renderTaskTemplate(prompt, vars) == "before task description after");
	assert(renderTaskTemplate(resolvePromptSource(type, [root], "edge.md",
		Nullable!string("{{ default }}")), vars) == "edge description");
	assert(renderTaskTemplate(resolveSystemPromptSource(type, [root],
		Nullable!string("before {{ default }} after")), vars) == "before base role after");

	foreach (placeholder; ["{{default}}", "{{  default  }}"])
	{
		auto amendment = Nullable!string("before " ~ placeholder);
		assert(renderTaskTemplate(resolvePromptSource(type, [root], "prompt.md", amendment), vars)
			== "before task description");
		assert(renderTaskTemplate(resolveSystemPromptSource(type, [root], amendment), vars)
			== "before base role");

		import std.exception : assertThrown;
		assertThrown!ConfigFileException(resolvePromptSource(type, [], "prompt.md", amendment));
		assertThrown!ConfigFileException(resolveSystemPromptSource(type, [], amendment));
	}

	foreach (i, text; [`{{ "{{ default }}" }}`, `{# {{ default }} #}replacement`])
	{
		auto source = Nullable!string(text);
		auto expected = ["{{ default }}", "replacement"][i];
		foreach (dirs; [cast(string[]) null, [root]])
		{
			auto first = resolvePromptSource(type, dirs, "prompt.md", source);
			auto role = resolveSystemPromptSource(type, dirs, source);
			assert(first.inherited is null && role.inherited is null);
			assert(renderTaskTemplate(first, vars) == expected);
			assert(renderTaskTemplate(role, vars) == expected);
		}
	}

	import std.exception : assertThrown;
	auto filtered = Nullable!string("{{ default | upper }}");
	assert(renderTaskTemplate(resolvePromptSource(type, [root], "prompt.md", filtered), vars) == "TASK DESCRIPTION");
	assert(renderTaskTemplate(resolveSystemPromptSource(type, [root], filtered), vars) == "BASE ROLE");
	assertThrown!ConfigFileException(resolvePromptSource(type, [], "prompt.md", filtered));
	assertThrown!ConfigFileException(resolveSystemPromptSource(type, [], filtered));

	enum replacement = "replacement {{ output_file }}";
	assert(resolvePromptSource(type, [], "", Nullable!string(replacement)).text == replacement);
	assert(resolveSystemPromptSource(type, [], Nullable!string(replacement)).text == replacement);

	auto source = resolvePromptSource(type, [root], "",
		Nullable!string(`{{ read_file(path) }}`));
	vars["path"] = buildPath(root, "role.md");
	assert(renderTaskTemplate(source, vars) == "base role");

	import std.exception : collectException;
	auto inclusion = Nullable!string(`{% include "` ~ vars["path"] ~ `" %}`);
	auto includeError = collectException!ConfigFileException(resolvePromptSource(type, [root], "", inclusion));
	assert(includeError !is null);
	assert(includeError.msg.canFind("`include` is disabled: templates cannot load files"), includeError.msg);

	auto base = buildPath(root, "base.md");
	write(base, "{% block role %}base role{% endblock %}");
	auto extension = "{% extends '" ~ base ~ "' %}{% block role %}{{ super() }} extended{% endblock %}";
	auto extendsError = collectException!ConfigFileException(
		resolveSystemPromptSource(type, [root], Nullable!string(extension)));
	assert(extendsError !is null);
	assert(extendsError.msg.canFind("`extends` is disabled: templates cannot load files"), extendsError.msg);

	enum invalid = "{{ unknown_role_callable() }}";
	auto error = collectException!ConfigFileException(renderTaskTemplate(
		resolveSystemPromptSource(type, [root], Nullable!string(invalid)), vars));
	assert(error !is null && error.msg.canFind("Unknown template callable: unknown_role_callable"));

	enum skippedName = "{% if false %}{{ unused_value }}{% endif %}{{ description }}";
	write(buildPath(root, "prompt.md"), skippedName);
	write(buildPath(root, "role.md"), skippedName);
	auto skippedAmendment = Nullable!string("before {{ default }} after");
	assert(renderTaskTemplate(resolvePromptSource(type, [root], "prompt.md"), vars) == "description");
	assert(renderTaskTemplate(resolveSystemPromptSource(type, [root]), vars) == "description");
	assert(renderTaskTemplate(resolvePromptSource(type, [root], "prompt.md", skippedAmendment), vars) == "before description after");
	assert(renderTaskTemplate(resolveSystemPromptSource(type, [root], skippedAmendment), vars) == "before description after");
	auto skippedOverride = resolvePromptSource(type, [root], "prompt.md", Nullable!string(skippedName));
	auto skippedError = collectException!ConfigFileException(renderTaskTemplate(skippedOverride, vars));
	assert(skippedError !is null && skippedError.msg.canFind("Unknown template variable: unused_value"));
}

unittest // Prompt templates and overrides both expose numeric helpers.
{
	enum templateText = "{{ min(5, 2) }} {{ task_description }}";
	TaskTypeDef type;
	assert(substituteVars(templateText, ["task_description": "items"]) == "2 items");
	auto prompt = resolvePromptSource(type, [], "", Nullable!string(templateText));
	assert(renderPromptSource("items", prompt) == "2 items");
}

unittest // Invalid arithmetic and selectors fail as template render errors.
{
	import std.exception : collectException;

	auto type = TaskTypeDef(name: "worker");
	foreach (source, expected; [
		"{{ 1 // 0 }}": "Division by zero",
		"{% set data = [1] %}{{ data[{}] }}": "Mapping cannot be used as a selector",
	])
	{
		auto prompt = resolvePromptSource(type, [], "", Nullable!string(source));
		auto error = collectException!ConfigFileException(renderTaskTemplate(prompt, null));
		assert(error !is null && error.msg.canFind(expected), error is null ? source : error.msg);
	}
}

unittest // Instance settings survive a type change even if the destination is more restrictive.
{
	TaskOverrides overrides;
	overrides.model_class = "small";
	overrides.effort = "high";
	overrides.read_only = false;
	overrides.unsandboxed_command_execution = "yes";
	overrides.isolate_filesystem = false;
	overrides.isolate_processes = false;
	overrides.isolate_environment = false;

	auto destination = TaskTypeDef(read_only: true, unsandboxed_command_execution: "no");
	auto result = carryOverridesToType(overrides, destination, TaskTemplateDefaults.init, TaskTemplateDefaults.init);
	assert(result.kept == overrides);
	assert(result.dropped.length == 0);
}

unittest // Native subagents can stay enabled only on a type without creatable tasks.
{
	TaskTypeDef destination;
	TaskOverrides overrides;
	overrides.allow_native_subagents = true;
	auto allowed = carryOverridesToType(overrides, destination, TaskTemplateDefaults.init, TaskTemplateDefaults.init);
	assert(allowed.kept == overrides);
	assert(allowed.dropped.length == 0);

	destination.creatable_tasks = [
		CreatableTaskDef("execute", "implement", WorktreeMode.inherit, "", "",
			"Implement the requested change."),
	];
	auto dropped = carryOverridesToType(overrides, destination, TaskTemplateDefaults.init, TaskTemplateDefaults.init);
	assert(dropped.kept == TaskOverrides.init);
	assert(dropped.dropped == [TaskOverrideDrop("allow_native_subagents", "the new type has creatable tasks")]);

	overrides.allow_native_subagents = false;
	auto disabled = carryOverridesToType(overrides, destination, TaskTemplateDefaults.init, TaskTemplateDefaults.init);
	assert(disabled.kept == overrides);
	assert(disabled.dropped.length == 0);

	auto unset = carryOverridesToType(TaskOverrides.init, destination, TaskTemplateDefaults.init, TaskTemplateDefaults.init);
	assert(unset.kept == TaskOverrides.init);
	assert(unset.dropped.length == 0);
}

unittest // Template carry compares resolved defaults, distinguishing empty from absent.
{
	auto type = TaskTypeDef(name: "destination");
	static foreach (field; ["prompt_template", "system_prompt_template"])
	{{
		TaskOverrides overrides;
		TaskTemplateDefaults emptyDefault;
		__traits(getMember, emptyDefault, field) = "";
		TaskTemplateDefaults otherDefault;
		__traits(getMember, otherDefault, field) = "other";
		auto absent = TaskTemplateDefaults.init;

		foreach (placeholder; ["{{ default }}", "{{default}}", "{{  default  }}", "{{ default | upper }}"])
		{
			__traits(getMember, overrides, field) = "before " ~ placeholder ~ " after";
			auto kept = carryOverridesToType(overrides, type, otherDefault, emptyDefault, taskTemplateAmendments(overrides));
			assert(kept.kept == overrides && kept.dropped.length == 0, field);
			auto missing = carryOverridesToType(overrides, type, emptyDefault, absent, taskTemplateAmendments(overrides));
			assert(missing.kept == TaskOverrides.init, field);
			assert(missing.dropped == [TaskOverrideDrop(field,
				"no default " ~ field ~ " in destination to extend")], field);
		}

		foreach (replacement; ["replacement {{ output_file }}", "", `{{ "{{ default }}" }}`, `{# {{ default }} #}replacement`])
		{
			__traits(getMember, overrides, field) = replacement;
			foreach (unchanged; [absent, emptyDefault, otherDefault])
			{
				auto kept = carryOverridesToType(overrides, type, unchanged, unchanged, taskTemplateAmendments(overrides));
				assert(kept.kept == overrides && kept.dropped.length == 0, field);
			}
			foreach (changed; [absent, otherDefault])
			{
				auto dropped = carryOverridesToType(overrides, type, emptyDefault, changed, taskTemplateAmendments(overrides));
				assert(dropped.kept == TaskOverrides.init, field);
				assert(dropped.dropped == [TaskOverrideDrop(field,
					"full replacement written for a different default")], field);
			}
		}
	}}
}

unittest // Override variables are checked even along branches the render skips.
{
	import std.exception : collectException;

	auto vars = ["task_description": "", "output_file": "/tmp/output.md"];
	foreach (source; [
		"{% if task_description %}{{ unknown_variable }}{% endif %}",
		`{% if output_file == "/tmp/other.md" %}{{ unknown_variable }}{% endif %}`,
		"{% for item in [] %}{{ unknown_variable }}{% endfor %}",
		"{% macro render(value) %}{{ unknown_variable }}{% endmacro %}",
	])
	{
		auto error = collectException(validateTemplateOverride(parseTemplateOverride(source), null, vars));
		assert(error !is null && error.msg.canFind("unknown_variable"));
	}

	auto type = TaskTypeDef(name: "branch-test");
	auto noDefault = Nullable!string("{% if task_description %}{{ default }}{% endif %}");
	auto firstError = collectException!ConfigFileException(resolvePromptSource(type, null, "", noDefault));
	auto roleError = collectException!ConfigFileException(resolveSystemPromptSource(type, null, noDefault));
	assert(firstError !is null && firstError.msg.canFind("First message template"));
	assert(roleError !is null && roleError.msg.canFind("System prompt template"));

	auto role = resolveSystemPromptSource(type, null, Nullable!string(
		"{% if generated_guidance %}{{ hidden_role_variable }}{% endif %}"));
	auto unknownRole = collectException!ConfigFileException(renderSystemPromptSource(
		type, null, role, "", ["generated_guidance": "", "interactive": "", "suggestions": "", "stewards": "", "status_file": "",
			"singleton_session": ""]));
	assert(unknownRole !is null && unknownRole.msg.canFind("hidden_role_variable")
		&& unknownRole.msg.canFind("System prompt template"));

	enum locals = `{% set title = "local" %}{{ title }}`
		~ `{% for item in [" loop"] %}{{ item }}{% endfor %}`
		~ `{% macro label(value) %}{{ value }}{% endmacro %}{{ label(" macro") }}`;
	assert(validateTemplateOverride(parseTemplateOverride(locals), null, vars) == "local loop macro");

	enum callerExample = `{% macro wrap() %}{{ caller("positional", label="named") }}{% endmacro %}`
		~ `{% call wrap() %}{{ varargs[0] }} {{ kwargs.label }}{% endcall %}`;
	assert(validateTemplateOverride(parseTemplateOverride(callerExample), null, vars) == "positional named");

	enum builtins = `{% filter upper %}hello{% endfilter %} `
		~ `{{ " world" | upper }} {{ length(range(3)) }} {{ 1 is number }}`;
	assert(validateTemplateOverride(parseTemplateOverride(builtins), null, vars) == "HELLO  WORLD 3 true");

	enum laterBinding = `{% macro show() %}{{ label }}{% endmacro %}`
		~ `{% set label = "ready" %}{{ show() }}`;
	assert(validateTemplateOverride(parseTemplateOverride(laterBinding), null, vars) == "ready");

	enum laterMacro = `{% macro show() %}{{ helper() }}{% endmacro %}`
		~ `{% macro helper() %}ready{% endmacro %}{{ show() }}`;
	assert(validateTemplateOverride(parseTemplateOverride(laterMacro), null, vars) == "ready");
}

unittest // Djinja's variable, function and macro namespaces resolve each name kind.
{
	import std.exception : collectException;

	enum bracket = `{% macro bracket(s) %}{% endmacro return '[' ~ s ~ ']' %}`;
	enum wrapper = `{% macro wrap() %}{{ caller() }}{% endmacro %}`;
	foreach (row; [
		["variable", "{{ value }}", "{{ unknown_name }}", "text"],
		["callable", "{{ length(value) }}", "{{ unknown_name(value) }}", "4"],
		["filter", bracket ~ "{{ value | bracket }}", "{{ value | unknown_name }}", "[text]"],
		["block filter", bracket ~ "{% filter bracket %}text{% endfilter %}", "{% filter unknown_name %}text{% endfilter %}", "[text]"],
		["test", "{{ value is defined }}", "{{ value is unknown_name }}", "true"],
		["macro", wrapper ~ "{% call wrap() %}text{% endcall %}", "{% call unknown_name() %}text{% endcall %}", "text"],
		["variable", "{% set values = [0] %}{% set values[0] = 1 %}{{ values[0] }}", "{% set unknown_name[0] = 1 %}", "1"],
	])
	{
		auto vars = ["value": "text"];
		assert(validateTemplateOverride(parseTemplateOverride(row[1]), null, vars) == row[3], row[0]);
		auto error = collectException(validateTemplateOverride(parseTemplateOverride(row[2]), null, vars));
		assert(error !is null && error.msg.canFind("Unknown template " ~ row[0] ~ ": unknown_name"), error is null ? row[2] : error.msg);
	}
}

unittest // A higher-priority list replaces the lower layer and is validated as a whole.
{
	enum base = "task_types: {review: {agent: codex, allowed_agents: [claude, codex]}}\n";
	auto config = composeTaskTypeLayers([
		TaskTypeLayerSource("base.yaml", base),
		TaskTypeLayerSource("overlay.yaml", "task_types: {review: {allowed_agents: [codex]}}\n"),
	]);
	assert(config.types.byName("review").allowed_agents.value == ["codex"]);
	assert(validateTaskTypes(config.types, config.entryPoints, config.singletons, &isKnownTestAgent).length == 0);

	foreach (pair; [
		["[]", "review: allowed_agents must list at least one agent; omit it to allow all"],
		["[codx]", "review.allowed_agents: 'codx' is not a configured agent"],
		["[claude]", "review: agent 'codex' is not in allowed_agents [claude]"],
	])
	{
		config = composeTaskTypeLayers([
			TaskTypeLayerSource("base.yaml", base),
			TaskTypeLayerSource("overlay.yaml",
				"task_types: {review: {allowed_agents: " ~ pair[0] ~ "}}\n"),
		]);
		auto errors = validateTaskTypes(config.types, config.entryPoints, config.singletons, &isKnownTestAgent);
		assert(errors.canFind(pair[1]), errors.join("\n"));
	}
}

unittest // Keep-context literals must resolve to the same set of concrete agents.
{
	import cydo.protocol : PoolStrategy;
	import cydo.runtime.config : AgentConfig, AgentPoolConfig, AgentsConfig, PoolSpec;

	TaskTypeDef a;
	a.name = "source";
	a.agent = "first-pool";
	ContinuationDef edge;
	edge.task_type = "destination";
	edge.prompt_template = "switch.md";
	edge.keep_context = true;
	a.on_yield = edge;

	TaskTypeDef b;
	b.name = "destination";
	AgentsConfig agents;
	agents.runnable["a"] = AgentConfig.init;
	agents.runnable["b"] = AgentConfig.init;
	agents.pools["inner"] = AgentPoolConfig(null, PoolSpec(["a", "b"], PoolStrategy.round_robin));
	agents.pools["first-pool"] = AgentPoolConfig(null, PoolSpec(["inner"], PoolStrategy.round_robin));
	agents.pools["second-pool"] = AgentPoolConfig(null, PoolSpec(["b", "a"], PoolStrategy.round_robin));
	agents.pools["unequal-pool"] = AgentPoolConfig(null, PoolSpec(["a"], PoolStrategy.round_robin));

	a.on_yield = typeof(a.on_yield).init;
	assert(validateTaskTypes([a], [], [], &agents.leaves).length == 0);
	a.on_yield = edge;
	b.agent = "first-pool";
	assert(validateTaskTypes([a, b], [], [], &agents.leaves).length == 0);
	b.agent = "second-pool";
	assert(validateTaskTypes([a, b], [], [], &agents.leaves).length == 0);
	b.agent = "unequal-pool";
	assert(validateTaskTypes([a, b], [], [], &agents.leaves).canFind!q{a.canFind("keep_context cluster")});
	b.agent = "missing";
	assert(validateTaskTypes([a, b], [], [], &agents.leaves).canFind!q{a.canFind("agent 'missing' is not a configured agent")});
}
