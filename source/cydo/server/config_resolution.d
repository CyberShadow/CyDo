module cydo.server.config_resolution;

import cydo.foundation.platform.features : Feature, Platform, currentPlatform, requireDriverSupport, requireFeature;
import cydo.foundation.platform.path : bestEffortProjectPathIdentity;

import cydo.protocol : PoolStrategy;

version (unittest)
{
	import core.time : Duration, msecs;
	import std.file : exists;
	import std.path : buildPath, dirName;

	import ae.sys.timing : TimerTask, setTimeout;

	import cydo.agent.drivers.registry : agentRegistry;
	import cydo.foundation.testing : ScopedEnv, TestDir;
	import cydo.runtime.config.paths : userTaskTypesPath;
	import cydo.runtime.config.watcher : ConfigWatcher, ConfigWatcherHost, WatcherTestLifetime;
}

import configy.attributes : SetInfo;

import std.conv : to;
import std.algorithm : canFind, sort;
import std.array : join;
import std.format : format;
import std.exception : enforce;

import cydo.agent.resolver : agentLeaves, effectiveDefaultAgentName, isSelectableAgentName;
import cydo.agent.drivers.registry : availableAgentDrivers;
import cydo.domain.usage.plan_usage : driverSupportsPlanUsage;
import cydo.domain.agents.pool_selection : PoolAllocator;
import cydo.domain.task_types.definition : PromptTemplate, parsePromptTemplateText;
import cydo.domain.tasks.model : defaultTaskDirTemplate;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, ProjectDiscoveryConfig, SandboxConfig,
	WorkspaceConfig, configPath, configWorkspaceName, effectiveDriver, loadConfig;
import cydo.runtime.launch.sandbox_resolver : validateSandboxIsolation;
import cydo.runtime.launch.types : TaskIsolationOverrides;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;

void resolveConfig(ref CydoConfig config, Platform platform = currentPlatform)
{
	// Pass 1: infer driver from the AA key when it matches a known driver name
	foreach (name, ref ac; config.agents)
	{
		if (!ac.driver.set)
		{
			auto driver = effectiveDriver(name, ac);
			if (driver.isNull)
				throw new Exception(
					"agents['" ~ name ~ "']: driver field is required (not a known driver name)");
			ac.driver = SetInfo!AgentDriver(driver.get, true);
		}
		auto driverName = to!string(ac.driver.value);
		requireDriverSupport(driverName, format!"agents['%s'].driver (%s)"(name, driverName), platform);
	}

	validatePools(config, platform);

	// Pass 2: synthesize default entries for uncovered drivers with unused names
	foreach (reg; availableAgentDrivers(platform))
	{
		if (reg.name in config.agents.pools)
			continue;
		auto driverEnum = to!AgentDriver(reg.name);
		bool covered = false;
		foreach (name, ref ac; config.agents)
		{
			if (name == reg.name) { covered = true; break; }
			if (ac.driver.set && ac.driver.value == driverEnum) { covered = true; break; }
		}
		if (!covered)
		{
			AgentConfig synthesized;
			synthesized.driver = SetInfo!AgentDriver(driverEnum, true);
			config.agents[reg.name] = synthesized;
		}
	}

	if (config.default_agent.length > 0)
	{
		if (!isSelectableAgentName(config, config.default_agent))
		{
			requireDriverSupport(config.default_agent, "default_agent (" ~ config.default_agent ~ ")", platform);
			throw new Exception("default_agent references unknown configured agent: "
				~ config.default_agent);
		}
		enforce(!isHiddenAgent(config, config.default_agent),
			"default_agent references hidden configured agent: " ~ config.default_agent);
	}
	else
	{
		auto implicitDefault = effectiveDefaultAgentName(config, "", platform);
		enforce(!isHiddenAgent(config, implicitDefault),
			"Implicit default agent '" ~ implicitDefault ~ "' is hidden; set default_agent to a visible agent");
		config.default_agent = implicitDefault;
	}

	foreach (ref ws; config.workspaces)
	{
		if (ws.default_agent.length && !isSelectableAgentName(config, ws.default_agent))
		{
			requireDriverSupport(ws.default_agent,
				format!"workspaces['%s'].default_agent (%s)"(ws.name, ws.default_agent), platform);
			throw new Exception("Workspace '" ~ ws.name
				~ "' default_agent references unknown configured agent: " ~ ws.default_agent);
		}
		if (ws.default_agent.length && isHiddenAgent(config, ws.default_agent))
			throw new Exception("Workspace '" ~ ws.name
				~ "' default_agent references hidden configured agent: " ~ ws.default_agent);
		if (!ws.allowed_agents.set)
			continue;
		foreach (name; ws.allowed_agents.value)
			if (!isSelectableAgentName(config, name))
			{
				requireDriverSupport(name, format!"workspaces['%s'].allowed_agents (%s)"(ws.name, name), platform);
				throw new Exception(format("workspaces['%s'].allowed_agents: '%s' is not a configured agent",
					ws.name, name));
			}
		auto defaultAgent = ws.default_agent.length ? ws.default_agent : config.default_agent;
		if (!ws.allowed_agents.value.canFind(defaultAgent))
			throw new Exception(format(
				"workspace '%s' allows [%s] but its default agent is '%s'; set workspaces['%s'].default_agent",
				ws.name, ws.allowed_agents.value.join(", "), defaultAgent, ws.name));
	}

	if (platform == Platform.windows)
		validatePlatformSandbox(config, platform);
}

