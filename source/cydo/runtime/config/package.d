module cydo.runtime.config;

version (unittest) import cydo.foundation.testing : TestDir, ScopedEnv;

import configy.attributes : ConfigParser, Key, Optional, SetInfo;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException, loadConfigYaml, parseConfigNode, readConfigText;

import cydo.protocol : SidebarOrder, SidebarSort, UsageColoring, WorkspaceRouteSegment, PoolStrategy;

import dyaml.node : NodeID;

import core.time : Duration, days, hours, minutes, seconds;
import std.typecons : Nullable;

public import cydo.runtime.config.limits : CpuLimitsConfig, CpuWeight, LimitsConfig, MemoryLimitsConfig,
	MemorySize, ProcessCount, ProcessLimitsConfig, SwapLimitsConfig, agentLimitsConfigured;
public import cydo.runtime.config.paths : configPath;

enum PathMode { ro, rw, always_rw, tmpfs, empty_dir, empty_file, dev }

struct GitIdentityConfig
{
	@Optional string name;
	@Optional string email;
	@Optional SetInfo!bool agent_identity;
}

/// Whether a task is offered the host command tool, and whether each call
/// needs the user's approval.
///
/// The sandbox and this verdict guard against accidental host damage. They
/// do not form a trust boundary against a malicious agent, so `yes` (run
/// without asking) is a legitimate operator choice: it suits trusted local
/// setups and task types that routinely need host tooling, where per-call
/// prompts would only cause approval fatigue.
enum UnsandboxedCommandExecution
{
	no,  /// the tool is not offered, and calls are rejected
	yes, /// the tool is offered, and calls run without approval
	ask, /// the tool is offered, and each call needs the user's approval
}

UnsandboxedCommandExecution parseUnsandboxedCommandExecution(string value, string source)
{
	import std.format : format;

	switch (value)
	{
		case "no":  return UnsandboxedCommandExecution.no;
		case "yes": return UnsandboxedCommandExecution.yes;
		case "ask": return UnsandboxedCommandExecution.ask;
		default:
			throw new Exception(format(
				"%s: unsandboxed commands received %s; expected no, yes or ask",
				source, value));
	}
}

struct SandboxConfig
{
	@Optional LimitsConfig limits;
	@Optional SetInfo!bool isolate_filesystem;
	@Optional SetInfo!bool isolate_processes;
	@Optional SetInfo!bool isolate_environment;
	@Optional SetInfo!bool allow_privileged_task_overrides;
	@Optional PathMode[string] paths;
	@Optional string[string] env;
	@Optional GitIdentityConfig git;
	/// "no", "yes", "ask", or a Djinja expression using task_type, interactive,
	/// and default (the task type's rendered verdict).
	@Optional SetInfo!string unsandboxed_command_execution;
}

enum AgentDriver { claude, codex, copilot, pi, agy, opencode }

bool driverSupportsPlanUsage(AgentDriver driver)
{
	return !defaultUsagePollingPeriod(driver).isNull;
}

Nullable!UsagePollingPeriod defaultUsagePollingPeriod(AgentDriver driver)
{
	final switch (driver)
	{
		case AgentDriver.claude:
		case AgentDriver.agy:
			return Nullable!UsagePollingPeriod(UsagePollingPeriod(
				UsagePollingPeriodFields(SetInfo!uint(1), SetInfo!Duration(20.minutes))));
		case AgentDriver.codex:
			return Nullable!UsagePollingPeriod(UsagePollingPeriod(
				UsagePollingPeriodFields(SetInfo!uint.init, SetInfo!Duration(20.minutes))));
		case AgentDriver.copilot:
		case AgentDriver.pi:
		case AgentDriver.opencode:
			return Nullable!UsagePollingPeriod.init;
	}
}

/// Whether a driver has any mechanism for the `effort` launch parameter.
/// The *values* are not validated — they pass through to the CLI, which owns
/// the value space.
bool driverSupportsEffort(AgentDriver driver)
{
	final switch (driver)
	{
		case AgentDriver.claude:  return true;   // `--effort <value>`
		case AgentDriver.codex:   return true;   // `model_reasoning_effort` config key
		case AgentDriver.copilot: return false;  // no reasoning-effort knob
		case AgentDriver.pi:      return true;   // RPC set_thinking_level
		case AgentDriver.agy:     return true;   // ACP `thought_level` config option
		case AgentDriver.opencode: return true; // Model variant
	}
}

void validateOpenCodeModelEffort(string model, string effort)
{
	import std.exception : enforce;

	enforce(model.length || !effort.length,
		"Select an explicit OpenCode model before changing effort.");
}

size_t opencodeModelSeparator(string model)
{
	import std.exception : enforce;
	import std.string : indexOf;

	auto separator = model.indexOf('/');
	enforce(separator > 0 && separator + 1 < model.length,
		"Invalid OpenCode model '" ~ model ~ "'. Use provider/model.");
	return cast(size_t) separator;
}

/// The driver an agent entry resolves to: its explicit `driver:` field, or the
/// map key when that names a driver. Null when neither applies — `resolveConfig`
/// turns that into the "driver field is required" error.
Nullable!AgentDriver effectiveDriver(string name, const ref AgentConfig ac)
{
	import std.conv : to;
	if (ac.driver.set)
		return Nullable!AgentDriver(ac.driver.value);
	try
		return Nullable!AgentDriver(to!AgentDriver(name));
	catch (Exception)
		return Nullable!AgentDriver.init;
}

/// Fields of a `model_aliases` entry's mapping form.
struct ModelSpecFields
{
	@Optional string model;   /// Driver-specific model name; empty = the driver's class default
	@Optional string effort;  /// Reasoning/thinking effort; empty = the driver's default
}

/// A `model_aliases` target: either a bare model name or a mapping.
struct ModelSpec
{
	ModelSpecFields fields;
	alias fields this;

	static ModelSpec fromYAML(scope ConfigParser!ModelSpec parser)
	{
		if (parser.node.nodeID == NodeID.mapping)
			return ModelSpec(parser.parseAs!ModelSpecFields);
		if (parser.node.nodeID != NodeID.scalar)
			throw new Exception(
				"expected a model name or a mapping with `model:`/`effort:`");
		return ModelSpec(ModelSpecFields(parser.parseAs!string));
	}
}

package(cydo) string modelSelectionWhitespaceError(string field, string value)
{
	import cydo.foundation.text.ecmascript : trimEcmaScript;

	return value == value.trimEcmaScript() ? null
		: "Invalid " ~ field ~ " '" ~ value ~ "'. Remove leading or trailing whitespace.";
}

enum CodexApprovalPolicy { never, untrusted, on_request }

/// Claude, Antigravity, OpenCode, and Codex consult policy. Only Claude uses
/// auto_mode. CyDo uses prompt_timeout for its own prompts on every driver.
/// Layered like `sandbox`: global, then agent, then workspace.
struct PermissionsConfig
{
	/// "allow", "deny", "ask", "auto", or a Djinja expression rendering one
	/// of them (variables: tool_name, input, auto_mode, and dangerous: the
	/// agent's own safety checks flag the call). Unset = `{{ "ask" if
	/// dangerous else ("auto" if auto_mode else "allow") }}`.
	@Optional SetInfo!string policy;
	/// Run Claude Code in auto mode: its classifier judges the tool calls
	/// the policy answers "auto" for.
	@Optional SetInfo!bool auto_mode;
	/// Which Codex tool calls require an approval decision.
	@Optional SetInfo!CodexApprovalPolicy approval_policy;
	/// Seconds a permission prompt waits for an answer before it denies the
	/// call; 0 = indefinitely. Unset = 120, matching Claude Code's own
	/// prompts.
	@Optional SetInfo!uint prompt_timeout;
}

struct UsagePollingPeriodFields
{
	@Optional SetInfo!uint turns;
	@Optional SetInfo!Duration timespan;
}

struct UsagePollingPeriod
{
	UsagePollingPeriodFields fields;
	alias fields this;
	bool disabled;

	static UsagePollingPeriod fromYAML(scope ConfigParser!UsagePollingPeriod parser)
	{
		if (parser.node.nodeID == NodeID.mapping)
			return UsagePollingPeriod(parser.parseAs!UsagePollingPeriodFields);
		if (parser.node.nodeID == NodeID.scalar && parser.node.as!string == "never")
			return UsagePollingPeriod(UsagePollingPeriodFields.init, true);
		throw new Exception("expected never or a mapping with turns and/or timespan");
	}
}

struct AgentConfig
{
	@Optional SetInfo!AgentDriver driver;
	@Optional SandboxConfig sandbox;
	@Optional PermissionsConfig permissions;
	@Optional ModelSpec[string] model_aliases;
	@Optional string display_name;
	@Optional SetInfo!UsagePollingPeriod usage_polling_period;
	@Optional SetInfo!bool native_titles;
	@Optional bool hidden;

	UsagePollingPeriod effectiveUsagePollingPeriod(AgentDriver driver) const
	{
		return usage_polling_period.set ? usage_polling_period.value : defaultUsagePollingPeriod(driver).get;
	}

	bool effectiveNativeTitles(bool inherited) const
	{
		return native_titles.set ? native_titles.value : inherited;
	}
}

struct PoolSpec
{
	string[] members;
	PoolStrategy strategy;
	@Optional SetInfo!string score_formula;
}

struct AgentPoolConfig
{
	@Optional string display_name;
	PoolSpec pool;
	@Optional bool hidden;
}

private struct AgentEntry
{
	import std.sumtype : SumType;

	SumType!(AgentConfig, AgentPoolConfig) value;