private bool isHiddenAgent(const ref CydoConfig config, string name)
{
	if (auto pool = name in config.agents.pools)
		return pool.hidden;
	return config.agents[name].hidden;
}

private void validatePlatformSandbox(const ref CydoConfig config, Platform platform)
{
	if (config.total_agent_limits.anySet())
		requireFeature(Feature.limits, "total_agent_limits", platform);

	validatePlatformSandboxLayer(config.sandbox, "sandbox", platform);
	// The HEIC helper jail uses the global filesystem and process settings.
	validateSandboxIsolation(config.sandbox, SandboxConfig.init, SandboxConfig.init, TaskIsolationOverrides.init,
		null, null, platform, false);
	foreach (name, ref agent; config.agents)
	{
		auto source = format!"agents['%s'].sandbox"(name);
		validatePlatformSandboxLayer(agent.sandbox, source, platform);
		validateSandboxIsolation(config.sandbox, agent.sandbox, SandboxConfig.init, TaskIsolationOverrides.init,
			source, null, platform);
	}
	foreach (ref ws; config.workspaces)
	{
		auto source = format!"workspaces['%s'].sandbox"(ws.name);
		validatePlatformSandboxLayer(ws.sandbox, source, platform);
		validateSandboxIsolation(config.sandbox, SandboxConfig.init, ws.sandbox, TaskIsolationOverrides.init,
			null, source, platform);
		foreach (name, ref agent; config.agents)
		{
			if (ws.allowed_agents.set && !ws.allowed_agents.value.canFind!(allowed =>
				agentLeaves(config, allowed).canFind(name)))
				continue;
			validateSandboxIsolation(config.sandbox, agent.sandbox, ws.sandbox, TaskIsolationOverrides.init,
				format!"agents['%s'].sandbox"(name), source, platform);
		}
	}
}

private void validatePlatformSandboxLayer(const ref SandboxConfig sandbox, string source, Platform platform)
{
	if (sandbox.paths.length)
		requireFeature(Feature.sandboxPaths, source ~ ".paths", platform);
	if (sandbox.git.name.length || sandbox.git.email.length
		|| (sandbox.git.agent_identity.set && sandbox.git.agent_identity.value))
		requireFeature(Feature.sandboxGitIdentity, source ~ ".git", platform);
	if (sandbox.limits.anySet())
		requireFeature(Feature.limits, source ~ ".limits", platform);
	if (sandbox.unsandboxed_command_execution.set
		&& ["yes", "ask"].canFind(sandbox.unsandboxed_command_execution.value))
		requireFeature(Feature.unsandboxedCommand, source ~ ".unsandboxed_command_execution", platform);
}

private void validatePools(ref CydoConfig config, Platform platform)
{
	foreach (name, ref pool; config.agents.pools)
	{
		auto path = format!"agents[%s].pool"(name);
		auto spec = pool.pool;
		enforce(spec.members.length > 0, path ~ ".members: must not be empty");
		enforce(spec.score_formula.set == (spec.strategy == PoolStrategy.score),
			path ~ ".score_formula: required with score and forbidden with other strategies");

		bool[string] seen;
		foreach (member; spec.members)
		{
			auto memberPath = format!"%s.members: member '%s'"(path, member);
			enforce(member !in seen, memberPath ~ " is duplicated");
			seen[member] = true;
			if (member !in config.agents.pools && member !in config.agents)
			{
				requireDriverSupport(member, memberPath, platform);
				throw new Exception(memberPath ~ " is an unknown agent");
			}
		}
	}

	string[] path;
	size_t[string] active;
	bool[string] visited;
	void visit(string name)
	{
		if (auto depth = name in active)
			throw new Exception(format!"agents[%s].pool.members: cycle %s"(name,
				(path[*depth .. $] ~ name).join(" → ")));
		if (name in visited)
			return;

		active[name] = path.length;
		path ~= name;
		foreach (member; config.agents.pools[name].pool.members)
			if (member in config.agents.pools)
				visit(member);
		path.length--;
		active.remove(name);
		visited[name] = true;
	}

	foreach (name; config.agents.pools.keys.sort)
		visit(name);

	foreach (name, ref pool; config.agents.pools)
	{
		if (pool.pool.strategy != PoolStrategy.score)
			continue;

		foreach (member; config.agents.leaves(name))
		{
			auto memberPath = format!"agents[%s].pool.members: member '%s'"(name, member);
			auto agent = &config.agents[member];
			enforce(driverSupportsPlanUsage(agent.driver.value), memberPath ~ " does not support plan usage");
			enforce(agent.driver.value != AgentDriver.agy,
				memberPath ~ " does not support account-wide plan usage");
			enforce(!agent.effectiveUsagePollingPeriod(agent.driver.value).disabled, memberPath ~ " sets usage_polling_period to never");
		}
	}
}

PromptTemplate parseRuntimeTaskDir(string configDir, const ref CydoConfig config)
{
	try
		return parsePromptTemplateText(config.task_dir.length > 0 ? config.task_dir : defaultTaskDirTemplate);
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), "task_dir: " ~ e.msg);
}

PoolAllocator.PreparedConfig prepareRuntimePools(string configDir, const ref CydoConfig config)
{
	import std.datetime : Clock;
	try
		return PoolAllocator.prepare(config.agents, Clock.currTime.toUnixTime);
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), e.msg);
}

CydoConfig loadRuntimeConfig(string configDir, scope void delegate(string) onCustomCssPath = null,
	Platform platform = currentPlatform)
{
	auto config = loadConfig(configDir, onCustomCssPath);
	try
	{
		// With the flag off, a user workspace with this name can still offer
		// entry points scoped to it.
		if (config.ui.config_editor)
		{
			enforce(!config.workspaces.canFind!(workspace => workspace.name == configWorkspaceName),
				"workspaces." ~ configWorkspaceName ~ " is reserved when ui.config_editor is enabled");
			config.workspaces ~= WorkspaceConfig(
				name: configWorkspaceName,
				root: bestEffortProjectPathIdentity(configDir),
				allowed_entry_points: SetInfo!(string[])(["configure"], true),
				default_task_type: "configure",
				project_discovery: ProjectDiscoveryConfig("{{ depth == 0 }}", "{{ false }}"),
			);
		}
		resolveConfig(config, platform);
	}
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), e.msg);
	return config;
}

@("Configuration editor discovers only the canonical config directory")
unittest
{
	import cydo.foundation.platform.fs : realPath;
	import cydo.workflow.discovery.scanner : discoverProjects;
	import std.algorithm : filter;
	import std.array : array;
	import std.file : symlink, write;

	auto scratch = TestDir("config-editor-discovery");
	auto home = ScopedEnv(["HOME": scratch.sub("home")]);
	auto dir = scratch.sub("config");
	scratch.sub("config/child/nested");
	auto link = buildPath(scratch.path, "config-link");
	symlink(dir, link);
	auto path = configPath(dir);
	auto expectedRoot = realPath(dir);

	write(path, "workspaces: {}\n");
	auto disabled = loadRuntimeConfig(dir);
	assert(!disabled.ui.config_editor);
	assert(!disabled.workspaces.canFind!(workspace => workspace.name == "cydo-config"));

	write(path, "workspaces: {}\nui: {config_editor: true}\n");
	foreach (configDir; [dir, link])
	{
		auto enabled = loadRuntimeConfig(configDir);
		auto workspaces = enabled.workspaces.filter!(workspace => workspace.name == "cydo-config").array;
		assert(workspaces.length == 1);
		auto workspace = workspaces[0];
		assert(workspace.root == expectedRoot);
		assert(workspace.allowed_entry_points.value == ["configure"]);
		auto projects = discoverProjects(workspace.root, workspace.name, workspace.exclude,
			workspace.project_discovery);
		assert(projects.length == 1);
		assert(projects[0].path == expectedRoot);
	}
}

@("Configuration editor reserves its workspace name only while enabled")
unittest
{
	import cydo.foundation.platform.fs : realPath;
	import cydo.foundation.json : toJson;
	import std.exception : collectException;
	import std.file : write;

	auto scratch = TestDir("config-editor-clash");
	auto home = ScopedEnv(["HOME": scratch.sub("home")]);
	auto dir = scratch.sub("config");
	auto workspaceRoot = scratch.sub("workspace");
	auto path = configPath(dir);
	auto yaml = "workspaces: {cydo-config: {root: " ~ toJson(workspaceRoot) ~ "}}\n";

	write(path, yaml ~ "ui: {config_editor: false}\n");
	auto disabled = loadRuntimeConfig(dir);
	assert(disabled.workspaces.length == 1);
	assert(disabled.workspaces[0].name == "cydo-config");
	assert(disabled.workspaces[0].root == realPath(workspaceRoot));

	write(path, yaml ~ "ui: {config_editor: true}\n");
	auto error = collectException!ConfigFileException(loadRuntimeConfig(dir));
	assert(error !is null);
	assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
	assert(error.msg.canFind("workspaces.cydo-config") && error.msg.canFind("ui.config_editor"),
		error.msg);
}

unittest
{
	CydoConfig config;
	resolveConfig(config);
	assert(config.agents.length == agentRegistry.length);
	assert(config.default_agent == "claude");
	foreach (ref reg; agentRegistry)
	{
		assert((reg.name in config.agents) !is null);
		assert(config.agents[reg.name].driver.set);
		assert(config.agents[reg.name].driver.value == to!AgentDriver(reg.name));
	}
}

unittest
{
	CydoConfig config;
	config.agents["work-claude"] = AgentConfig.init;
	config.agents["work-claude"].driver = SetInfo!AgentDriver(AgentDriver.claude, true);

	resolveConfig(config);

	assert(("work-claude" in config.agents) !is null);
	assert(("claude" in config.agents) is null);
	assert(config.agents.length == agentRegistry.length);
	assert(config.default_agent == "work-claude");
	assert(config.agents["work-claude"].driver.value == AgentDriver.claude);
	assert(config.agents["codex"].driver.value == AgentDriver.codex);
	assert(config.agents["copilot"].driver.value == AgentDriver.copilot);
}

unittest
{
	CydoConfig config;
	config.agents["codex"] = AgentConfig.init;

	resolveConfig(config);

	assert(config.agents["codex"].driver.set);
	assert(config.agents["codex"].driver.value == AgentDriver.codex);
}