	static AgentEntry fromYAML(scope ConfigParser!AgentEntry parser)
	{
		if (parser.node.nodeID == NodeID.mapping && "pool" in parser.node)
			return AgentEntry(typeof(value)(parser.parseAs!AgentPoolConfig));
		return AgentEntry(typeof(value)(parser.parseAs!AgentConfig));
	}
}

struct AgentsConfig
{
	AgentConfig[string] runnable;
	AgentPoolConfig[string] pools;
	alias runnable this;

	void opAssign(AgentConfig[string] agents)
	{
		runnable = agents;
	}

	bool remove(string name)
	{
		return runnable.remove(name);
	}

	const(string)[] leaves(string name) const
	{
		if (name !in pools)
			return name in runnable ? [name] : null;

		string[] result;
		bool[string] seen;
		void visit(string member)
		{
			if (member in seen)
				return;
			seen[member] = true;
			if (auto pool = member in pools)
			{
				foreach (child; pool.pool.members)
					visit(child);
			}
			else
				result ~= member;
		}

		visit(name);
		return result;
	}

	static AgentsConfig fromYAML(scope ConfigParser!AgentsConfig parser)
	{
		import std.sumtype : match;

		AgentsConfig result;
		foreach (name, entry; parser.parseAs!(AgentEntry[string]))
			entry.value.match!(
				(AgentConfig agent) { result.runnable[name] = agent; },
				(AgentPoolConfig pool) { result.pools[name] = pool; });
		return result;
	}
}

struct ProjectDiscoveryConfig
{
	@Optional string is_project;
	@Optional string recurse_when;
}

enum configWorkspaceName = "cydo-config";

struct WorkspaceConfig
{
	string name;
	string root; /// Normalized to an absolute path at config load time.
	@Optional string[] exclude;
	@Optional SandboxConfig sandbox;
	@Optional string default_agent;
	@Optional SetInfo!(string[]) allowed_agents;
	@Optional SetInfo!(string[]) allowed_entry_points;
	@Optional string default_task_type;
	@Optional PermissionsConfig permissions;
	@Optional ProjectDiscoveryConfig project_discovery;
	/// Files of a project's main checkout to link into each task worktree
	/// of it, as paths relative to the repository root: the untracked files
	/// (personal instruction files, local settings) a worktree does not
	/// have. Each entry is a Djinja template (variables: workspace,
	/// workspace_root, project_path, repo_path); one that renders empty is
	/// skipped, as is a file the project does not have.
	@Optional string[] worktree_links;
}

struct UsageUiConfig
{
	@Optional UsageColoring coloring = UsageColoring.pace;
	@Optional bool remaining;
}

struct SidebarUiConfig
{
	@Optional SidebarOrder order = SidebarOrder.oldest_first;
	@Optional SidebarSort sort = SidebarSort.creation;
}

struct CustomStylesheet
{
	string path;
	string contents;

	static CustomStylesheet fromString(string path)
	{
		import std.exception : enforce;
		enforce(path.length > 0, "stylesheet path must not be empty");
		return CustomStylesheet(path);
	}
}

struct HistoryUiConfig
{
	@Optional int initial_events = 1000;
}

struct RenderedTasksUiConfig
{
	@Optional int target = 4;
	@Optional SetInfo!Duration unrender_after;
	@Optional SetInfo!Duration idle_delay;

	Duration unrenderAfter() const
	{
		return unrender_after.set ? unrender_after.value : 5.minutes;
	}

	Duration idleDelay() const
	{
		return idle_delay.set ? idle_delay.value : 2.seconds;
	}
}

struct PerformanceUiConfig
{
	@Optional RenderedTasksUiConfig rendered_tasks;
}

struct UiConfig
{
	@Optional UsageUiConfig usage;
	@Optional SidebarUiConfig sidebar;
	@Optional CustomStylesheet custom_css;
	@Optional PerformanceUiConfig performance;
	@Optional HistoryUiConfig history;
	@Optional bool config_editor;
}

struct AuthConfig
{
	@Optional SetInfo!Duration session_lifetime;

	long lifetimeSeconds() const
	{
		import cydo.auth : defaultLifetimeSeconds;
		return session_lifetime.set ? session_lifetime.value.total!"seconds" : defaultLifetimeSeconds;
	}
}

struct WaitUntilConfig
{
	@Optional SetInfo!Duration min_interval;      // default 1 minute
	@Optional SetInfo!Duration default_interval;  // default 5 minutes
	@Optional SetInfo!Duration check_timeout;     // default 1 minute
	@Optional long max_output_bytes = 16_384;

	Duration minInterval() const
	{
		return min_interval.set ? min_interval.value : 1.minutes;
	}

	Duration defaultInterval() const
	{
		return default_interval.set ? default_interval.value : 5.minutes;
	}

	Duration checkTimeout() const
	{
		return check_timeout.set ? check_timeout.value : 1.minutes;
	}

	void validate() const
	{
		import core.time : seconds;

		static void validateWholePositiveSeconds(Duration value, string name)
		{
			if (value <= Duration.zero)
				throw new Exception(name ~ " must be positive");
			if (value != value.total!"seconds".seconds)
				throw new Exception(name ~ " must be a whole number of seconds");
		}

		validateWholePositiveSeconds(minInterval(), "wait_until.min_interval");
		validateWholePositiveSeconds(defaultInterval(), "wait_until.default_interval");
		validateWholePositiveSeconds(checkTimeout(), "wait_until.check_timeout");
		if (defaultInterval() < minInterval())
			throw new Exception("wait_until.default_interval must be at least wait_until.min_interval");
		if (max_output_bytes <= 0)
			throw new Exception("wait_until.max_output_bytes must be positive");
	}
}

struct CydoConfig
{
	@Optional LimitsConfig total_agent_limits;
	@Key("name") WorkspaceConfig[] workspaces;
	@Optional SandboxConfig sandbox;
	@Optional PermissionsConfig permissions;
	@Optional string task_dir; /// Global per-task directory template (Djinja)
	@Optional string default_agent;
	@Optional string default_task_type;
	@Optional AgentsConfig agents;
	/// Teach user-facing agents to mark likely replies as inline suggestion chips.
	@Optional bool suggestions = true;
	/// Adopt the conversation title reported by a capable driver instead of
	/// generating one with a separate completion.
	@Optional bool native_titles = true;
	@Optional bool dev_mode;
	@Optional string log_level = "info";
	@Optional UiConfig ui;
	@Optional AuthConfig auth;
	@Optional string system_keyword = "SYSTEM";
	@Optional long disk_cleanup_threshold_bytes = 10_485_760;
	@Optional WaitUntilConfig wait_until;

	/// Called by configy during parsing.
	void validate() const
	{
		import std.format : format;
		import std.algorithm : canFind;

		if (!["trace", "info", "warning", "error"].canFind(log_level))
			throw new Exception("unknown log_level: " ~ log_level);
		if (system_keyword.length == 0)
			throw new Exception("system_keyword must be nonempty");
		if (disk_cleanup_threshold_bytes <= 0)
			throw new Exception("disk_cleanup_threshold_bytes must be positive");
		wait_until.validate();
		total_agent_limits.validate("total_agent_limits");
		if (auth.session_lifetime.set)
		{
			import core.time : days, seconds;
			import cydo.auth : maxLifetimeDays, touchIntervalSeconds;

			const lifetime = auth.session_lifetime.value;
			if (lifetime > maxLifetimeDays.days)
				throw new Exception(format("auth.session_lifetime must not exceed the browser cookie cap of %s days",
					maxLifetimeDays));
			if (lifetime != auth.lifetimeSeconds().seconds)
				throw new Exception("auth.session_lifetime must be a whole number of seconds");
			if (auth.lifetimeSeconds() <= touchIntervalSeconds)
				throw new Exception("auth.session_lifetime must exceed one hour because sessions are touched at most hourly");
		}
		if (ui.history.initial_events <= 0)
			throw new Exception("ui.history.initial_events must be positive");
		if (ui.performance.rendered_tasks.target <= 0)
			throw new Exception("ui.performance.rendered_tasks.target must be positive");
		if (ui.performance.rendered_tasks.unrenderAfter() <= Duration.zero)
			throw new Exception("ui.performance.rendered_tasks.unrender_after must be positive");
		if (ui.performance.rendered_tasks.idleDelay() <= Duration.zero)
			throw new Exception("ui.performance.rendered_tasks.idle_delay must be positive");
		validateSandbox(sandbox, "sandbox");
		foreach (ref ws; workspaces)
		{
			validateSandbox(ws.sandbox, format("workspaces['%s'].sandbox", ws.name));
			if (ws.allowed_agents.set && ws.allowed_agents.value.length == 0)
				throw new Exception(format("workspaces['%s'].allowed_agents must list at least one agent; omit it to allow all", ws.name));
			if (ws.allowed_entry_points.set && ws.allowed_entry_points.value.length == 0)
				throw new Exception(format("workspaces['%s'].allowed_entry_points must list at least one entry point; omit it to allow all", ws.name));
		}
		foreach (name, ref ac; agents)
		{
			validateSandbox(ac.sandbox, format("agents['%s'].sandbox", name));
			auto driver = effectiveDriver(name, ac);
			// An unresolvable driver is resolveConfig's error to report.
			if (driver.isNull)
				continue;
			if (ac.usage_polling_period.set)
			{
				auto period = ac.usage_polling_period.value;
				auto source = format("agents['%s'].usage_polling_period", name);
				if (!driverSupportsPlanUsage(driver.get))
					throw new Exception(format("%s: the %s driver does not support plan usage", source, driver.get));
				if (!period.disabled && !period.turns.set && !period.timespan.set)
					throw new Exception(source ~ ": set turns or timespan");
				if (period.turns.set && period.turns.value == 0)
					throw new Exception(source ~ ": turns must be positive");
				if (period.timespan.set && period.timespan.value <= Duration.zero)
					throw new Exception(source ~ ": timespan must be positive");
			}
			if ((driver.get == AgentDriver.agy || driver.get == AgentDriver.opencode
				|| driver.get == AgentDriver.codex) && ac.permissions.auto_mode.set)
				throw new Exception(format(
					"agents['%s'].permissions.auto_mode: only Claude supports the permission classifier",
					name));
			if (driver.get != AgentDriver.claude && driver.get != AgentDriver.agy
				&& driver.get != AgentDriver.opencode && driver.get != AgentDriver.codex
				&& (ac.permissions.policy.set || ac.permissions.auto_mode.set))
				throw new Exception(format(
					"agents['%s'].permissions: the %s driver does not consult a permission policy",
					name, driver.get));
			if (driver.get != AgentDriver.codex && ac.permissions.approval_policy.set)
				throw new Exception(format(
					"agents['%s'].permissions.approval_policy: only Codex supports approval_policy", name));
			foreach (modelClass, ref spec; ac.model_aliases)
			{
				auto path = format("agents['%s'].model_aliases['%s']", name, modelClass);
				if (!modelClass.length)
					throw new Exception(path ~ ": model alias must not be empty");
				if (auto error = modelSelectionWhitespaceError("model alias", modelClass))
					throw new Exception(path ~ ": " ~ error);
				if (auto error = modelSelectionWhitespaceError("model", spec.model))
					throw new Exception(path ~ ": " ~ error);
				if (auto error = modelSelectionWhitespaceError("effort", spec.effort))
					throw new Exception(path ~ ": " ~ error);
				if (!driverSupportsEffort(driver.get) && spec.effort.length > 0)
					throw new Exception(format("%s: the %s driver does not support `effort`", path, driver.get));
			}
		}
	}
}