@("A named Pi agent takes the place of the synthesized entry and can be selected explicitly")
unittest
{
	import cydo.agent.resolver : createConfiguredAgent;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	enum yaml = "workspaces: {}\nagents: {mine: {driver: pi}}\n";
	auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
	resolveConfig(config);
	assert(("pi" in config.agents) is null);
	assert(createConfiguredAgent(config, "mine").driver == AgentDriver.pi);
	assert(config.default_agent == "claude");

	config = parseYamlConfigString!CydoConfig(yaml ~ "default_agent: mine\n", "/dev/null");
	resolveConfig(config);
	assert(config.default_agent == "mine");
}

unittest
{
	CydoConfig config;
	config.agents["custom"] = AgentConfig.init;

	try
	{
		resolveConfig(config);
		assert(false, "expected resolveConfig to throw");
	}
	catch (Exception e)
		assert(e.msg == "agents['custom']: driver field is required (not a known driver name)");
}

unittest
{
	CydoConfig config;
	AgentConfig workClaude;
	workClaude.driver = typeof(workClaude.driver)(AgentDriver.claude, true);
	config.agents["work-claude"] = workClaude;
	config.default_agent = "claude";

	try
	{
		resolveConfig(config);
		assert(false, "expected resolveConfig to throw");
	}
	catch (Exception e)
		assert(e.msg == "default_agent references unknown configured agent: claude");
}

unittest
{
	CydoConfig config;
	AgentConfig workClaude;
	workClaude.driver = typeof(workClaude.driver)(AgentDriver.claude, true);
	config.agents["work-claude"] = workClaude;
	AgentConfig reviewClaude;
	reviewClaude.driver = typeof(reviewClaude.driver)(AgentDriver.claude, true);
	config.agents["review-claude"] = reviewClaude;

	try
	{
		resolveConfig(config);
		assert(false, "expected resolveConfig to throw");
	}
	catch (Exception e)
		assert(e.msg == "Multiple Claude-configured agents exist; set default_agent explicitly");
}

unittest // Unknown global and workspace default agents are invalid runtime config.
{
	import cydo.runtime.config : configPath;
	import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath, dirName;
	import std.process : environment;
	import std.uuid : randomUUID;

	auto rootScratch = TestDir("cr");
	auto root = buildPath(rootScratch.path, "cydo-config-resolution");
	auto path = configPath(root);
	mkdirRecurse(dirName(path));
	scope (exit)
	{
		rmdirRecurse(root);
	}

	foreach (yaml; ["workspaces: {}\ndefault_agent: nope\n",
		"workspaces: {local: {root: /tmp, default_agent: nope}}\n"])
	{
		write(path, yaml);
		auto error = collectException!ConfigFileException(loadRuntimeConfig(root));
		assert(error !is null, "expected an invalid default agent for " ~ yaml);
		assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
		assert(error.msg.canFind("default_agent") && error.msg.canFind("nope"), error.msg);
	}
}

// 27. End-to-end: parse → resolveConfig → createAgentByDriver → setModelAliases →
// resolveModelSpec, for both a configured and an unconfigured model_class.
unittest
{
	import cydo.runtime.config.yaml : parseYamlConfigString;
	import cydo.agent.resolver : createAgentByDriver, resolveConfiguredAgent;

	auto yaml = "workspaces:\n  local:\n    root: /tmp\n"
		~ "agents:\n  claude:\n    model_aliases:\n      large:\n        model: custom-model\n        effort: high\n";
	auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
	resolveConfig(config);

	auto resolved = resolveConfiguredAgent(config, "claude");
	auto agent = createAgentByDriver(resolved.driver);
	agent.setModelAliases(config.agents[resolved.name].model_aliases);

	auto configured = agent.resolveModelSpec("large");
	assert(configured.model == "custom-model");
	assert(configured.effort == "high");

	auto unconfigured = agent.resolveModelSpec("medium");
	assert(unconfigured.model == "sonnet");
	assert(unconfigured.effort == "");
}

unittest // Creating a rejected stylesheet reloads the candidate without another YAML edit.
{
	import core.time : seconds;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.process : environment;
	import std.uuid : randomUUID;

	import ae.net.asockets : socketManager;

	import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;

	auto scratch = TestDir("sw");
	auto root = scratch.path;
	auto homeEnv = ScopedEnv(["HOME": root]);
	auto configDir = scratch.sub("config");
	auto path = configPath(configDir);
	auto cssDir = buildPath(root, "styles");
	mkdirRecurse(dirName(path));
	mkdirRecurse(cssDir);

	auto initialCssPath = buildPath(root, "original.css");
	auto cssPath = buildPath(cssDir, "new.css");
	enum initialCss = "body { color: teal; }";
	enum css = "body { color: rebeccapurple; }";
	write(initialCssPath, initialCss);
	write(path, "workspaces: {}\nui: {custom_css: '~/original.css'}\n");
	auto active = loadRuntimeConfig(configDir);
	ConfigWatcher watcher;
	TimerTask watchdog;
	bool rejected, applied;
	watcher = new ConfigWatcher(configDir, ConfigWatcherHost({
		try
			active = loadRuntimeConfig(configDir, &watcher.watchCustomCss);
		catch (ConfigFileException e)
		{
			assert(!rejected, e.msg);
			assert(e.kind == ConfigErrorKind.unreadable && e.path == cssPath, e.msg);
			assert(active.ui.custom_css.path == initialCssPath);
			assert(active.ui.custom_css.contents == initialCss);
			rejected = true;
			write(cssPath, css);
			return;
		}
		assert(rejected);
		assert(active.ui.custom_css.path == cssPath);
		assert(active.ui.custom_css.contents == css);
		applied = true;
		watchdog.cancel();
		watcher.stop();
	}, null, null));
	watcher.start(active.ui.custom_css.path);
	watchdog = setTimeout(&watcher.stop, 5.seconds);
	write(path, "workspaces: {}\nui: {custom_css: '~/styles/new.css'}\n");
	socketManager.loop();
	assert(rejected && applied, "Creating the stylesheet did not repair the rejected config");
}