private void validateSandbox(const ref SandboxConfig sandbox, string source)
{
	import cydo.foundation.text.template_functions : loadTemplate;
	import std.algorithm : canFind;

	sandbox.limits.validate(source ~ ".limits");
	if (!sandbox.unsandboxed_command_execution.set)
		return;

	auto value = sandbox.unsandboxed_command_execution.value;
	if (!value.canFind("{{"))
	{
		parseUnsandboxedCommandExecution(value, source);
		return;
	}

	try
		loadTemplate(value);
	catch (Exception e)
		throw new Exception(source ~ ": unsandboxed commands: " ~ e.msg, e);
}

CydoConfig loadConfig(string configDir, scope void delegate(string) onCustomCssPath = null)
{
	import cydo.foundation.platform.path : absoluteExpandedPath;
	import std.algorithm : canFind;
	import std.traits : EnumMembers;
	import std.format : format;
	import std.path : isValidFilename;
	import std.logger : infof;
	import std.utf : UTFException, validate;

	auto path = configPath(configDir);
	CydoConfig config;
	string text;
	if (readConfigText(path, text))
	{
		auto root = loadConfigYaml(text, path);
		if (root.nodeID == NodeID.mapping)
		{
			auto workspaces = "workspaces" in root;
			if (workspaces !is null && workspaces.nodeID == NodeID.mapping)
				foreach (pair; workspaces.mapping())
				{
					if (pair.key.tag != "tag:yaml.org,2002:str")
						continue;
					auto name = pair.key.as!string;
					string error;
					if ([EnumMembers!WorkspaceRouteSegment].canFind(name))
						error = "workspace name is reserved for routing";
					else if (!isValidFilename(name))
						error = "workspace name must be a valid directory name";
					if (error.length)
					{
						auto mark = pair.key.startMark;
						throw new ConfigFileException(ConfigErrorKind.invalid, path,
							format("%s(%s:%s): workspaces.%s: %s",
								path, mark.line + 1, mark.column + 1, name, error));
					}
				}
		}
		config = parseConfigNode!CydoConfig(root, path);
	}
	else
		infof("No config file at %s; using defaults", path);

	auto css = &config.ui.custom_css;
	try
	{
		if (css.path !is null)
			css.path = absoluteExpandedPath(css.path);
	}
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, path, e.msg);
	if (onCustomCssPath !is null)
		onCustomCssPath(css.path);
	try
		applyPostLoadFixups(config);
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, path, e.msg);
	if (css.path !is null)
	{
		if (!readConfigText(css.path, css.contents))
			throw new ConfigFileException(ConfigErrorKind.unreadable, css.path, "stylesheet file does not exist");
		try
			validate(css.contents);
		catch (UTFException e)
			throw new ConfigFileException(ConfigErrorKind.invalid, css.path, "stylesheet must be UTF-8: " ~ e.msg);
	}
	return config;
}

private void applyPostLoadFixups(ref CydoConfig config)
{
	ensureDefaultWorkspace(config);
	normalizeWorkspacePaths(config);
	version (Windows)
	{
		import cydo.foundation.platform.process : validateProcessEnvironment;
		import std.format : format;

		validateProcessEnvironment(config.sandbox.env, "sandbox.env");
		foreach (name, ref agent; config.agents)
			validateProcessEnvironment(agent.sandbox.env, format("agents['%s'].sandbox.env", name));
		foreach (ref workspace; config.workspaces)
			validateProcessEnvironment(workspace.sandbox.env,
				format("workspaces['%s'].sandbox.env", workspace.name));
	}
}

private void ensureDefaultWorkspace(ref CydoConfig config)
{
	if (config.workspaces.length == 0)
		config.workspaces = [WorkspaceConfig("local", "~")];
}

private void normalizeWorkspacePaths(ref CydoConfig config)
{
	import cydo.foundation.platform.path : bestEffortProjectPathIdentity;
	import std.exception : enforce;
	import cydo.foundation.platform.fs : exists = pathExists, isDir = pathIsDirectory;
	foreach (ref ws; config.workspaces)
	{
		auto root = bestEffortProjectPathIdentity(ws.root);
		enforce(!exists(root) || isDir(root),
			"workspace root must be a directory");
		ws.root = root;
	}
}

unittest // Leaves are returned in depth-first order without repeated agents.
{
	AgentsConfig agents;
	foreach (name; ["a", "b", "c", "d"])
		agents.runnable[name] = AgentConfig.init;
	agents.pools["outer"] = AgentPoolConfig(null, PoolSpec(["left", "d", "right"], PoolStrategy.round_robin));
	agents.pools["left"] = AgentPoolConfig(null, PoolSpec(["b", "a"], PoolStrategy.round_robin));
	agents.pools["right"] = AgentPoolConfig(null, PoolSpec(["a", "c", "left"], PoolStrategy.round_robin));

	assert(agents.leaves("outer") == ["b", "a", "d", "c"]);
	assert(agents.leaves("a") == ["a"]);
	assert(agents.leaves("unknown") is null);
}