unittest // Config reloads observe completed saves and settled removals.
{
	import core.sys.posix.fcntl : O_CREAT, O_EXCL, O_WRONLY, open;
	import core.sys.posix.unistd : writeFd = write;
	import std.conv : octal;
	import core.time : MonoTime;
	import std.file : mkdirRecurse, remove, rename, rmdirRecurse, symlink, tempDir, write;
	import std.string : toStringz;
	import std.uuid : randomUUID;

	import ae.net.asockets : socketManager;

	import cydo.foundation.testing : HangGuard, hangTimeout;

	auto scratch = TestDir("cw");
	auto root = scratch.path;
	auto configDir = root;
	auto path = configPath(configDir);
	mkdirRecurse(dirName(path));

	enum initial = "workspaces: {}\ndefault_agent: codex\n";
	enum replacement = "workspaces: {}\ndefault_agent: copilot\n";
	enum grace = 60.msecs;
	alias Scope = ConfigWatcher.Scope;
	alias Kind = ConfigWatcher.Kind;
	auto defaults = loadRuntimeConfig(configDir);
	auto moved = buildPath(root, "moved.yaml");
	auto staged = buildPath(dirName(path), "replacement.yaml");
	auto target = buildPath(root, "target.yaml");
	ConfigWatcher watcher;
	void delegate() afterRemoval;
	WatcherTestLifetime activeCheck;

	void expectDeadline(Kind kind, Duration delay, void delegate(MonoTime) next = null)
	{
		assert(watcher.batchObserver_ is null);
		watcher.batchObserver_ = (_, now) {
			watcher.batchObserver_ = null;
			auto deadline = Scope(kind) in watcher.dirty_;
			assert(deadline !is null && *deadline == now + delay,
				kind == Kind.config && delay == Duration.zero
					? "completed config save was deferred"
					: "incorrect deadline for incomplete save or removal");
			if (next !is null)
				next(*deadline);
		};
	}

	void beforeGrace(void delegate() next)
	{
		expectDeadline(Kind.config, hangTimeout, (_) { next(); });
	}

	void check(string operation, bool initiallyPresent, bool[] expected,
		void delegate(void delegate() markComplete) change)
	{
		if (initiallyPresent)
			write(path, initial);

		bool[] present;
		MonoTime removalDeadline;
		bool completed;
		auto fixture = new WatcherTestLifetime;
		activeCheck = fixture;
		scope (exit) fixture.dispose();
		auto guard = HangGuard(operation ~ " callbacks", &fixture.stop);
		scope (exit) guard.cancel();
		watcher = new ConfigWatcher(configDir, ConfigWatcherHost({
			auto notified = MonoTime.currTime();
			auto found = exists(path);
			assert(present.length < expected.length, operation ~ ": extra callback");
			assert(found == expected[present.length], operation ~ ": unexpected file state");
			present ~= found;
			auto config = loadRuntimeConfig(configDir);
			if (found)
			{
				assert(completed, operation ~ ": callback before the save completed");
				assert(config.default_agent == "copilot", operation ~ ": replacement did not load");
			}
			else
			{
				assert(removalDeadline != MonoTime.init && notified >= removalDeadline,
					operation ~ ": removal was reported before its grace deadline");
				assert(config == defaults, operation ~ ": removal did not load startup defaults");
			}
			if (present.length == expected.length)
			{
				guard.cancel();
				// Check for duplicates after all expected callbacks have arrived.
				fixture.defer(&fixture.stop, grace);
			}
			else
				afterRemoval();
		}, null, null), expected[0] ? hangTimeout : grace);
		fixture.start(watcher);

		if (!expected[0])
			expectDeadline(Kind.config, grace, (deadline) { removalDeadline = deadline; });
		change(() {
			completed = true;
			expectDeadline(Kind.config, Duration.zero);
		});
		socketManager.loop();
		guard.assertNotFired();
		assert(watcher.batchObserver_ is null, operation ~ ": missing save or removal batch");
		assert(present == expected, operation ~ ": missing callback");
		if (exists(path))
			remove(path);
	}

	check("unlink", true, [false], (_) { remove(path); });
	check("rename away", true, [false], (_) { rename(path, moved); });

	check("unlink and replace within grace", true, [true], (markComplete) {
		remove(path);
		beforeGrace({
			markComplete();
			write(path, replacement);
		});
	});
	check("rename away and replace within grace", true, [true], (markComplete) {
		rename(path, moved);
		beforeGrace({
			markComplete();
			write(path, replacement);
		});
	});
	check("completed write then rename away in the same batch", true, [true], (markComplete) {
		write(path, initial);
		rename(path, moved);
		beforeGrace({
			markComplete();
			write(path, replacement);
		});
	});
	check("unlink and replace after grace", true, [false, true], (markComplete) {
		remove(path);
		afterRemoval = {
			markComplete();
			write(path, replacement);
		};
	});

	check("atomic rename over config", true, [true], (markComplete) {
		write(staged, replacement);
		markComplete();
		rename(staged, path);
	});
	check("in-place save", true, [true], (markComplete) {
		markComplete();
		write(path, replacement);
	});
	void finishReplacement(void delegate() markComplete)
	{
		beforeGrace({
			auto written = writeFd(activeCheck.fd, replacement.ptr, replacement.length);
			assert(written == replacement.length);
			markComplete();
			activeCheck.closeFile();
		});
	}

	check("create and write before closing", false, [true], (markComplete) {
		// Keep the descriptor open across event-loop turns.
		activeCheck.fd = open(path.toStringz(), O_WRONLY | O_CREAT | O_EXCL, octal!600);
		assert(activeCheck.fd >= 0);
		finishReplacement(markComplete);
	});
	check("create symlink then write its target", false, [true], (markComplete) {
		write(target, initial);
		symlink(target, path);
		beforeGrace({
			markComplete();
			write(target, replacement);
		});
	});

	symlink(target, path);
	check("a detached symlink target cannot complete its replacement", false, [true], (markComplete) {
		remove(path);
		activeCheck.fd = open(path.toStringz(), O_WRONLY | O_CREAT | O_EXCL, octal!600);
		assert(activeCheck.fd >= 0);
		write(target, initial);
		finishReplacement(markComplete);
	});

	// The long-grace case reaches the re-arm even if delivery is delayed.
	foreach (leaveRemovalPending; [false, true])
	{
		auto fixture = new WatcherTestLifetime;
		scope (exit) fixture.dispose();
		auto userYaml = userTaskTypesPath(configDir);
		write(userYaml, "old");
		auto removalGrace = leaveRemovalPending ? hangTimeout : grace;
		MonoTime userDeadline;
		bool configNotified, userNotified;
		auto mixedGuard = HangGuard("config save and user removal callbacks", &fixture.stop);
		scope (exit) mixedGuard.cancel();
		void finishMixed()
		{
			// If both deadlines have passed, one flush can report either scope first.
			if (configNotified && userNotified)
			{
				mixedGuard.cancel();
				fixture.defer(&fixture.stop, grace);
			}
		}
		watcher = new ConfigWatcher(configDir, ConfigWatcherHost({
			assert(!configNotified, "extra config callback");
			configNotified = true;
			if (leaveRemovalPending)
			{
				assert(!userNotified && watcher.flush_ !is null && watcher.flush_.when == userDeadline,
					"the user removal must still be armed at its grace deadline");
				mixedGuard.cancel();
				fixture.stop();
			}
			else
				finishMixed();
		}, null, {
			assert(!userNotified, "extra user callback");
			assert(!exists(userYaml));
			assert(MonoTime.currTime() >= userDeadline, "user removal was reported during grace");
			userNotified = true;
			finishMixed();
		}), removalGrace);
		fixture.start(watcher);
		expectDeadline(Kind.userTaskTypes, removalGrace, (deadline) {
			userDeadline = deadline;
			expectDeadline(Kind.config, Duration.zero);
			write(path, replacement);
		});
		remove(userYaml);
		socketManager.loop();
		mixedGuard.assertNotFired();
		assert(watcher.batchObserver_ is null);
		assert(configNotified && userNotified == !leaveRemovalPending);
	}

	auto stopping = new WatcherTestLifetime;
	scope (exit) stopping.dispose();
	auto stopGuard = HangGuard("pending removal before stopping the watcher", &stopping.stop);
	scope (exit) stopGuard.cancel();
	watcher = new ConfigWatcher(configDir, ConfigWatcherHost({
		assert(false, "stopped watcher delivered a pending removal");
	}, null, null), hangTimeout);
	stopping.start(watcher);
	beforeGrace({
		stopping.defer({
			assert(watcher.flush_ !is null, "removal has no pending flush");
			stopping.stop();
			stopGuard.cancel();
		}, 0.msecs);
	});
	remove(path);
	socketManager.loop();
	stopGuard.assertNotFired();
	assert(watcher.batchObserver_ is null);
	assert(watcher.flush_ is null);
}

unittest // Workspace restrictions are checked against the resolved configuration.
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.runtime.config.yaml : loadConfigYaml, parseConfigNode;

	enum root = "workspaces: {client: {root: /tmp, ";
	foreach (pair; [
		["allowed_agents: []}}\n", "must list at least one agent; omit it to allow all"],
		["allowed_agents: [codx]}}\n", "workspaces['client'].allowed_agents: 'codx' is not a configured agent"],
		["allowed_agents: [codex]}}\n", "workspace 'client' allows [codex] but its default agent is 'claude'"],
		["allowed_agents: [claude], default_agent: codex}}\n",
			"workspace 'client' allows [claude] but its default agent is 'codex'"],
		["allowed_entry_points: []}}\n", "must list at least one entry point; omit it to allow all"],
	])
	{
		auto error = collectException({
			auto config = parseConfigNode!CydoConfig(loadConfigYaml(root ~ pair[0], "agents.yaml"), "agents.yaml");
			resolveConfig(config);
		}());
		assert(error !is null && error.msg.canFind(pair[1]), error is null ? pair[1] : error.msg);
	}

	auto config = parseConfigNode!CydoConfig(loadConfigYaml(
		root ~ "allowed_agents: [codex], default_agent: codex}}\n", "agents.yaml"), "agents.yaml");
	resolveConfig(config);
	assert(config.workspaces[0].allowed_agents.value == ["codex"]);
}