version (unittest)
{
	import std.algorithm : canFind;
	import cydo.foundation.platform.fs : realPath;
	import cydo.runtime.config.yaml : parseYamlConfigString;
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath, buildNormalizedPath;
	import std.process : environment;

	private void withConfigFileFixture(void delegate(string configDir, string path) body)
	{
		auto scratch = TestDir("cfg");
		body(scratch.path, configPath(scratch.path));
	}

	unittest // An absent config file yields the local workspace rooted at HOME.
	{
		withConfigFileFixture((string configDir, string path)
		{
			auto env = ScopedEnv(["HOME": configDir]);
			assert(!exists(path));
			auto config = loadConfig(configDir);
			assert(config.workspaces.length == 1);
			assert(config.workspaces[0].name == "local");
			assert(config.workspaces[0].root == realPath(environment["HOME"]));
		});
	}

	unittest // Omitting the stylesheet leaves both its path and contents unset.
	{
		withConfigFileFixture((string configDir, string path)
		{
			write(path, "workspaces: {}\n");
			auto css = loadConfig(configDir).ui.custom_css;
			assert(css.path is null);
			assert(css.contents is null);
		});
	}

	unittest // A stylesheet path expands HOME and loads the file verbatim.
	{
		withConfigFileFixture((string configDir, string path)
		{
			auto env = ScopedEnv(["HOME": configDir]);
			auto cssPath = buildPath(configDir, "custom.css");
			enum contents = "body { color: rebeccapurple; }\n";
			write(cssPath, contents);
			write(path, "workspaces: {}\nui: {custom_css: '~/custom.css'}\n");
			auto css = loadConfig(configDir).ui.custom_css;
			assert(css.path == cssPath);
			assert(css.contents == contents);
		});
	}

	unittest // Missing or unreadable stylesheets identify the CSS file in the error.
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			auto env = ScopedEnv(["HOME": configDir]);
			mkdirRecurse(buildPath(configDir, "directory.css"));
			foreach (name; ["missing.css", "directory.css"])
			{
				write(path, "workspaces: {}\nui: {custom_css: '~/" ~ name ~ "'}\n");
				auto error = collectException!ConfigFileException(loadConfig(configDir));
				assert(error !is null, "expected an unreadable stylesheet: " ~ name);
				assert(error.kind == ConfigErrorKind.unreadable, error.msg);
				assert(error.path == buildPath(environment["HOME"], name), error.msg);
			}
		});
	}

	unittest // A quoted YAML NUL escape is rejected before watcher registration.
	{
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			write(path, "workspaces: {}\n" ~ `ui: {custom_css: "custom.css\0ignored"}` ~ "\n");
			auto error = collectException!ConfigFileException(loadConfig(configDir, (string _) {
				assert(false, "a stylesheet path containing NUL must never be watched");
			}));
			assert(error !is null);
			assert(error.kind == ConfigErrorKind.invalid, error.msg);
			assert(error.path == path, error.msg);
			assert(error.msg.canFind("path contains a NUL byte"), error.msg);
		});
	}

	unittest // Invalid UTF-8 is rejected before the stylesheet can be published.
	{
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			auto env = ScopedEnv(["HOME": configDir]);
			auto cssPath = buildPath(configDir, "custom.css");
			write(cssPath, "\xff");
			write(path, "workspaces: {}\nui: {custom_css: '~/custom.css'}\n");
			auto error = collectException!ConfigFileException(loadConfig(configDir));
			assert(error !is null);
			assert(error.kind == ConfigErrorKind.invalid, error.msg);
			assert(error.path == cssPath, error.msg);
			assert(error.msg.canFind("stylesheet must be UTF-8"), error.msg);
		});
	}

	unittest // An existing path that cannot be read is a typed error.
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			mkdirRecurse(path);
			auto error = collectException!ConfigFileException(loadConfig(configDir));
			assert(error !is null, "expected an unreadable config directory");
			assert(error.kind == ConfigErrorKind.unreadable, error.msg);
			assert(error.path == path && error.msg.canFind(path ~ ": cannot be read: ")
				&& error.msg.canFind("expected a regular file"), error.msg);
		});
	}

	version (Posix) unittest // A dangling config symlink is unreadable.
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;
		import std.file : symlink;

		withConfigFileFixture((string configDir, string path)
		{
			symlink(path ~ ".missing", path);
			auto error = collectException!ConfigFileException(loadConfig(configDir));
			assert(error !is null, "expected an unreadable dangling config symlink");
			assert(error.kind == ConfigErrorKind.unreadable, error.msg);
			assert(error.path == path && error.msg.canFind(path ~ ": cannot be read: ")
				&& error.msg.canFind("No such file or directory"), error.msg);
		});
	}

	version (Posix) unittest // Reject a FIFO after opening it in nonblocking mode.
	{
		import core.sys.posix.sys.stat : S_IRUSR, S_IWUSR, mkfifo;
		import std.exception : collectException;
		import std.string : toStringz;

		withConfigFileFixture((string configDir, string path)
		{
			assert(mkfifo(path.toStringz, S_IRUSR | S_IWUSR) == 0);
			auto error = collectException!ConfigFileException(loadConfig(configDir));
			assert(error !is null && error.kind == ConfigErrorKind.unreadable);
			assert(error.path == path && error.msg.canFind("expected a regular file"), error.msg);
		});
	}

	unittest // YAML syntax failures retain the source line.
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			write(path, "x: ]\n");
			auto error = collectException!ConfigFileException(loadConfig(configDir));
			assert(error !is null, "expected a config syntax error");
			assert(error.kind == ConfigErrorKind.syntax, error.msg);
			assert(error.path == path && error.msg.canFind(path ~ ":1"), error.msg);
		});
	}

	unittest // Invalid explicit tags fail during YAML construction.
	{
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			write(path, "dev_mode: !!timestamp garbage\n");
			auto error = collectException!ConfigFileException(loadConfig(configDir));
			assert(error !is null && error.kind == ConfigErrorKind.syntax);
			assert(error.path == path && error.msg.canFind(path
				~ ": syntax error: Unable to parse timestamp value: garbage"), error.msg);
		});
	}

	unittest // Schema, validation, and workspace fixup failures are invalid config.
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			auto invalidConfigs = [
				"workspaces: {}\nunknown_key: true\n": "unknown_key",
				"workspaces: {}\nsystem_keyword: ''\n": "system_keyword",
				"workspaces: {}\nlog_level: verbose\n": "log_level",
				("workspaces: {local: {root: '" ~ path ~ "'}}\n"):
					"workspace root must be a directory",
			];
			foreach (yaml, diagnostic; invalidConfigs)
			{
				write(path, yaml);
				auto error = collectException!ConfigFileException(loadConfig(configDir));
				assert(error !is null, "expected invalid config for " ~ yaml);
				assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
				assert(error.msg.canFind(diagnostic), error.msg);
			}
		});
	}

	unittest // Explicit workspace names cannot claim reserved route segments.
	{
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			foreach (name; ["", "-", "task", "archive", "import", ".", "..", "_"])
			{
				write(path, "workspaces: {'" ~ name ~ "': {root: '" ~ configDir ~ "'}}\n");
				auto error = collectException!ConfigFileException(loadConfig(configDir));
				assert(error !is null, "expected reserved workspace rejection for " ~ name);
				assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
				assert(error.msg.canFind("workspaces." ~ name ~ ": workspace name is reserved for routing"),
					error.msg);
			}
		});
	}

	unittest // Explicit workspace names must be valid directory names.
	{
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			import std.format : format;

			enum yaml = "workspaces:\n  '%s': {root: '%s'}\n";
			write(path, format(yaml, "a/b", configDir));
			auto error = collectException!ConfigFileException(loadConfig(configDir));
			assert(error !is null, "expected invalid workspace name rejection for a/b");
			assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
			assert(error.msg.canFind(path ~ "(2:3): workspaces.a/b: workspace name must be a valid directory name"),
				error.msg);

			foreach (name; ["local", "my-ws", "ws.1"])
			{
				write(path, format(yaml, name, configDir));
				auto config = loadConfig(configDir);
				assert(config.workspaces.length == 1 && config.workspaces[0].name == name, name);
			}
		});
	}

	unittest // A workspace root requires a value, and a quoted tilde expands to HOME.
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			auto env = ScopedEnv(["HOME": configDir]);
			foreach (root; ["", " ~"])
			{
				write(path, "workspaces:\n  home:\n    root:" ~ root ~ "\n");
				auto error = collectException!ConfigFileException(loadConfig(configDir));
				assert(error !is null && error.kind == ConfigErrorKind.invalid, root);
				assert(error.msg.canFind("config.yaml("), error.msg);
				assert(error.msg.canFind("workspaces.home.root: required value is null"), error.msg);
				assert(error.msg.canFind("literal such as `~`"), error.msg);
			}

			write(path, "workspaces: {home: {root: \"~\"}}\n");
			auto config = loadConfig(configDir);
			assert(config.workspaces.length == 1 && config.workspaces[0].name == "home");
			assert(config.workspaces[0].root == realPath(configDir));
		});
	}

	unittest // Settings and named keys require their declared YAML scalar tags.
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;
		import std.typecons : tuple;

		withConfigFileFixture((string configDir, string path)
		{
			enum prefix = "workspaces: {}\n";
			foreach (test; [
				tuple(prefix ~ "default_agent: 5", "default_agent: Expected a value tagged !!str"),
				tuple(prefix ~ "default_agent: 0755", "default_agent: Expected a value tagged !!str"),
				tuple(prefix ~ "default_agent: true", "default_agent: Expected a value tagged !!str"),
				tuple(prefix ~ "default_agent: !custom x", "default_agent: Expected a value tagged !!str"),
				tuple(prefix ~ "suggestions: 1", "suggestions: Expected a value tagged !!bool"),
				tuple(prefix ~ "native_titles: 1", "native_titles: Expected a value tagged !!bool"),
				tuple(prefix ~ "agents: {a: {driver: agy, native_titles: yes}}", "Expected a value tagged !!bool"),
				tuple(prefix ~ "ui: {history: {initial_events: true}}",
					"ui.history.initial_events: Expected a value tagged !!int"),
				tuple(prefix ~ "ui: {sidebar: {order: 0}}", "ui.sidebar.order: Expected a value tagged !!str"),
				tuple("workspaces: {42: {root: /tmp}}", "workspaces: Expected a value tagged !!str"),
				tuple(prefix ~ "agents: {1: {driver: claude}}", "agents[1]: Expected a value tagged !!str"),
			])
			{
				write(path, test[0] ~ "\n");
				auto error = collectException!ConfigFileException(loadConfig(configDir));
				assert(error !is null && error.kind == ConfigErrorKind.invalid, test[0]);
				assert(error.msg.canFind("config.yaml("), error.msg);
				assert(error.msg.canFind(test[1]), error.msg);
			}

			write(path, prefix ~ "default_agent: \"5\"\nui: {sidebar: {order: newest_first}}\n");
			auto config = loadConfig(configDir);
			assert(config.default_agent == "5");
			assert(config.ui.sidebar.order == SidebarOrder.newest_first);
		});
	}

	unittest // native_titles defaults on and per-agent overrides inherit when unset or null.
	{
		withConfigFileFixture((string configDir, string path)
		{
			enum prefix = "workspaces: {}\n";
			write(path, prefix ~ "agents: {x: {driver: agy}}\n");
			auto defaults = loadConfig(configDir);
			assert(defaults.native_titles);
			assert(!defaults.agents["x"].native_titles.set);
			assert(defaults.agents["x"].effectiveNativeTitles(defaults.native_titles));

			write(path, prefix ~ "native_titles: false\nagents:\n"
				~ "  inherited: {driver: agy}\n"
				~ "  opted_in: {driver: agy, native_titles: true}\n"
				~ "  null_override: {driver: agy, native_titles: ~}\n");
			auto globalOff = loadConfig(configDir);
			assert(!globalOff.native_titles);
			assert(!globalOff.agents["inherited"].native_titles.set);
			assert(!globalOff.agents["inherited"].effectiveNativeTitles(globalOff.native_titles));
			assert(globalOff.agents["opted_in"].native_titles.set);
			assert(globalOff.agents["opted_in"].effectiveNativeTitles(globalOff.native_titles));
			assert(!globalOff.agents["null_override"].native_titles.set);
			assert(!globalOff.agents["null_override"].effectiveNativeTitles(globalOff.native_titles));

			write(path, prefix ~ "native_titles: true\nagents:\n"
				~ "  opted_out: {driver: agy, native_titles: false}\n"
				~ "  null_override: {driver: agy, native_titles: ~}\n");
			auto globalOn = loadConfig(configDir);
			assert(globalOn.native_titles);
			assert(globalOn.agents["opted_out"].native_titles.set);
			assert(!globalOn.agents["opted_out"].effectiveNativeTitles(globalOn.native_titles));
			assert(!globalOn.agents["null_override"].native_titles.set);
			assert(globalOn.agents["null_override"].effectiveNativeTitles(globalOn.native_titles));
		});
	}

	unittest // Null optional settings and sections use the defaults for omitted keys.
	{
		withConfigFileFixture((string configDir, string path)
		{
			enum prefix = "workspaces: {}\n";
			write(path, prefix);
			auto defaults = loadConfig(configDir);
			write(path, prefix ~ "default_agent: ~\nui: {sidebar: {order: ~}}\npermissions: {auto_mode: ~}\n");
			auto config = loadConfig(configDir);
			assert(config.default_agent == defaults.default_agent);
			assert(config.ui.sidebar.order == SidebarOrder.oldest_first);
			assert(!config.permissions.auto_mode.set);

			write(path, prefix ~ "ui:\n");
			assert(loadConfig(configDir).ui == defaults.ui);
		});
	}

	unittest // Model aliases accept names and mappings and report invalid scalar values at the alias.
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			enum prefix = "workspaces: {}\nagents: {claude: {model_aliases: {large: ";
			foreach (aliasValue; ["5", "~"])
			{
				write(path, prefix ~ aliasValue ~ "}}}\n");
				auto error = collectException!ConfigFileException(loadConfig(configDir));
				assert(error !is null && error.kind == ConfigErrorKind.invalid, aliasValue);
				assert(error.msg.canFind("model_aliases[large]: Expected a value tagged !!str"), error.msg);
			}

			foreach (aliasValue; ["opus", "{model: opus}"])
			{
				write(path, prefix ~ aliasValue ~ "}}}\n");
				assert(loadConfig(configDir).agents["claude"].model_aliases["large"].model == "opus", aliasValue);
			}
		});
	}

	@("Model aliases reject whitespace at config ingress and accept explicit resets")
	unittest
	{
		import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			foreach (driver; ["agy", "claude", "codex", "opencode", "pi", "copilot"])
			{
				auto prefix = "workspaces: {}\nagents: {probe: {driver: " ~ driver ~ ", model_aliases: {";
				foreach (entry; ["'': opus", "' ': opus", "' leading': opus", "'trailing ': opus",
					"large: ' '", "large: ' opus'", "large: {model: 'opus '}",
					"large: {effort: ' '}", "large: {effort: ' HIGH'}", "large: {effort: 'HIGH '}"])
				{
					write(path, prefix ~ entry ~ "}}}\n");
					auto error = collectException!ConfigFileException(loadConfig(configDir));
					assert(error !is null && error.kind == ConfigErrorKind.invalid, driver ~ ": " ~ entry);
					assert(error.msg.canFind("model_aliases"), error.msg);
				}

				write(path, prefix ~ "large: {model: '', effort: ''}, small: 'sonnet'}}}\n");
				auto aliases = loadConfig(configDir).agents["probe"].model_aliases;
				assert(aliases["large"].model == "" && aliases["large"].effort == "");
				assert(aliases["small"].model == "sonnet");
			}
		});
	}

	version (linux) unittest // YAML integers use the core schema before size parsing.
	{
		withConfigFileFixture((string configDir, string path)
		{
			foreach (scalar, expected; ["1024": "1024", "8G": "8589934592", "50%": "50%",
				"1073741824": "1073741824", "infinity": "infinity",
				"+1": "1", "0x10": "16"])
			{
				write(path, "workspaces: {}\nsandbox: {limits: {memory: {max: " ~ scalar ~ "}}}\n");
				assert(loadConfig(configDir).sandbox.limits.memory.max.value.toSystemd() == expected, scalar);
			}
			foreach (zero; ["0", "0%"])
			{
				write(path, "workspaces: {}\nsandbox: {limits: {swap: {max: " ~ zero ~ "}}}\n");
				assert(loadConfig(configDir).sandbox.limits.swap.max.value.toSystemd() == zero);
			}
		});
	}

	unittest // Invalid limits identify the offending field and file.
	{
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			foreach (section, fields; ["memory": ["max", "high"], "swap": ["max"]])
				foreach (field; fields)
					foreach (scalar; ["8GB", "'+1'", "'0x10'", "'1e3'", "-1",
						"123456.4", "1e3", "1e5", "1e6", "{=: 1G, other: garbage}",
						"[1G]", "!custom 8G", "true", "'18446744073709551615'", "16777216T"])
					{
						write(path, "workspaces: {}\nsandbox: {limits: {" ~ section ~ ": {"
							~ field ~ ": " ~ scalar ~ "}}}\n");
						auto error = collectException!ConfigFileException(loadConfig(configDir));
						assert(error !is null, scalar);
						assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
						assert(error.msg.canFind(field), error.msg);
					}

			write(path, "workspaces: {}\nsandbox: {limits: {memory: {max: ~, high: null}, swap: {max: null}}}\n");
			auto limits = loadConfig(configDir).sandbox.limits;
			assert(!limits.memory.max.set && !limits.memory.high.set && !limits.swap.max.set);

			write(path, "workspaces: {}\nsandbox: {limits: {memory: {max: 18446744073709551615}}}\n");
			auto oversized = collectException!ConfigFileException(loadConfig(configDir));
			assert(oversized !is null && oversized.kind == ConfigErrorKind.syntax);
			assert(oversized.path == path, oversized.msg);
		});
	}

	version (linux) unittest // All sandbox layers reject a zero max or high.
	{
		import std.exception : collectException;
		import std.format : format;

		withConfigFileFixture((string configDir, string path)
		{
			foreach (layout, location; [
				"workspaces: {}\nsandbox: {limits: {memory: {%s: %s}}}":
					"sandbox.limits.memory.",
				"workspaces: {}\nagents: {claude: {sandbox: {limits: {memory: {%s: %s}}}}}":
					"agents['claude'].sandbox.limits.memory.",
				"workspaces: {local: {root: /tmp, sandbox: {limits: {memory: {%s: %s}}}}}":
					"workspaces['local'].sandbox.limits.memory.",
			])
				foreach (field; ["max", "high"])
					foreach (zero; ["0", "0%"])
					{
						write(path, format(layout, field, zero) ~ "\n");
						auto error = collectException!ConfigFileException(loadConfig(configDir));
						assert(error !is null);
						assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
						assert(error.msg.canFind(location ~ field), error.msg);
					}
		});
	}

	version (linux) unittest // Aggregate limits enforce the same property bounds as scoped limits.
	{
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			foreach (spec; [
				["memory", "max", "0"], ["memory", "max", "0%"], ["memory", "max", "8388608T"],
				["memory", "high", "0"], ["memory", "high", "0%"], ["memory", "high", "'18446744073709551615'"],
				["swap", "max", "8388608T"], ["swap", "max", "'18446744073709551615'"],
			])
			{
				write(path, "workspaces: {}\ntotal_agent_limits: {" ~ spec[0] ~ ": {"
					~ spec[1] ~ ": " ~ spec[2] ~ "}}\n");
				auto error = collectException!ConfigFileException(loadConfig(configDir));
				assert(error !is null, spec[2]);
				assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
				assert(error.msg.canFind(spec[1]), error.msg);
			}

			foreach (zero; ["0", "0%"])
			{
				write(path, "workspaces: {}\ntotal_agent_limits: {swap: {max: " ~ zero ~ "}}\n");
				assert(loadConfig(configDir).total_agent_limits.swap.max.value.toSystemd() == zero);
			}
		});
	}

	unittest // Removed memory limit keys fail with configy's unknown-key diagnostic.
	{
		import std.exception : collectException;

		withConfigFileFixture((string configDir, string path)
		{
			foreach (yaml, expected; [
				"workspaces: {}\nsandbox: {memory: {max: 1G}}\n": "limits",
				"workspaces: {}\ntotal_agent_memory: {max: 1G}\n": "Did you mean: total_agent_limits",
				"workspaces: {}\nsandbox: {limits: {memory: {swap_max: 0}}}\n": "swap_max",
			])
			{
				write(path, yaml);
				auto error = collectException!ConfigFileException(loadConfig(configDir));
				assert(error !is null, yaml);
				assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
				assert(error.msg.canFind(expected), error.msg);
			}
		});
	}

	version (linux) unittest // Process limits parse YAML ints/strings and reject invalid values across all sites.
	{
		import std.exception : collectException;
		import std.format : format;

		withConfigFileFixture((string configDir, string path)
		{
			foreach (scalar, expected; ["8192": "8192", "+1": "1", "0x10": "16",
				"infinity": "infinity"])
			{
				write(path, "workspaces: {}\nsandbox: {limits: {processes: {max: " ~ scalar ~ "}}}\n");
				assert(loadConfig(configDir).sandbox.limits.processes.max.value.toSystemd() == expected, scalar);
			}

			foreach (layout; [
				"workspaces: {}\nsandbox: {limits: {processes: {max: %s}}}\n",
				"workspaces: {}\nagents: {claude: {sandbox: {limits: {processes: {max: %s}}}}}\n",
				"workspaces: {local: {root: /tmp, sandbox: {limits: {processes: {max: %s}}}}}\n",
				"workspaces: {}\ntotal_agent_limits: {processes: {max: %s}}\n",
			])
				foreach (scalar; ["0", "4194305", "'50%'", "'100%'", "true", "[1]", "1e3"])
				{
					write(path, format(layout, scalar));
					auto error = collectException!ConfigFileException(loadConfig(configDir));
					assert(error !is null, scalar);
					assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
					assert(error.msg.canFind("processes.max"), error.msg);
				}
		});
	}

	version (linux) unittest // CPU weight parses YAML ints and digit strings and rejects out-of-range values.
	{
		import std.exception : collectException;
		import std.format : format;

		withConfigFileFixture((string configDir, string path)
		{
			foreach (scalar, expected; ["1": "1", "50": "50", "'100'": "100", "10000": "10000", "+1": "1", "0x10": "16"])
			{
				write(path, "workspaces: {}\nsandbox: {limits: {cpu: {weight: " ~ scalar ~ "}}}\n");
				assert(loadConfig(configDir).sandbox.limits.cpu.weight.value.toSystemd() == expected, scalar);
			}

			foreach (layout; [
				"workspaces: {}\nsandbox: {limits: {cpu: {weight: %s}}}\n",
				"workspaces: {}\nagents: {claude: {sandbox: {limits: {cpu: {weight: %s}}}}}\n",
				"workspaces: {local: {root: /tmp, sandbox: {limits: {cpu: {weight: %s}}}}}\n",
				"workspaces: {}\ntotal_agent_limits: {cpu: {weight: %s}}\n",
			])
				foreach (scalar; ["0", "10001", "idle", "infinity", "50%", "true", "[1]", "1e2"])
				{
					write(path, format(layout, scalar));
					auto error = collectException!ConfigFileException(loadConfig(configDir));
					assert(error !is null, scalar);
					assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
					assert(error.msg.canFind("cpu.weight"), error.msg);
				}
		});
	}

	unittest // The runtime config package re-exports configPath.
	{
		import cydo.runtime.config.paths : pathsConfigPath = configPath,
			userTaskTypesPath, userDefsDir;

		auto scratch = TestDir("cfg");
		auto configDir = scratch.path;
		assert(configPath(configDir) == buildPath(configDir, "config.yaml"));
		assert(pathsConfigPath(configDir) == configPath(configDir));
		assert(userTaskTypesPath(configDir) == buildPath(configDir, "task-types.yaml"));
		assert(userDefsDir(configDir) == buildPath(configDir, "defs"));
	}

	version (Posix) unittest
	{
		import std.file : symlink;

		auto scratch = TestDir("cfg");
		auto root = realPath(scratch.path);

		auto workspace = buildPath(root, "workspace");
		auto workspaceLink = buildPath(root, "workspace-link");
		auto missing = buildPath(root, "missing", "workspace");
		auto regularFile = buildPath(root, "file");
		mkdirRecurse(workspace);
		symlink(workspace, workspaceLink);
		write(regularFile, "file");

		CydoConfig loaded;
		loaded.workspaces = [WorkspaceConfig("real", workspace),
			WorkspaceConfig("link", workspaceLink)];
		applyPostLoadFixups(loaded);
		assert(loaded.workspaces[0].root == buildNormalizedPath(realPath(workspace)));
		assert(loaded.workspaces[1].root == loaded.workspaces[0].root);

		CydoConfig reloaded;
		reloaded.workspaces = [WorkspaceConfig("link", workspaceLink)];
		applyPostLoadFixups(reloaded);
		assert(reloaded.workspaces[0].root == loaded.workspaces[0].root);

		CydoConfig legacy;
		legacy.workspaces = [WorkspaceConfig("missing", missing)];
		applyPostLoadFixups(legacy);
		assert(legacy.workspaces[0].root == buildNormalizedPath(missing));

		CydoConfig invalid;
		invalid.workspaces = [WorkspaceConfig("file", regularFile)];
		assertThrown!Exception(applyPostLoadFixups(invalid));
	}

	private enum workspacesYAML = "workspaces:\n  local:\n    root: /tmp\n";

	unittest
	{
		parseYamlConfigString!CydoConfig(workspacesYAML, "/dev/null");
		parseYamlConfigString!CydoConfig(workspacesYAML ~ "ui: {}\n", "/dev/null");
	}

	unittest
	{
		try
		{
			parseYamlConfigString!CydoConfig(workspacesYAML ~ "system_keyword: ''\n", "/dev/null");
			assert(false, "expected an empty system keyword to be rejected");
		}
		catch (Exception e)
		{
			assert(e.toString().canFind("system_keyword must be nonempty"));
		}
	}

	// 1. A scalar entry parses to model == the scalar, effort == "".
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      small: haiku\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
		auto spec = config.agents["my-claude"].model_aliases["small"];
		assert(spec.model == "haiku");
		assert(spec.effort == "");
	}

	// 2. A mapping entry with both keys parses both.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      large:\n        model: opus\n        effort: high\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
		auto spec = config.agents["my-claude"].model_aliases["large"];
		assert(spec.model == "opus");
		assert(spec.effort == "high");
	}

	// 3. A mapping entry with only effort: keeps model empty ("keep the class default").
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      large:\n        effort: high\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
		auto spec = config.agents["my-claude"].model_aliases["large"];
		assert(spec.model == "");
		assert(spec.effort == "high");
	}

	// 4. A mapping entry with only model: leaves effort empty.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      large:\n        model: opus\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
		auto spec = config.agents["my-claude"].model_aliases["large"];
		assert(spec.model == "opus");
		assert(spec.effort == "");
	}

	// 5. Scalar and mapping entries coexist in the same model_aliases map.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      small: haiku\n      large:\n        model: opus\n        effort: high\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
		auto aliases = config.agents["my-claude"].model_aliases;
		assert(aliases["small"].model == "haiku");
		assert(aliases["large"].model == "opus");
		assert(aliases["large"].effort == "high");
	}

	// 6. A sequence value throws, mentioning the config path and the expected shape.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      large: [a, b]\n";
		try
		{
			parseYamlConfigString!CydoConfig(yaml, "/dev/null");
			assert(false, "expected a ConfigException");
		}
		catch (Exception e)
		{
			assert(e.toString().canFind("agents[my-claude].model_aliases[large]"));
			assert(e.toString().canFind("expected a model name or a mapping"));
		}
	}

	// 7. An unknown key inside the mapping form throws (configy's strict mode).
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      large:\n        modle: opus\n";
		try
		{
			parseYamlConfigString!CydoConfig(yaml, "/dev/null");
			assert(false, "expected a ConfigException");
		}
		catch (Exception e)
		{
			assert(e.toString().canFind("agents[my-claude].model_aliases[large]"));
			assert(e.toString().canFind("modle"));
		}
	}

	// 8. effort on an agent with an explicit `driver: copilot` throws.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-copilot:\n    driver: copilot\n"
			~ "    model_aliases:\n      large:\n        effort: high\n";
		try
		{
			parseYamlConfigString!CydoConfig(yaml, "/dev/null");
			assert(false, "expected a ConfigException");
		}
		catch (Exception e)
		{
			assert(e.toString().canFind("my-copilot"));
			assert(e.toString().canFind("large"));
			assert(e.toString().canFind("copilot"));
			assert(e.toString().canFind("does not support"));
		}
	}

	// 9. effort on a key-inferred copilot agent throws the same message.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  copilot:\n"
			~ "    model_aliases:\n      large:\n        effort: high\n";
		try
		{
			parseYamlConfigString!CydoConfig(yaml, "/dev/null");
			assert(false, "expected a ConfigException");
		}
		catch (Exception e)
		{
			assert(e.toString().canFind("copilot"));
			assert(e.toString().canFind("large"));
			assert(e.toString().canFind("does not support"));
		}
	}

	// 10. effort on a claude agent and on a codex agent parses without throwing.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      large:\n        effort: high\n"
			~ "  my-codex:\n    driver: codex\n"
			~ "    model_aliases:\n      large:\n        effort: high\n";
		parseYamlConfigString!CydoConfig(yaml, "/dev/null");
	}

	// 11. An arbitrary, unrecognised effort value on claude parses without throwing.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-claude:\n    driver: claude\n"
			~ "    model_aliases:\n      large:\n        effort: some-future-level\n";
		parseYamlConfigString!CydoConfig(yaml, "/dev/null");
	}

	// 12. A model-only alias on a copilot agent parses without throwing.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  my-copilot:\n    driver: copilot\n"
			~ "    model_aliases:\n      small: gpt-4.1\n      large:\n        model: gpt-4.1\n";
		parseYamlConfigString!CydoConfig(yaml, "/dev/null");
	}

	// 13. An agent whose key is not a driver name and has no driver: field, with
	// effort set, parses without throwing from validate() — resolveConfig
	// reports the "driver field is required" error, not validate().
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  custom:\n"
			~ "    model_aliases:\n      large:\n        effort: high\n";
		parseYamlConfigString!CydoConfig(yaml, "/dev/null");
	}

	// 14. A permissions block parses at every layer, recording which fields
	// each layer sets.
	unittest
	{
		auto yaml = "permissions:\n  prompt_timeout: 30\n"
			~ "agents:\n  claude-auto:\n    driver: claude\n"
			~ "    permissions:\n      auto_mode: true\n"
			~ "workspaces:\n  local:\n    root: /tmp\n"
			~ "    permissions:\n      policy: ask\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
		assert(config.permissions.prompt_timeout.set);
		assert(config.permissions.prompt_timeout == 30);
		assert(!config.permissions.auto_mode.set);
		auto agent = config.agents["claude-auto"].permissions;
		assert(agent.auto_mode.set && agent.auto_mode);
		assert(!agent.policy.set);
		auto workspace = config.workspaces[0].permissions;
		assert(workspace.policy.set && workspace.policy == "ask");
		assert(!workspace.auto_mode.set);
	}

	@("Codex approval policies parse at every permissions layer")
	unittest
	{
		auto yaml = "permissions: {approval_policy: untrusted}\n"
			~ "agents:\n  codex:\n    permissions: {approval_policy: on_request, policy: ask}\n"
			~ "workspaces:\n  local:\n    root: /tmp\n    permissions: {approval_policy: never}\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
		assert(config.permissions.approval_policy.set
			&& config.permissions.approval_policy.value == CodexApprovalPolicy.untrusted);
		auto agent = config.agents["codex"].permissions;
		assert(agent.approval_policy.set && agent.approval_policy.value == CodexApprovalPolicy.on_request);
		assert(agent.policy.set && agent.policy == "ask");
		auto workspace = config.workspaces[0].permissions;
		assert(workspace.approval_policy.set && workspace.approval_policy.value == CodexApprovalPolicy.never);
	}

	@("A Claude agent entry rejects approval_policy")
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  claude:\n"
			~ "    permissions: {approval_policy: untrusted}\n";
		try
		{
			parseYamlConfigString!CydoConfig(yaml, "/dev/null");
			assert(false, "expected approval_policy validation to fail");
		}
		catch (Exception e)
			assert(e.toString().canFind("agents['claude'].permissions.approval_policy"), e.toString());
	}

	// 15. Codex does not support the Claude classifier.
	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  codex:\n"
			~ "    permissions:\n      auto_mode: true\n";
		try
		{
			parseYamlConfigString!CydoConfig(yaml, "/dev/null");
			assert(false, "expected a ConfigException");
		}
		catch (Exception e)
		{
			assert(e.toString().canFind("agents['codex'].permissions"));
			assert(e.toString().canFind("only Claude supports the permission classifier"));
		}
	}

	unittest
	{
		auto yaml = workspacesYAML ~ "agents:\n  agy-work:\n    driver: agy\n"
			~ "    permissions:\n      policy: ask\n      prompt_timeout: 30\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
		assert(config.agents["agy-work"].permissions.policy == "ask");
		assertThrown(parseYamlConfigString!CydoConfig(
			yaml ~ "      auto_mode: true\n", "/dev/null"));
	}

	// 16. The old flat workspace keys are rejected (configy's strict mode).
	unittest
	{
		auto yaml = "workspaces:\n  local:\n    root: /tmp\n    auto_mode: true\n";
		assertThrown!Exception(parseYamlConfigString!CydoConfig(yaml, "/dev/null"));
	}

	// Disk cleanup has a positive, wide threshold and preserves its default.
	unittest
	{
		assert(parseYamlConfigString!CydoConfig(workspacesYAML, "/dev/null")
			.disk_cleanup_threshold_bytes == 10_485_760);
		assert(parseYamlConfigString!CydoConfig(workspacesYAML
			~ "disk_cleanup_threshold_bytes: 4294967296\n", "/dev/null")
			.disk_cleanup_threshold_bytes == 4_294_967_296L);
		foreach (value; ["0", "-1", "\"9223372036854775808\""])
		{
			bool rejected;
			try
				parseYamlConfigString!CydoConfig(workspacesYAML
					~ "disk_cleanup_threshold_bytes: " ~ value ~ "\n", "/dev/null");
			catch (Exception e)
			{
				assert(e.toString.canFind("disk_cleanup_threshold_bytes"),
					value ~ ": " ~ e.toString);
				rejected = true;
			}
			assert(rejected);
		}
		assertThrown!Exception(parseYamlConfigString!CydoConfig(workspacesYAML
			~ "disk_cleanup_threshold_bytes: 9223372036854775808\n", "/dev/null"));
	}
}

unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.format : format;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (layer; [
		["workspaces: {}\nsandbox: {unsandboxed_command_execution: %s}\n", "sandbox"],
		["workspaces: {}\nagents: {codex: {sandbox: {unsandboxed_command_execution: %s}}}\n",
			"agents['codex'].sandbox"],
		["workspaces: {local: {root: /tmp, sandbox: {unsandboxed_command_execution: %s}}}\n",
			"workspaces['local'].sandbox"],
	])
	{
		foreach (valid; ["no", "yes", "ask"])
		{
			auto cfg = parseYamlConfigString!CydoConfig(format(layer[0], valid), "config.yaml");
			switch (layer[1])
			{
				case "sandbox":
					assert(cfg.sandbox.unsandboxed_command_execution.value == valid);
					break;
				case "agents['codex'].sandbox":
					assert(cfg.agents["codex"].sandbox.unsandboxed_command_execution.value == valid);
					break;
				default:
					assert(cfg.workspaces[0].sandbox.unsandboxed_command_execution.value == valid);
					break;
			}
		}
		foreach (invalid; ["on", "maybe", "'{{ \"a\" if }}'"])
		{
			auto error = collectException(parseYamlConfigString!CydoConfig(
				format(layer[0], invalid), "config.yaml"));
			assert(error && error.toString().canFind(layer[1])
				&& error.toString().canFind("unsandboxed commands"));
		}
	}

	auto settings = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nagents: {codex: {permissions: {prompt_timeout: 30, policy: ask}}}\n",
		"config.yaml");
	assert(settings.agents["codex"].permissions.prompt_timeout.value == 30);
	assert(settings.agents["codex"].permissions.policy.value == "ask");
}