unittest // Explicit global and workspace defaults can name a pool.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
default_agent: shared
workspaces:
  local: {root: /tmp, default_agent: local-pool}
agents:
  work: {driver: claude}
  shared: {pool: {members: [work], strategy: round_robin}}
  local-pool: {pool: {members: [work], strategy: least_recently_used}}
YAML", "config.yaml");
	resolveConfig(config);

	assert(config.default_agent == "shared");
	assert(config.workspaces[0].default_agent == "local-pool");
}

unittest // Hidden entries remain valid in pool membership and task agent policy.
{
	import cydo.agent.resolver : resolveTaskAgentPolicy;
	import cydo.domain.task_types.definition : TaskTypesFile;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces:
  local: {root: /tmp, allowed_agents: [codex, private-worker]}
agents:
  private-worker: {driver: claude, hidden: true}
  private-pool: {hidden: true, pool: {members: [private-worker], strategy: round_robin}}
default_agent: codex
YAML", "config.yaml");
	resolveConfig(config);

	assert(config.agents["private-worker"].hidden);
	assert(config.agents.pools["private-pool"].hidden);
	assert(config.agents.pools["private-pool"].pool.members == ["private-worker"]);

	auto types = parseYamlConfigString!TaskTypesFile(q"YAML
task_types:
  review: {agent: private-worker, allowed_agents: [private-worker]}
YAML", "task-types.yaml");
	auto policy = resolveTaskAgentPolicy(config, &types.task_types[0], "local");
	assert(policy.allowed == ["private-worker"]);
	assert(policy.entryDefault(config, "review") == "private-worker");
}

unittest // Global, workspace, and implicit defaults must be visible.
{
	import std.exception : collectException;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	enum agents = q"YAML
agents:
  claude: {hidden: true}
  private-pool: {hidden: true, pool: {members: [claude], strategy: round_robin}}
YAML";
	foreach (example; [
		["workspaces: {}\ndefault_agent: claude\n", "claude"],
		["workspaces: {local: {root: /tmp, default_agent: private-pool}}\ndefault_agent: codex\n",
			"private-pool", "local"],
		["workspaces: {}\n", "claude", "set default_agent"],
	])
	{
		auto config = parseYamlConfigString!CydoConfig(agents ~ example[0], "config.yaml");
		auto error = collectException(resolveConfig(config));
		assert(error !is null, example[0]);
		foreach (part; ["default_agent", "hidden"] ~ example[1 .. $])
			assert(error.msg.canFind(part), error.msg);
	}
}

unittest // Driver synthesis and the implicit default consider runnable agents only.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  work: {driver: claude}
  shared: {pool: {members: [work], strategy: round_robin}}
YAML", "config.yaml");
	resolveConfig(config);

	assert(config.default_agent == "work");
	assert(config.agents.length == agentRegistry.length);
	assert("shared" !in config.agents);
	assert("claude" !in config.agents);
	assert(config.agents["codex"].driver.value == AgentDriver.codex);
	assert(config.agents["copilot"].driver.value == AgentDriver.copilot);
}

unittest // A pool named codex replaces the synthesized Codex agent.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  claude: {}
  codex: {pool: {members: [claude], strategy: round_robin}}
YAML", "config.yaml");
	resolveConfig(config);

	assert(config.agents.pools["codex"].pool.members == ["claude"]);
	assert("codex" !in config.agents.runnable);
	foreach (ref agent; config.agents.runnable)
		assert(agent.driver.value != AgentDriver.codex);
}

unittest // A pool named claude is the implicit default even with multiple Claude aliases.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  work: {driver: claude}
  home: {driver: claude}
  claude: {pool: {members: [work, home], strategy: round_robin}}
YAML", "config.yaml");
	resolveConfig(config);

	assert(config.default_agent == "claude");
	assert(config.agents.pools["claude"].pool.members == ["work", "home"]);
	assert("claude" !in config.agents.runnable);
}

unittest // A hidden pool named claude requires an explicit default.
{
	import std.exception : collectException;
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  work: {driver: claude}
  claude: {hidden: true, pool: {members: [work], strategy: round_robin}}
YAML", "config.yaml");
	auto error = collectException(resolveConfig(config));
	assert(error !is null);
	assert(error.msg.canFind("Implicit default agent 'claude' is hidden"), error.msg);
	assert(error.msg.canFind("set default_agent"), error.msg);
}

unittest // Score pools can combine Claude profiles with different environment and polling settings.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  claude:
    display_name: Work
    sandbox: {env: {CLAUDE_CONFIG_DIR: /work-profile}}
  home:
    driver: claude
    display_name: Home
    sandbox: {env: {CLAUDE_CONFIG_DIR: /home-profile}}
    usage_polling_period: {turns: 3}
    model_aliases: {large: custom-model}
  shared:
    pool: {members: [claude, home], strategy: score, score_formula: "{{ 1 }}"}