unittest // Claude usage polling accepts both a turn count and a duration.
{
	import core.time : minutes;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nagents: {claude: {usage_polling_period: {turns: 3, timespan: {minutes: 20}}}}\n",
		"config.yaml");
	auto period = config.agents["claude"].usage_polling_period;
	assert(period.set);
	assert(period.value.turns.set && period.value.turns.value == 3);
	assert(period.value.timespan.set && period.value.timespan.value == 20.minutes);
}

unittest // A custom agent can opt in through its explicit Claude driver.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nagents: {my-claude: {driver: claude, usage_polling_period: {turns: 1}}}\n",
		"config.yaml");
	auto period = config.agents["my-claude"].usage_polling_period;
	assert(period.set);
	assert(period.value.turns.set && period.value.turns.value == 1);
	assert(!period.value.timespan.set);
}

unittest // Usage polling uses the default when no period is configured.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nagents: {claude: {}}\n", "config.yaml");
	auto period = config.agents["claude"].effectiveUsagePollingPeriod(AgentDriver.claude);
	assert(period.turns.set && period.turns.value == 1);
	assert(period.timespan.set && period.timespan.value == 20.minutes);
	assert(!period.disabled);
	assert(period == defaultUsagePollingPeriod(AgentDriver.claude).get);
	foreach (driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot, AgentDriver.pi])
		assert(driverSupportsPlanUsage(driver) == (driver == AgentDriver.claude || driver == AgentDriver.codex));

	config = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nagents: {claude: {usage_polling_period: never}}\n", "config.yaml");
	assert(config.agents["claude"].effectiveUsagePollingPeriod(AgentDriver.claude).disabled);
}