YAML", "config.yaml");
	resolveConfig(config);

	auto pool = config.agents.pools["shared"].pool;
	assert(pool.members == ["claude", "home"]);
	assert(pool.strategy == PoolStrategy.score);
	assert(pool.score_formula.value == "{{ 1 }}");
}

unittest // Invalid pool definitions identify the offending pool field or member.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;
	import std.exception : collectException;
	import std.typecons : tuple;

	enum base = "workspaces: {}\nagents:\n  claude: {}\n";
	enum roundRobin = ", strategy: round_robin";
	enum score = `, strategy: score, score_formula: "{{ 1 }}"`;
	enum poolPath = "agents[shared].pool";
	enum formulaError = ".score_formula: required with score and forbidden with other strategies";

	foreach (testCase; [
		tuple("shared", "[]", roundRobin, "", poolPath ~ ".members: must not be empty"),
		tuple("shared", "[claude, claude]", roundRobin, "", poolPath ~ ".members: member 'claude' is duplicated"),
		tuple("shared", "[codex]", roundRobin, "", poolPath ~ ".members: member 'codex' is an unknown agent"),
		tuple("a", "[a]", roundRobin, "", "agents[a].pool.members: cycle a → a"),
		tuple("a", "[b]", roundRobin, "  b: {pool: {members: [a], strategy: round_robin}}\n",
			"agents[a].pool.members: cycle a → b → a"),
		tuple("a", "[b]", roundRobin, "  b: {pool: {members: [c], strategy: round_robin}}\n"
			~ "  c: {pool: {members: [a], strategy: round_robin}}\n",
			"agents[a].pool.members: cycle a → b → c → a"),
		tuple("shared", "[other]", roundRobin,
			"  other: {pool: {members: [missing], strategy: round_robin}}\n",
			"agents[other].pool.members: member 'missing' is an unknown agent"),
		tuple("shared", "[other]", score, "  copilot: {}\n"
			~ "  other: {pool: {members: [copilot], strategy: round_robin}}\n",
			poolPath ~ ".members: member 'copilot' does not support plan usage"),
		tuple("shared", "[claude]", ", strategy: score", "", poolPath ~ formulaError),
		tuple("shared", "[claude]", roundRobin ~ `, score_formula: "{{ 1 }}"`, "", poolPath ~ formulaError),
		tuple("shared", "[copilot]", score, "  copilot: {}\n",
			poolPath ~ ".members: member 'copilot' does not support plan usage"),
		tuple("shared", "[agy]", score, "  agy: {}\n",
			poolPath ~ ".members: member 'agy' does not support account-wide plan usage"),
		tuple("shared", "[claude, other]", score, "  other: {driver: claude, usage_polling_period: never}\n",
			poolPath ~ ".members: member 'other' sets usage_polling_period to never"),
	])
	{
		auto yaml = base ~ testCase[3] ~ "  " ~ testCase[0] ~ ": {pool: {members: "
			~ testCase[1] ~ testCase[2] ~ "}}\n";
		auto config = parseYamlConfigString!CydoConfig(yaml, "config.yaml");
		auto error = collectException(resolveConfig(config));
		assert(error !is null, yaml);
		assert(error.msg == testCase[4], error.msg);
	}
}

@("Pool leaves can differ in driver, permissions or sandbox")
unittest
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	foreach (member; ["driver: codex", "driver: claude, permissions: {prompt_timeout: 30}",
		"driver: claude, sandbox: {isolate_filesystem: true}"])
		foreach (nested; [false, true])
		{
			auto yaml = "workspaces: {}\nagents:\n  claude: {}\n  other: {" ~ member ~ "}\n";
			if (nested)
				yaml ~= "  inner: {pool: {members: [other], strategy: round_robin}}\n";
			yaml ~= "  shared: {pool: {strategy: round_robin, members: [claude, "
				~ (nested ? "inner" : "other") ~ "]}}\n";
			auto config = parseYamlConfigString!CydoConfig(yaml, "config.yaml");
			resolveConfig(config);
			assert(config.agents.leaves("shared") == ["claude", "other"]);
		}
}

unittest // Score pools can rank multiple Codex profiles.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  codex: {sandbox: {env: {CODEX_HOME: /work-profile}}}
  home: {driver: codex, sandbox: {env: {CODEX_HOME: /home-profile}}}
  shared:
    pool: {members: [codex, home], strategy: score, score_formula: "{{ 1 }}"}
YAML", "config.yaml");
	resolveConfig(config);

	auto pool = config.agents.pools["shared"].pool;
	assert(pool.members == ["codex", "home"] && pool.strategy == PoolStrategy.score);
}


unittest // Nested pools can share a leaf through multiple paths.
{
	import cydo.runtime.config.yaml : parseYamlConfigString;

	auto config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  claude: {}
  inner: {pool: {members: [claude], strategy: round_robin}}
  nested: {pool: {members: [inner], strategy: round_robin}}
  diamond: {pool: {members: [inner, nested], strategy: round_robin}}
YAML", "config.yaml");
	resolveConfig(config);

	assert(config.agents.pools["nested"].pool.members == ["inner"]);
	assert(config.agents.pools["diamond"].pool.members == ["inner", "nested"]);
}