unittest // Usage polling requires a driver with plan usage.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.format : format;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto agyConfig = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nagents: {agy: {usage_polling_period: {turns: 2}}}\n",
		"config.yaml");
	assert(agyConfig.agents["agy"].usage_polling_period.set);
	assert(agyConfig.agents["agy"].usage_polling_period.value.turns.value == 2);

	foreach (agent; ["copilot", "pi"])
	{
		auto error = collectException(parseYamlConfigString!CydoConfig(format(
			"workspaces: {}\nagents: {%s: {usage_polling_period: never}}\n", agent),
			"config.yaml"));
		assert(error, agent);
		assert(error.toString().canFind(format("agents['%s'].usage_polling_period", agent)),
			error.toString());
		assert(error.toString().canFind("does not support plan usage"), error.toString());
	}
}

unittest // A polling period must specify at least one positive interval.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (testCase; [
		["{}", "set turns or timespan"],
		["{turns: 0}", "turns must be positive"],
		["{timespan: {seconds: 0}}", "timespan must be positive"],
	])
	{
		auto error = collectException(parseYamlConfigString!CydoConfig(
			"workspaces: {}\nagents: {claude: {usage_polling_period: " ~ testCase[0] ~ "}}\n",
			"config.yaml"));
		assert(error, testCase[0]);
		assert(error.toString().canFind("agents['claude'].usage_polling_period")
			&& error.toString().canFind(testCase[1]), error.toString());
	}
}

unittest // A polling duration must be a mapping of known units.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (timespan; ["soon", "{fortnights: 1}"])
	{
		auto error = collectException(parseYamlConfigString!CydoConfig(
			"workspaces: {}\nagents: {claude: {usage_polling_period: {timespan: " ~ timespan ~ "}}}\n",
			"config.yaml"));
		assert(error, timespan);
		assert(error.toString().canFind("usage_polling_period.timespan"), error.toString());
	}
}

unittest
{
	import std.exception : assertThrown;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nui: { usage: { coloring: percent, remaining: true } }\n",
		"config.yaml");
	assert(config.ui.usage.coloring == UsageColoring.percent);
	assert(config.ui.usage.remaining);

	assertThrown!Exception(parseYamlConfigString!CydoConfig(
		"workspaces: {}\nui: { usage: { coloring: rainbow } }\n", "config.yaml"));
}

unittest // Sidebar order defaults to oldest first at every optional level.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (ui; ["", "ui: {}\n", "ui: { sidebar: {} }\n"])
	{
		auto config = parseYamlConfigString!CydoConfig(
			"workspaces: {}\n" ~ ui, "config.yaml");
		assert(config.ui.sidebar.order == SidebarOrder.oldest_first);
	}
}

unittest // Sidebar order accepts both directions and rejects unknown values.
{
	import std.exception : assertThrown;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	enum prefix = "workspaces: {}\nui: { sidebar: { order: ";
	assert(parseYamlConfigString!CydoConfig(
		prefix ~ "oldest_first } }\n", "config.yaml").ui.sidebar.order == SidebarOrder.oldest_first);
	assert(parseYamlConfigString!CydoConfig(
		prefix ~ "newest_first } }\n", "config.yaml").ui.sidebar.order == SidebarOrder.newest_first);
	assertThrown!Exception(parseYamlConfigString!CydoConfig(
		prefix ~ "recent_first } }\n", "config.yaml"));
}

unittest // Sidebar sort defaults to creation at every optional level.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (ui; ["", "ui: {}\n", "ui: { sidebar: {} }\n"])
	{
		auto config = parseYamlConfigString!CydoConfig(
			"workspaces: {}\n" ~ ui, "config.yaml");
		assert(config.ui.sidebar.sort == SidebarSort.creation);
	}
}

unittest // Sidebar sort accepts both modes and rejects unknown values.
{
	import std.exception : assertThrown;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	enum prefix = "workspaces: {}\nui: { sidebar: { sort: ";
	assert(parseYamlConfigString!CydoConfig(
		prefix ~ "creation } }\n", "config.yaml").ui.sidebar.sort == SidebarSort.creation);
	assert(parseYamlConfigString!CydoConfig(
		prefix ~ "activity } }\n", "config.yaml").ui.sidebar.sort == SidebarSort.activity);
	assertThrown!Exception(parseYamlConfigString!CydoConfig(
		prefix ~ "alphabetical } }\n", "config.yaml"));
}

unittest // Session lifetime defaults to seven days and accepts durations up to the cookie cap.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	enum yaml = "workspaces: {}\n";
	assert(parseYamlConfigString!CydoConfig(yaml, "config.yaml").auth.lifetimeSeconds() == 604800);
	assert(parseYamlConfigString!CydoConfig(
		yaml ~ "auth: {session_lifetime: {days: 30}}\n", "config.yaml")
		.auth.lifetimeSeconds() == 2592000);
	assert(parseYamlConfigString!CydoConfig(
		yaml ~ "auth: {session_lifetime: {days: 400}}\n", "config.yaml")
		.auth.lifetimeSeconds() == 400L * 24 * 60 * 60);
}

unittest // Session lifetime must use whole seconds, exceed the touch interval, and fit the cookie cap.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (testCase; [
		["{hours: 2, msecs: 1}", "must be a whole number of seconds"],
		["{hours: 1}", "must exceed one hour"],
		["{seconds: 0}", "must exceed one hour"],
		["{seconds: -1}", "must exceed one hour"],
		["{days: 400, seconds: 1}", "must not exceed the browser cookie cap of 400 days"],
		["{days: 401}", "must not exceed the browser cookie cap of 400 days"],
	])
	{
		auto error = collectException(parseYamlConfigString!CydoConfig(
			"workspaces: {}\nauth: {session_lifetime: " ~ testCase[0] ~ "}\n", "config.yaml"));
		assert(error, testCase[0]);
		assert(error.toString().canFind("auth.session_lifetime " ~ testCase[1]), error.toString());
	}
}

unittest
{
	import std.exception : assertThrown;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nui: { history: { initial_events: 50 } }\n", "config.yaml");
	assert(config.ui.history.initial_events == 50);

	assertThrown!Exception(parseYamlConfigString!CydoConfig(
		"workspaces: {}\nui: { history: { initial_events: 0 } }\n", "config.yaml"));
}

unittest // A pool preserves member order and stays out of runnable iteration.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  work: {driver: claude}
  home: {driver: claude}
  shared:
    display_name: Shared Claude
    pool: {members: [home, work], strategy: least_recently_used}
YAML", "config.yaml");

	auto pool = config.agents.pools["shared"];
	assert(pool.display_name == "Shared Claude");
	assert(pool.pool.members == ["home", "work"]);
	assert(pool.pool.strategy == PoolStrategy.least_recently_used);
	size_t runnableCount;
	foreach (name, ref agent; config.agents)
	{
		assert(name == "work" || name == "home", name);
		++runnableCount;
	}
	assert(runnableCount == 2);
}

unittest // Pool schema errors identify the offending field.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.format : format;
	import std.typecons : tuple;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (testCase; [
		tuple("driver: claude, pool: {members: [work], strategy: round_robin}", "driver", "Key is not a valid member"),
		tuple("sandbox: {}, pool: {members: [work], strategy: round_robin}", "sandbox", "Key is not a valid member"),
		tuple("pool: {members: [work]}", "pool.strategy", "Required"),
	])
	{
		auto yaml = format!"workspaces: {}\nagents: {work: {driver: claude}, shared: {%s}}\n"(testCase[0]);
		auto error = collectException(parseYamlConfigString!CydoConfig(yaml, "config.yaml"));
		assert(error !is null, yaml);
		auto diagnostic = error.toString();
		assert(diagnostic.canFind("agents[shared]." ~ testCase[1]), diagnostic);
		assert(diagnostic.canFind(testCase[2]), diagnostic);
	}
}

unittest // Rendered task retention defaults apply even when the ui section is omitted.
{
	import core.time : minutes, seconds;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (ui; ["", "ui: {}\n"])
	{
		auto config = parseYamlConfigString!CydoConfig(
			"workspaces: {}\n" ~ ui, "config.yaml");
		assert(config.ui.performance.rendered_tasks.target == 4);
		assert(config.ui.performance.rendered_tasks.unrenderAfter() == 5.minutes);
		assert(config.ui.performance.rendered_tasks.idleDelay() == 2.seconds);
	}
}

unittest // Rendered task retention accepts a target of one and millisecond durations.
{
	import core.time : msecs;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
ui:
  performance:
    rendered_tasks:
      target: 1
      unrender_after: {msecs: 125}
      idle_delay: {msecs: 75}
YAML", "config.yaml");
	assert(config.ui.performance.rendered_tasks.target == 1);
	assert(config.ui.performance.rendered_tasks.unrenderAfter() == 125.msecs);
	assert(config.ui.performance.rendered_tasks.idleDelay() == 75.msecs);
}

unittest // Rendered task retention rejects invalid limits and names the offending field.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (testCase; [
		["target", "0"],
		["target", "-1"],
		["unrender_after", "{msecs: 0}"],
		["unrender_after", "{msecs: -1}"],
		["idle_delay", "{msecs: 0}"],
		["idle_delay", "{msecs: -1}"],
	])
	{
		auto error = collectException(parseYamlConfigString!CydoConfig(
			"workspaces: {}\nui:\n  performance:\n    rendered_tasks:\n      " ~ testCase[0] ~ ": " ~ testCase[1] ~ "\n", "config.yaml"));
		assert(error, testCase[0]);
		assert(error.toString().canFind("ui.performance.rendered_tasks." ~ testCase[0]), error.toString());
	}
}

unittest // Codex polls on time alone by default and supports disabling polls.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nagents: {codex: {}, manual: {driver: codex, usage_polling_period: never}}\n",
		"config.yaml");
	auto period = config.agents["codex"].effectiveUsagePollingPeriod(AgentDriver.codex);
	assert(!period.turns.set && period.timespan.set && period.timespan.value == 20.minutes);
	assert(!period.disabled);
	assert(config.agents["manual"].effectiveUsagePollingPeriod(AgentDriver.codex).disabled);
}

@("wait_until defaults and validation")
unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto defaults = parseYamlConfigString!CydoConfig("workspaces: {}\n", "config.yaml");
	assert(defaults.wait_until.minInterval() == 1.minutes);
	assert(defaults.wait_until.defaultInterval() == 5.minutes);
	assert(defaults.wait_until.checkTimeout() == 1.minutes);
	assert(defaults.wait_until.max_output_bytes == 16_384);

	auto custom = parseYamlConfigString!CydoConfig(
		"workspaces: {}\nwait_until:\n  min_interval: {seconds: 10}\n  default_interval: {seconds: 10}\n  check_timeout: {seconds: 30}\n  max_output_bytes: 4096\n",
		"config.yaml");
	assert(custom.wait_until.minInterval() == 10.seconds);
	assert(custom.wait_until.defaultInterval() == 10.seconds);
	assert(custom.wait_until.checkTimeout() == 30.seconds);
	assert(custom.wait_until.max_output_bytes == 4096);

	foreach (testCase; [
		["min_interval: {seconds: 0}", "wait_until.min_interval"],
		["min_interval: {seconds: -5}", "wait_until.min_interval"],
		["min_interval: {msecs: 1500}", "wait_until.min_interval"],
		["default_interval: {seconds: 0}", "wait_until.default_interval"],
		["default_interval: {seconds: -1}", "wait_until.default_interval"],
		["default_interval: {msecs: 1500}", "wait_until.default_interval"],
		["check_timeout: {seconds: 0}", "wait_until.check_timeout"],
		["check_timeout: {seconds: -1}", "wait_until.check_timeout"],
		["check_timeout: {msecs: 500}", "wait_until.check_timeout"],
		["max_output_bytes: 0", "wait_until.max_output_bytes"],
		["max_output_bytes: -1", "wait_until.max_output_bytes"],
		["min_interval: {minutes: 10}\n  default_interval: {minutes: 5}", "wait_until.default_interval"],
		["min_interval: {minutes: 10}", "wait_until.default_interval"],
	])
	{
		auto error = collectException(parseYamlConfigString!CydoConfig(
			"workspaces: {}\nwait_until:\n  " ~ testCase[0] ~ "\n", "config.yaml"));
		assert(error !is null, testCase[0]);
		assert(error.toString().canFind(testCase[1]), error.toString());
	}
}
