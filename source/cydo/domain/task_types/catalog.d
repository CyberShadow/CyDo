module cydo.domain.task_types.catalog;

import cydo.domain.task_types.status_file : evaluateStatusFile;

version (unittest) import cydo.foundation.testing : requireUnprivilegedTestRunner, TestDir;

import cydo.foundation.platform.fs : attributesAreDirectory, isMissingPathError;
import std.algorithm : all, map, reverse, sort;
import std.array : array, join;
import dyaml.node : Node;
import std.logger : warningf;
import std.path : buildPath;

import cydo.foundation.platform.path : directoryEntryPaths, existingPathAttributes;

import cydo.runtime.config.paths : configPath, userDefsDir, userTaskTypesPath;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.domain.task_types.definition : DiskCleanupConfig, TaskTypeDef, TaskTypeDefaults, UserEntryPointDef, SingletonDef, byName, computeReachesWorktree,
	computeTreeReadOnly, mergeTaskTypeLayers, parseTaskTypeRoot, readTaskTypeLayers, validateKeepContextAgentClusters, validateTaskTypes;

private string[] orderedPackDirectories(string[] paths)
{
	string[] dirs;
	foreach (path; paths)
		if (attributesAreDirectory(existingPathAttributes(path)))
			dirs ~= path;
	sort(dirs);
	return dirs;
}

private string[] taskTypePackDirectories(string path)
{
	import std.file : FileException;

	try
		return orderedPackDirectories(directoryEntryPaths(path));
	catch (FileException e)
	{
		if (!isMissingPathError(e.errno))
			throw new ConfigFileException(ConfigErrorKind.unreadable, path, e.msg);
		return null;
	}
}

struct TaskTypeLayers
{
	string[] yamlPaths;
	string[] promptDirs;
}

private TaskTypeLayers discoverConfigLayers(string dir)
{
	TaskTypeLayers layers;
	foreach (pack; taskTypePackDirectories(buildPath(dir, "packs")))
	{
		layers.yamlPaths ~= buildPath(pack, "task-types.yaml");
		layers.promptDirs ~= pack;
	}
	layers.yamlPaths ~= buildPath(dir, "task-types.yaml");
	layers.promptDirs ~= buildPath(dir, "defs");
	reverse(layers.promptDirs);
	return layers;
}

TaskTypeLayers discoverTaskTypeLayers(string configDir, string taskTypesDir, string taskTypesPath, string projectPath)
{
	auto layers = discoverConfigLayers(configDir);
	layers.yamlPaths = taskTypesPath ~ layers.yamlPaths;
	layers.promptDirs ~= taskTypesDir;
	if (projectPath.length > 0)
	{
		auto project = discoverConfigLayers(buildPath(projectPath, ".cydo"));
		layers.yamlPaths ~= project.yamlPaths;
		layers.promptDirs = project.promptDirs ~ layers.promptDirs;
	}
	return layers;
}

struct TaskTypeSnapshot
{
	TaskTypeDef[] types;
	TaskTypeDefaults defaults;
	UserEntryPointDef[] entryPoints;
	SingletonDef[] singletons;
	bool[string] reachesWorktree;
	bool[string] treeReadOnly;
	string[] promptDirs;
}

private struct GlobalState
{
	Node root;
	string[] paths;
	TaskTypeSnapshot snapshot;
}

private struct ProjectState
{
	TaskTypeSnapshot* snapshot;
	string error;
}

class TaskTypeCatalog
{
	private GlobalState global;
	private ProjectState[string] projects;
	private string configDir;
	private string taskTypesDir;
	private string taskTypesPath;
	private const(string)[] delegate(string) agentLeaves;
	private void delegate(string, string, bool) onProjectLoad;
	private void delegate(string) beforeProjectLoad;
	private void delegate(string) onSnapshotInstalled;

	this(string configDir, string taskTypesDir, string taskTypesPath, const(string)[] delegate(string) agentLeaves,
		void delegate(string projectPath, string error, bool keptPrevious) onProjectLoad = null,
		void delegate(string projectPath) beforeProjectLoad = null,
		void delegate(string projectPath) onSnapshotInstalled = null)
	{
		this.configDir = configDir;
		this.taskTypesDir = taskTypesDir;
		this.taskTypesPath = taskTypesPath;
		this.agentLeaves = agentLeaves;
		this.onProjectLoad = onProjectLoad is null
			? delegate void(string projectPath, string error, bool keptPrevious) {}
			: onProjectLoad;
		this.beforeProjectLoad = beforeProjectLoad is null
			? delegate void(string projectPath) {}
			: beforeProjectLoad;
		this.onSnapshotInstalled = onSnapshotInstalled;
	}

	this(string configDir, string taskTypesDir, string taskTypesPath, const(string)[] function(string) agentLeaves,
		void delegate(string projectPath, string error, bool keptPrevious) onProjectLoad = null,
		void delegate(string projectPath) beforeProjectLoad = null,
		void delegate(string projectPath) onSnapshotInstalled = null)
	{
		this(configDir, taskTypesDir, taskTypesPath, (string name) => agentLeaves(name),
			onProjectLoad, beforeProjectLoad, onSnapshotInstalled);
	}

	private void validateSnapshot(TaskTypeSnapshot snapshot, string paths)
	{
		auto errors = validateTaskTypes(snapshot.types, snapshot.entryPoints, snapshot.singletons,
			agentLeaves, snapshot.promptDirs);
		foreach (ref def; snapshot.types)
		{
			auto source = "task type '" ~ def.name ~ "'";
			try
			{
				foreach (interactive; [false, true])
					foreach (singleton; [false, true])
						evaluateStatusFile(def.status_file, source, def.name, interactive, singleton);
			}
			catch (Exception e)
				errors ~= e.msg;
		}
		if (errors.length > 0)
			throw new ConfigFileException(ConfigErrorKind.invalid, paths, errors.join("; "));
	}

	private TaskTypeSnapshot buildSnapshot(Node root, string paths, string[] promptDirs)
	{
		auto config = parseTaskTypeRoot(root, paths);
		TaskTypeSnapshot snapshot;
		snapshot.types = config.types;
		snapshot.defaults = config.defaults;
		snapshot.entryPoints = config.entryPoints;
		snapshot.singletons = config.singletons;
		snapshot.promptDirs = promptDirs;
		validateSnapshot(snapshot, paths);
		snapshot.reachesWorktree = computeReachesWorktree(config.types);
		snapshot.treeReadOnly = computeTreeReadOnly(config.types);
		return snapshot;
	}

	void reloadGlobal()
	{
		auto layers = discoverTaskTypeLayers(configDir, taskTypesDir, taskTypesPath, "");
		auto sources = readTaskTypeLayers(layers.yamlPaths);
		if (sources.length == 0)
			throw new ConfigFileException(ConfigErrorKind.invalid, layers.yamlPaths.join(", "),
				"no task type files found");
		auto root = mergeTaskTypeLayers(sources);
		auto paths = sources.map!(source => source.path).array;
		auto snapshot = buildSnapshot(root, paths.join(", "), layers.promptDirs);
		global = GlobalState(root, paths);
		installSnapshot("", snapshot);
	}

	private void installSnapshot(string projectPath, TaskTypeSnapshot snapshot)
	{
		if (projectPath.length == 0)
			global.snapshot = snapshot;
		else
		{
			auto installed = new TaskTypeSnapshot;
			*installed = snapshot;
			projects[projectPath].snapshot = installed;
		}
		if (onSnapshotInstalled)
			onSnapshotInstalled(projectPath);
	}

	version (unittest) void installTaskTypeForTest(string projectPath, TaskTypeDef type)
	{
		auto snapshot = *ensureProject(projectPath);
		snapshot.types = snapshot.types.dup;
		*snapshot.types.byName(type.name) = type;
		snapshot.reachesWorktree = computeReachesWorktree(snapshot.types);
		snapshot.treeReadOnly = computeTreeReadOnly(snapshot.types);
		installSnapshot(projectPath, snapshot);
	}

	version (unittest) void installEntryPointForTest(string projectPath, UserEntryPointDef entry)
	{
		auto snapshot = *ensureProject(projectPath);
		snapshot.entryPoints = snapshot.entryPoints.dup;
		*snapshot.entryPoints.byName(entry.name) = entry;
		installSnapshot(projectPath, snapshot);
	}

	private void ensureGlobal()
	{
		if (global.paths.length == 0)
			reloadGlobal();
	}

	void reloadProject(string projectPath)
	{
		assert(projectPath.length > 0);
		beforeProjectLoad(projectPath);
		TaskTypeSnapshot snapshot;
		string error;
		try
		{
			ensureGlobal();
			auto layers = discoverConfigLayers(buildPath(projectPath, ".cydo"));
			auto sources = readTaskTypeLayers(layers.yamlPaths);
			auto promptDirs = layers.promptDirs ~ global.snapshot.promptDirs;
			auto built = global.snapshot;
			built.promptDirs = promptDirs;
			if (sources.length > 0)
			{
				auto root = mergeTaskTypeLayers(sources, global.root);
				auto paths = global.paths ~ sources.map!(source => source.path).array;
				built = buildSnapshot(root, paths.join(", "), promptDirs);
			}
			else
				validateSnapshot(built, global.paths.join(", "));
			snapshot = built;
		}
		catch (ConfigFileException e)
			error = e.msg;

		auto state = &projects.require(projectPath, ProjectState.init);
		if (error is null)
			installSnapshot(projectPath, snapshot);
		state.error = error;
		auto keptPrevious = error !is null && state.snapshot !is null;
		if (error !is null)
			warningf("Project task types rejected for [%s]: %s", projectPath, error);
		onProjectLoad(projectPath, error, keptPrevious);
	}

	void reloadProjects()
	{
		foreach (projectPath; projects.keys)
			reloadProject(projectPath);
	}

	void checkAgents(const(string)[] delegate(string) candidate, bool delegate(string) keepsAgentKind)
	{
		ensureGlobal();
		auto snapshot = &global.snapshot;
		auto errors = validateTaskTypes(snapshot.types, snapshot.entryPoints, snapshot.singletons,
			candidate, snapshot.promptDirs);
		if (errors.length > 0)
			throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), errors.join("; "));

		// A new cluster conflict vetoes the whole candidate only if every
		// literal keeps its kind. If the candidate passes, reloadProject
		// handles project errors normally.
		foreach (path, ref project; projects)
		{
			if (project.snapshot is null)
				continue;
			auto types = project.snapshot.types;
			auto conflicts = validateKeepContextAgentClusters(types, candidate);
			if (conflicts.length == 0)
				continue;
			auto existing = validateKeepContextAgentClusters(types, agentLeaves);
			foreach (cluster, conflict; conflicts)
				if (cluster !in existing && conflict.literals.all!(name => keepsAgentKind(name)))
					throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir),
						path ~ ": " ~ conflict.message);
		}
	}

	private TaskTypeSnapshot* ensureProject(string projectPath)
	{
		if (projectPath.length == 0)
		{
			ensureGlobal();
			return &global.snapshot;
		}
		if (projectPath !in projects)
			reloadProject(projectPath);
		return projects[projectPath].snapshot;
	}

	bool hasTaskTypes(string projectPath)
	{
		return ensureProject(projectPath) !is null;
	}

	string loadError(string projectPath)
	{
		ensureProject(projectPath);
		return projectPath.length == 0 ? null : projects[projectPath].error;
	}

	string[] promptSearchPath(string projectPath)
	{
		if (projectPath.length == 0 && global.paths.length > 0)
			return global.snapshot.promptDirs.dup;
		if (auto project = projectPath in projects)
			if (project.snapshot !is null)
				return project.snapshot.promptDirs.dup;
		return discoverTaskTypeLayers(configDir, taskTypesDir, taskTypesPath, projectPath).promptDirs;
	}

	/// A task whose type no longer exists uses the defaults. A project that
	/// has never loaded uses the global snapshot.
	DiskCleanupConfig diskCleanupFor(string projectPath, string typeName)
	{
		auto snapshot = ensureProject(projectPath);
		if (snapshot is null)
			snapshot = &global.snapshot;
		auto type = snapshot.types.byName(typeName);
		return type is null ? snapshot.defaults.disk_cleanup : type.disk_cleanup;
	}

	struct DiskCleanupSchedules
	{
		private static struct Project
		{
			string[string] byType; /// Empty for a type without a daily check.
			string missingType; /// Applies to a task whose type no longer exists.
		}
		private Project[string] byProject;

		/// Agrees with `diskCleanupFor`.
		string time(string project, string type) const
		{
			auto schedules = project in byProject;
			if (schedules is null)
				schedules = "" in byProject;
			return schedules.byType.get(type, schedules.missingType);
		}

		string[] times() const
		{
			bool[string] unique;
			foreach (ref schedules; byProject)
				foreach (time; schedules.byType.values ~ schedules.missingType)
					if (time.length)
						unique[time] = true;
			return unique.keys;
		}
	}

	DiskCleanupSchedules loadedDiskCleanupSchedules() const
	{
		DiskCleanupSchedules result;
		void collect(string project, ref const TaskTypeSnapshot snapshot)
		{
			DiskCleanupSchedules.Project schedules;
			foreach (ref type; snapshot.types)
				schedules.byType[type.name] = type.disk_cleanup.daily;
			schedules.missingType = snapshot.defaults.disk_cleanup.daily;
			result.byProject[project] = schedules;
		}
		collect("", global.snapshot);
		foreach (path, ref project; projects)
			if (project.snapshot !is null)
				collect(path, *project.snapshot);
		return result;
	}

	const(TaskTypeDef)[] getTaskTypesForProject(string projectPath)
	{
		auto snapshot = ensureProject(projectPath);
		return snapshot is null ? null : snapshot.types;
	}

	const(UserEntryPointDef)[] getEntryPointsForProject(string projectPath)
	{
		auto snapshot = ensureProject(projectPath);
		return snapshot is null ? null : snapshot.entryPoints;
	}

	const(UserEntryPointDef)[] loadedEntryPointsForProject(string projectPath) const
	{
		if (!projectPath.length)
			return global.snapshot.entryPoints;
		auto project = projectPath in projects;
		return project is null || project.snapshot is null ? null : project.snapshot.entryPoints;
	}

	const(SingletonDef)[] singletonsForProject(string projectPath)
	{
		auto snapshot = ensureProject(projectPath);
		return snapshot is null ? null : snapshot.singletons;
	}

	const(TaskTypeDef)[] getTaskTypes()
	{
		return getTaskTypesForProject("");
	}

	const(UserEntryPointDef)[] getEntryPoints()
	{
		return getEntryPointsForProject("");
	}

	const(bool[string]) reachesWorktreeFor(string projectPath)
	{
		auto snapshot = ensureProject(projectPath);
		return snapshot is null ? null : snapshot.reachesWorktree;
	}

	const(bool[string]) treeReadOnlyFor(string projectPath)
	{
		auto snapshot = ensureProject(projectPath);
		return snapshot is null ? null : snapshot.treeReadOnly;
	}
}

version (unittest)
{
	import std.algorithm : canFind;
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
}

version (unittest) private void writePromptFixture(string defsDir)
{
	mkdirRecurse(buildPath(defsDir, "prompts"));
	write(buildPath(defsDir, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(defsDir, "prompts", "start.md"), "Start prompt\n");
}

version (unittest) private void writeGlobalTaskTypes(string defsDir, string yaml)
{
	mkdirRecurse(defsDir);
	writePromptFixture(defsDir);
	write(buildPath(defsDir, "task-types.yaml"), yaml);
}

version (unittest) private void writeProjectTaskTypes(string projectPath, string yaml)
{
	mkdirRecurse(buildPath(projectPath, ".cydo"));
	write(buildPath(projectPath, ".cydo", "task-types.yaml"), yaml);
}

version (unittest) private const(string)[] isKnownTestAgent(string name)
{
	return ["claude", "codex", "copilot", "pi"].canFind(name) ? [name] : null;
}

unittest
{
	auto scratch = TestDir("tc");
	auto tmp = buildPath(scratch.path, "root");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	mkdirRecurse(tmp);

	auto configDir = buildPath(tmp, "config");

	auto defsDir = buildPath(tmp, "built-in-defs");
	auto globalPath = buildPath(defsDir, "task-types.yaml");
	writeGlobalTaskTypes(defsDir,
		"task_types:\n"
		~ "  alpha:\n"
		~ "    model_class: global\n"
		~ "user_entry_points:\n"
		~ "  start:\n"
		~ "    task_type: alpha\n"
		~ "    description: Start\n"
		~ "    prompt_template: prompts/start.md\n");

	mkdirRecurse(userDefsDir(configDir));
	writePromptFixture(userDefsDir(configDir));
	write(userTaskTypesPath(configDir),
		"task_types:\n"
		~ "  alpha:\n"
		~ "    model_class: user\n");

	auto projectPath = buildPath(tmp, "project");
	writeProjectTaskTypes(projectPath,
		"task_types:\n"
		~ "  alpha:\n"
		~ "    model_class: project\n");

	auto catalog = new TaskTypeCatalog(configDir, defsDir, globalPath, &isKnownTestAgent);
	auto alpha = catalog.getTaskTypesForProject(projectPath).byName("alpha");
	assert(alpha !is null);
	assert(alpha.model_class.source == "project");
	assert(catalog.promptSearchPath(projectPath) == [
		buildPath(projectPath, ".cydo/defs"),
		userDefsDir(configDir),
		defsDir,
	]);

	catalog.reloadProject(projectPath);
	alpha = catalog.getTaskTypesForProject("").byName("alpha");
	assert(alpha !is null);
	assert(alpha.model_class.source == "user");
	assert(catalog.promptSearchPath("") == [userDefsDir(configDir), defsDir]);
}

unittest
{
	auto scratch = TestDir("tc");
	auto tmp = buildPath(scratch.path, "root");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	mkdirRecurse(tmp);

	auto configDir = buildPath(tmp, "config");

	auto defsDir = buildPath(tmp, "defs");
	auto globalPath = buildPath(defsDir, "task-types.yaml");
	writeGlobalTaskTypes(defsDir,
		"task_types:\n"
		~ "  alpha:\n"
		~ "    model_class: large\n"
		~ "user_entry_points:\n"
		~ "  start:\n"
		~ "    task_type: alpha\n"
		~ "    description: Start\n"
		~ "    prompt_template: prompts/start.md\n");

	auto catalog = new TaskTypeCatalog(configDir, defsDir, globalPath, &isKnownTestAgent);
	auto loaded = catalog.getTaskTypesForProject("");
	assert(loaded.byName("alpha") !is null);

	auto projectPath = buildPath(tmp, "project");
	writeProjectTaskTypes(projectPath, "task_types: [\n");
	auto uncached = catalog.getTaskTypesForProject(projectPath);
	assert(uncached is null);
}

unittest
{
	auto scratch = TestDir("tc");
	auto tmp = buildPath(scratch.path, "root");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	mkdirRecurse(tmp);

	auto configDir = buildPath(tmp, "config");

	auto defsDir = buildPath(tmp, "defs");
	auto globalPath = buildPath(defsDir, "task-types.yaml");
	writeGlobalTaskTypes(defsDir,
		"task_types:\n"
		~ "  alpha:\n"
		~ "    model_class: large\n"
		~ "user_entry_points:\n"
		~ "  start:\n"
		~ "    task_type: alpha\n"
		~ "    description: Start\n"
		~ "    prompt_template: prompts/start.md\n");

	auto catalog = new TaskTypeCatalog(configDir, defsDir, globalPath, &isKnownTestAgent);
	auto loaded = catalog.getTaskTypesForProject("");
	assert(loaded.byName("alpha") !is null);
	assert(loaded.byName("beta") is null);

	writeGlobalTaskTypes(defsDir,
		"task_types:\n"
		~ "  beta:\n"
		~ "    model_class: large\n"
		~ "user_entry_points:\n"
		~ "  start:\n"
		~ "    task_type: beta\n"
		~ "    description: Start\n"
		~ "    prompt_template: prompts/start.md\n");

	auto stillCached = catalog.getTaskTypesForProject("");
	assert(stillCached.byName("alpha") !is null);
	assert(stillCached.byName("beta") is null);

	catalog.reloadGlobal();
	auto reloaded = catalog.getTaskTypesForProject("");
	assert(reloaded.byName("beta") !is null);
	assert(reloaded.byName("alpha") is null);
}

unittest
{
	auto scratch = TestDir("tc");
	auto tmp = buildPath(scratch.path, "root");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	mkdirRecurse(tmp);

	auto configDir = buildPath(tmp, "config");

	auto defsDir = buildPath(tmp, "defs");
	auto globalPath = buildPath(defsDir, "task-types.yaml");
	writeGlobalTaskTypes(defsDir,
		"task_types:\n"
		~ "  root:\n"
		~ "    model_class: large\n"
		~ "    read_only: true\n"
		~ "    creatable_tasks:\n"
		~ "      child:\n"
		~ "        worktree: require\n"
		~ "        prompt_template: prompts/blank.md\n"
		~ "  child:\n"
		~ "    model_class: large\n"
		~ "    read_only: true\n"
		~ "user_entry_points:\n"
		~ "  start:\n"
		~ "    task_type: root\n"
		~ "    description: Start\n"
		~ "    prompt_template: prompts/start.md\n");

	auto catalog = new TaskTypeCatalog(configDir, defsDir, globalPath, &isKnownTestAgent);
	catalog.getTaskTypes();

	auto projectPath = buildPath(tmp, "project");
	auto reachesWorktree = catalog.reachesWorktreeFor(projectPath);
	assert(("root" in reachesWorktree) !is null && reachesWorktree["root"]);
	auto treeReadOnly = catalog.treeReadOnlyFor(projectPath);
	assert(("root" in treeReadOnly) !is null && treeReadOnly["root"]);
	assert(("child" in treeReadOnly) !is null && treeReadOnly["child"]);
}

unittest
{
	auto scratch = TestDir("tc");
	auto tmp = buildPath(scratch.path, "root");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	mkdirRecurse(tmp);

	auto configDir = buildPath(tmp, "config");

	auto defsDir = buildPath(tmp, "defs");
	auto globalPath = buildPath(defsDir, "task-types.yaml");
	writeGlobalTaskTypes(defsDir,
		"task_types:\n"
		~ "  root:\n"
		~ "    model_class: large\n"
		~ "    read_only: true\n"
		~ "user_entry_points:\n"
		~ "  start:\n"
		~ "    task_type: root\n"
		~ "    description: Start\n"
		~ "    prompt_template: prompts/start.md\n");

	auto projectPath = buildPath(tmp, "project");
	writeProjectTaskTypes(projectPath,
		"task_types:\n"
		~ "  root:\n"
		~ "    model_class: large\n"
		~ "    read_only: false\n"
		~ "    creatable_tasks:\n"
		~ "      child:\n"
		~ "        worktree: require\n"
		~ "        prompt_template: prompts/blank.md\n"
		~ "  child:\n"
		~ "    model_class: large\n");

	auto catalog = new TaskTypeCatalog(configDir, defsDir, globalPath, &isKnownTestAgent);
	catalog.getTaskTypes();
	catalog.getTaskTypesForProject(projectPath);

	auto projectReachesWorktree = catalog.reachesWorktreeFor(projectPath);
	assert(("root" in projectReachesWorktree) !is null && projectReachesWorktree["root"]);
	auto projectTreeReadOnly = catalog.treeReadOnlyFor(projectPath);
	assert(("root" in projectTreeReadOnly) !is null && !projectTreeReadOnly["root"]);

	assert(!catalog.reachesWorktreeFor("")["root"]);
	assert(catalog.treeReadOnlyFor("")["root"]);

	writeProjectTaskTypes(projectPath, "task_types: [\n");
	catalog.reloadProject(projectPath);
	assert(catalog.loadError(projectPath) !is null);
	assert(catalog.reachesWorktreeFor(projectPath) is projectReachesWorktree);
	assert(catalog.treeReadOnlyFor(projectPath) is projectTreeReadOnly);

	auto cold = new TaskTypeCatalog(configDir, defsDir, globalPath, &isKnownTestAgent);
	assert(cold.reachesWorktreeFor(projectPath) is null);
	assert(cold.treeReadOnlyFor(projectPath) is null);
}

version (unittest) private struct PackCatalogFixture
{
	string root;
	string userConfig;
	string project;
	string projectConfig;
	string shipped;
	TaskTypeCatalog catalog;

	void setup(string fixtureRoot)
	{
		root = fixtureRoot;
		userConfig = buildPath(root, "config");
		project = buildPath(root, "project");
		projectConfig = buildPath(project, ".cydo");
		shipped = buildPath(root, "shipped");
		mkdirRecurse(userConfig);
		writeGlobalTaskTypes(shipped, yaml("shipped"));
		catalog = new TaskTypeCatalog(userConfig, shipped, buildPath(shipped, "task-types.yaml"), &isKnownTestAgent);
	}


	static string yaml(string description)
	{
		return "task_types:\n  sample:\n    agent_description: " ~ description ~ "\n";
	}

	void writeLayer(string dir, string description)
	{
		mkdirRecurse(dir);
		write(buildPath(dir, "task-types.yaml"), yaml(description));
	}

	string description()
	{
		auto sample = catalog.getTaskTypesForProject(project).byName("sample");
		assert(sample !is null);
		return sample.agent_description;
	}
}

version (Posix) unittest
{
	import std.algorithm : startsWith;
	import std.file : remove, rmdir, symlink;
	import std.typecons : tuple;

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto early = buildPath(fixture.userConfig, "packs", "a-early");
	auto late = buildPath(fixture.userConfig, "packs", "z-late");
	auto projectPack = buildPath(fixture.projectConfig, "packs", "project-pack");
	// Create the user packs in reverse lexical order.
	fixture.writeLayer(late, "late user pack");
	fixture.writeLayer(early, "early user pack");
	fixture.writeLayer(fixture.userConfig, "user YAML");
	fixture.writeLayer(projectPack, "project pack");
	fixture.writeLayer(fixture.projectConfig, "project YAML");

	auto packs = buildPath(fixture.userConfig, "packs");
	auto vanished = buildPath(packs, "vanished");
	auto dangling = buildPath(packs, "dangling");
	mkdirRecurse(vanished);
	symlink(vanished, dangling);
	assert(directoryEntryPaths(packs).canFind(vanished));
	rmdir(vanished);
	assert(orderedPackDirectories([late, vanished, dangling, early]) == [early, late]);

	foreach (layer; [
		tuple(fixture.projectConfig, "project YAML"),
		tuple(projectPack, "project pack"),
		tuple(fixture.userConfig, "user YAML"),
		tuple(late, "late user pack"),
		tuple(early, "early user pack"),
	])
	{
		assert(fixture.description() == layer[1], layer[1]);
		remove(buildPath(layer[0], "task-types.yaml"));
		if (layer[0].startsWith(fixture.userConfig))
			fixture.catalog.reloadGlobal();
		fixture.catalog.reloadProject(fixture.project);
	}
	assert(fixture.description() == "shipped");
}

unittest
{
	import cydo.domain.task_types.definition : promptTemplateSource;

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto userPromptPack = buildPath(fixture.userConfig, "packs", "prompts");
	auto projectPromptPack = buildPath(fixture.projectConfig, "packs", "a-prompts");
	auto yamlOnlyPack = buildPath(fixture.projectConfig, "packs", "z-types");
	fixture.writeLayer(yamlOnlyPack, "YAML-only pack");

	enum prompt = "prompts/start.md";
	mkdirRecurse(buildPath(userPromptPack, "prompts"));
	mkdirRecurse(buildPath(projectPromptPack, "prompts"));
	write(buildPath(fixture.shipped, prompt), "shipped");
	write(buildPath(userPromptPack, prompt), "{{ default }}\nuser pack");
	write(buildPath(projectPromptPack, prompt), "project pack\n{{ default }}");

	assert(fixture.description() == "YAML-only pack");
	assert(promptTemplateSource(fixture.catalog.promptSearchPath(fixture.project), prompt)
		== "project pack\nshipped\nuser pack");
}

unittest
{
	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);

	assert(fixture.description() == "shipped");
	auto lastGoodDirs = fixture.catalog.promptSearchPath(fixture.project).dup;
	fixture.writeLayer(fixture.shipped, "updated shipped");
	auto pack = buildPath(fixture.projectConfig, "packs", "new-pack");
	mkdirRecurse(pack);
	foreach (invalid; ["task_types: [\n", "- invalid overlay\n"])
	{
		write(buildPath(pack, "task-types.yaml"), invalid);
		fixture.catalog.reloadProject(fixture.project);
		assert(fixture.catalog.promptSearchPath(fixture.project) == lastGoodDirs);
		assert(fixture.description() == "shipped");
	}

	fixture.writeLayer(pack, "recovered pack");
	fixture.catalog.reloadProject(fixture.project);
	assert(fixture.catalog.promptSearchPath(fixture.project).canFind(pack));
	assert(fixture.description() == "recovered pack");
}

version (Posix) unittest
{

	import std.conv : octal;
	import std.exception : collectException;
	import std.file : setAttributes;

	requireUnprivilegedTestRunner();

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto packs = buildPath(fixture.projectConfig, "packs");
	mkdirRecurse(packs);
	setAttributes(packs, octal!300);
	scope (exit) setAttributes(packs, octal!700);
	auto error = collectException!ConfigFileException(
		discoverTaskTypeLayers(fixture.userConfig, fixture.shipped, buildPath(fixture.shipped, "task-types.yaml"), fixture.project));
	assert(error !is null && error.kind == ConfigErrorKind.unreadable && error.path == packs);
}

version (Posix) unittest
{

	import std.conv : octal;
	import std.exception : collectException;
	import std.file : setAttributes;
	import cydo.domain.task_types.definition : loadTaskTypes;

	requireUnprivilegedTestRunner();

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto pack = buildPath(fixture.projectConfig, "packs", "restricted");
	auto packYaml = buildPath(pack, "task-types.yaml");
	fixture.writeLayer(pack, "pack");
	assert(fixture.description() == "pack");
	fixture.writeLayer(fixture.shipped, "updated shipped");

	setAttributes(pack, octal!600);
	scope (exit) setAttributes(pack, octal!700);
	auto error = collectException!ConfigFileException(
		loadTaskTypes(buildPath(fixture.shipped, "task-types.yaml"), packYaml));
	assert(error !is null && error.kind == ConfigErrorKind.unreadable && error.path == packYaml);
	fixture.catalog.reloadProject(fixture.project);
	assert(fixture.description() == "pack");

	setAttributes(pack, octal!700);
	fixture.writeLayer(pack, "updated pack");
	fixture.catalog.reloadProject(fixture.project);
	assert(fixture.description() == "updated pack");
}

version (Posix) unittest
{
	import std.exception : collectException;
	import std.file : remove, rename, symlink;

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto packs = buildPath(fixture.projectConfig, "packs");
	auto shippedYaml = buildPath(fixture.shipped, "task-types.yaml");
	auto pack = buildPath(packs, "linked");
	auto target = buildPath(fixture.root, "pack-target");
	auto movedPacks = buildPath(fixture.root, "moved-packs");
	fixture.writeLayer(target, "pack");
	mkdirRecurse(packs);
	symlink(target, pack);
	assert(fixture.description() == "pack");
	auto lastGoodDirs = fixture.catalog.promptSearchPath(fixture.project).dup;

	remove(pack);
	symlink(pack, pack);
	auto error = collectException!ConfigFileException(
		discoverTaskTypeLayers(fixture.userConfig, fixture.shipped, shippedYaml, fixture.project));
	assert(error !is null && error.kind == ConfigErrorKind.unreadable && error.path == packs);
	fixture.catalog.reloadProject(fixture.project);
	assert(fixture.description() == "pack", "A looping pack entry must reject the reload");
	assert(fixture.catalog.promptSearchPath(fixture.project) == lastGoodDirs);
	remove(pack);
	symlink(target, pack);

	rename(packs, movedPacks);
	symlink(packs, packs);
	error = collectException!ConfigFileException(
		discoverTaskTypeLayers(fixture.userConfig, fixture.shipped, shippedYaml, fixture.project));
	assert(error !is null && error.kind == ConfigErrorKind.unreadable && error.path == packs);
	fixture.catalog.reloadProject(fixture.project);
	assert(fixture.description() == "pack", "A looping packs container must reject the reload");
	assert(fixture.catalog.promptSearchPath(fixture.project) == lastGoodDirs);

	remove(packs);
	rename(movedPacks, packs);
	fixture.writeLayer(target, "restored pack");
	fixture.catalog.reloadProject(fixture.project);
	assert(fixture.description() == "restored pack");
}

unittest
{
	import std.logger.core : Logger, LogLevel, stdThreadLocalLog;
	import std.string : indexOf;

	final class WarningLogger : Logger
	{
		string[] warnings;

		this()
		{
			super(LogLevel.warning);
		}

		override protected void writeLogMsg(ref LogEntry entry) @safe
		{
			warnings ~= entry.msg;
		}
	}

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto first = buildPath(fixture.projectConfig, "packs", "10-first");
	auto second = buildPath(fixture.projectConfig, "packs", "20-second");
	auto secondYaml = buildPath(second, "task-types.yaml");
	fixture.writeLayer(first, "first pack");
	fixture.writeLayer(second, "second pack");
	assert(fixture.description() == "second pack");
	write(secondYaml, "task_types:\n  sample:\n    unknown_field: true\n");

	auto previous = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previous;
	auto logger = new WarningLogger;
	stdThreadLocalLog = logger;
	fixture.catalog.reloadProject(fixture.project);
	assert(fixture.description() == "second pack");
	assert(logger.warnings.length == 1, logger.warnings.join("\n"));
	auto warning = logger.warnings[0];
	auto diagnostic = warning[warning.indexOf("]: ") + 3 .. $];
	assert(diagnostic.canFind(secondYaml) && diagnostic.canFind("unknown_field"), warning);
}

unittest // An invalid project override preserves only a previously accepted snapshot.
{
	import std.file : remove;
	import std.typecons : Tuple, tuple;

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);
	auto overridePath = buildPath(fixture.projectConfig, "task-types.yaml");
	auto shippedPath = buildPath(fixture.shipped, "task-types.yaml");

	foreach (testCase; [
		tuple("syntax error", "", "task_types: [\n"),
		tuple("invalid", "read_only", PackCatalogFixture.yaml("invalid") ~ "    read_only: [true]\n"),
		tuple("invalid", "unknown_field", PackCatalogFixture.yaml("invalid") ~ "    unknown_field: true\n"),
		tuple("invalid", "task type 'sample': status_file", PackCatalogFixture.yaml("invalid")
			~ "    status_file: \"{{ 'maybe' }}\"\n"),
		tuple("invalid", "task type 'sample': status_file", PackCatalogFixture.yaml("invalid")
			~ "    status_file: \"{{ 'maybe' if interactive and singleton else 'yes' }}\"\n"),
		tuple("invalid", "references unknown type 'missing'", PackCatalogFixture.yaml("invalid")
			~ "    creatable_tasks:\n      delegate:\n        task_type: missing\n"),
	])
	{
		alias Observation = Tuple!(string, string, bool);
		Observation[] warmLoads, coldLoads;
		fixture.writeLayer(fixture.projectConfig, "last good");
		auto warm = new TaskTypeCatalog(fixture.userConfig, fixture.shipped, shippedPath, &isKnownTestAgent,
			(path, error, kept) { warmLoads ~= tuple(path, error, kept); });
		auto lastGood = warm.getTaskTypesForProject(fixture.project);
		assert(lastGood.byName("sample").agent_description == "last good");
		assert(warmLoads == [tuple(fixture.project, cast(string) null, false)]);

		write(overridePath, testCase[2]);
		auto cold = new TaskTypeCatalog(fixture.userConfig, fixture.shipped, shippedPath, &isKnownTestAgent,
			(path, error, kept) { coldLoads ~= tuple(path, error, kept); });
		assert(cold.getTaskTypesForProject(fixture.project) is null, testCase[2]);
		assert(!cold.hasTaskTypes(fixture.project), testCase[2]);
		auto error = cold.loadError(fixture.project);
		assert(error.canFind(overridePath) && error.canFind(": " ~ testCase[0] ~ ": "), error);
		assert(testCase[1].length == 0 || error.canFind(testCase[1]), error);
		assert(coldLoads == [tuple(fixture.project, error, false)]);

		warm.reloadProject(fixture.project);
		assert(warm.getTaskTypesForProject(fixture.project) is lastGood, testCase[2]);
		assert(warm.hasTaskTypes(fixture.project));
		assert(warm.loadError(fixture.project) == error);
		assert(warmLoads.length == 2 && warmLoads[1] == tuple(fixture.project, error, true));

		remove(overridePath);
		warm.reloadProject(fixture.project);
		assert(warm.getTaskTypesForProject(fixture.project).byName("sample").agent_description == "shipped");
		assert(warm.loadError(fixture.project) is null);
		assert(warmLoads.length == 3
			&& warmLoads[2] == tuple(fixture.project, cast(string) null, false));
	}
}

unittest // Rejected global edits leave the accepted layers available even to cold projects.
{
	import std.exception : collectException;

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);
	fixture.writeLayer(fixture.userConfig, "accepted user");
	auto acceptedGlobal = fixture.catalog.getTaskTypes();
	assert(fixture.description() == "accepted user");
	auto acceptedProject = fixture.catalog.getTaskTypesForProject(fixture.project);

	auto userYaml = buildPath(fixture.userConfig, "task-types.yaml");
	write(userYaml, "task_types: [\n");
	auto cold = new TaskTypeCatalog(fixture.userConfig, fixture.shipped, buildPath(fixture.shipped, "task-types.yaml"),
		&isKnownTestAgent);
	foreach (catalog; [cold, fixture.catalog])
	{
		auto error = collectException!ConfigFileException(catalog.reloadGlobal());
		assert(error !is null && error.kind == ConfigErrorKind.syntax && error.path == userYaml);
	}
	auto error = collectException!ConfigFileException(cold.getTaskTypes());
	assert(error !is null && error.kind == ConfigErrorKind.syntax && error.path == userYaml);
	assert(fixture.catalog.getTaskTypes() is acceptedGlobal);
	assert(fixture.catalog.getTaskTypesForProject(fixture.project) is acceptedProject);

	auto newProject = buildPath(fixture.root, "new-project");
	auto sample = fixture.catalog.getTaskTypesForProject(newProject).byName("sample");
	assert(sample !is null && sample.agent_description == "accepted user");
}

unittest // Global snapshots reject unknown task type references.
{
	import std.exception : collectException;

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);
	auto userYaml = buildPath(fixture.userConfig, "task-types.yaml");
	write(userYaml, PackCatalogFixture.yaml("invalid")
		~ "    creatable_tasks:\n      delegate:\n        task_type: missing\n");

	auto error = collectException!ConfigFileException(fixture.catalog.reloadGlobal());
	assert(error !is null && error.kind == ConfigErrorKind.invalid);
	assert(error.msg.canFind(userYaml) && error.msg.canFind("references unknown type 'missing'"), error.msg);
}

unittest // A candidate agent set must satisfy pins in the accepted global catalog.
{
	import std.exception : collectException;

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);
	write(userTaskTypesPath(fixture.userConfig), PackCatalogFixture.yaml("pinned") ~ "    agent: work-claude\n");
	const(string)[] acceptsPinnedAgent(string name)
	{
		return name == "work-claude" ? [name] : isKnownTestAgent(name);
	}
	auto catalog = new TaskTypeCatalog(fixture.userConfig, fixture.shipped, buildPath(fixture.shipped, "task-types.yaml"),
		&acceptsPinnedAgent);
	catalog.reloadGlobal();

	auto error = collectException!ConfigFileException(catalog.checkAgents(name => isKnownTestAgent(name), (string name) => true));
	assert(error !is null && error.kind == ConfigErrorKind.invalid && error.path == configPath(fixture.userConfig));
	assert(error.msg.canFind("agent 'work-claude' is not a configured agent"), error.msg);
	catalog.checkAgents(&acceptsPinnedAgent, (string name) => true);
}

unittest // Invalid prompt sources reject catalog reloads through the typed boundary.
{
	import std.exception : collectException;
	import std.typecons : Tuple, tuple;

	auto scratch = TestDir("tc");
	auto root = buildPath(scratch.path, "root");
	scope (exit) rmdirRecurse(root);
	PackCatalogFixture fixture;
	fixture.setup(root);

	enum promptName = "prompts/verifier.md";
	enum entryPoint = "user_entry_points:\n  blank:\n    description: Verifier\n"
		~ "    task_type: blank\n    prompt_template: " ~ promptName ~ "\n";
	auto prompt = buildPath(userDefsDir(fixture.userConfig), promptName);
	mkdirRecurse(buildPath(userDefsDir(fixture.userConfig), "prompts"));
	auto invalidUtf = buildPath(userDefsDir(fixture.userConfig), "prompts", "invalid-utf.md");
	write(invalidUtf, "\xff");
	auto directoryPrompt = buildPath(userDefsDir(fixture.userConfig), "prompts", "directory.md");
	mkdirRecurse(directoryPrompt);

	alias Observation = Tuple!(string, string, bool);
	Observation[] loads;
	auto catalog = new TaskTypeCatalog(fixture.userConfig, fixture.shipped, buildPath(fixture.shipped, "task-types.yaml"),
		&isKnownTestAgent, (path, error, kept) { loads ~= tuple(path, error, kept); });

	write(prompt, "Valid prompt\n");
	write(userTaskTypesPath(fixture.userConfig), entryPoint);
	auto acceptedGlobal = catalog.getTaskTypes();
	auto acceptedProject = catalog.getTaskTypesForProject(fixture.project);
	assert(acceptedProject !is null);
	assert(loads == [tuple(fixture.project, cast(string) null, false)]);

	write(prompt, "{{ default }}\n");
	auto agentCheck = collectException!ConfigFileException(catalog.checkAgents(name => [name], (string name) => true));
	assert(agentCheck !is null && agentCheck.kind == ConfigErrorKind.invalid && agentCheck.path == configPath(fixture.userConfig));
	assert(agentCheck.msg.canFind(prompt) && agentCheck.msg.canFind("extends {{ default }}"));

	auto coldProject = buildPath(fixture.root, "cold-project");
	foreach (candidate; [
		tuple(promptName, prompt),
		tuple("prompts/directory.md", directoryPrompt),
		tuple("prompts/invalid-utf.md", invalidUtf),
	])
	{
		import std.array : replace;

		auto overlay = entryPoint.replace(promptName, candidate[0]);
		write(userTaskTypesPath(fixture.userConfig), overlay);
		auto error = collectException!ConfigFileException(catalog.reloadGlobal());
		assert(error !is null && error.kind == ConfigErrorKind.invalid);
		assert(error.msg.canFind(userTaskTypesPath(fixture.userConfig)) && error.msg.canFind(candidate[1]), error.msg);
		assert(catalog.getTaskTypes() is acceptedGlobal);
		assert(catalog.getTaskTypesForProject(fixture.project) is acceptedProject);

		// Restore the prompt used by the accepted global layer when testing the
		// two other project overrides.
		if (candidate[0] != promptName)
			write(prompt, "Valid prompt\n");
		writeProjectTaskTypes(fixture.project, overlay);
		writeProjectTaskTypes(coldProject, overlay);
		catalog.reloadProject(fixture.project);
		assert(catalog.getTaskTypesForProject(fixture.project) is acceptedProject);
		auto warmError = catalog.loadError(fixture.project);
		assert(warmError.canFind(candidate[1]), warmError);
		assert(loads[$ - 1] == tuple(fixture.project, warmError, true));

		// Reuse the cold project state after its first failed attempt.
		catalog.reloadProject(coldProject);
		assert(!catalog.hasTaskTypes(coldProject));
		assert(catalog.getTaskTypesForProject(coldProject) is null);
		auto coldError = catalog.loadError(coldProject);
		assert(coldError.canFind(candidate[1]), coldError);
		assert(loads[$ - 1] == tuple(coldProject, coldError, false));
	}
}

unittest // Sequential project overlays preserve an independent global base.
{
	auto scratch = TestDir("tt");
	auto root = scratch.path;
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto second = buildPath(fixture.root, "second-project");
	writeProjectTaskTypes(fixture.project, PackCatalogFixture.yaml("first project"));
	writeProjectTaskTypes(second, "task_types:\n  sample:\n    model_class: second-project\n");

	auto catalog = fixture.catalog;
	catalog.reloadGlobal();
	catalog.reloadProject(fixture.project);
	catalog.reloadProject(second);

	assert(fixture.description() == "first project");
	auto secondType = catalog.getTaskTypesForProject(second).byName("sample");
	assert(secondType !is null);
	assert(secondType.agent_description == "shipped");
	assert(secondType.model_class.source == "second-project");
	auto globalType = catalog.getTaskTypes().byName("sample");
	assert(globalType !is null);
	assert(globalType.agent_description == "shipped");
	assert(globalType.model_class.source == "large");
}

unittest // Disabling a global type only removes it from the project that disables it.
{
	auto scratch = TestDir("tt");
	auto root = scratch.path;
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto second = buildPath(fixture.root, "second-project");
	writeProjectTaskTypes(fixture.project, "task_types:\n  sample:\n    enabled: false\n");
	writeProjectTaskTypes(second, PackCatalogFixture.yaml("second project"));

	auto catalog = fixture.catalog;
	catalog.reloadGlobal();
	catalog.reloadProject(fixture.project);
	catalog.reloadProject(second);

	assert(catalog.hasTaskTypes(fixture.project));
	assert(catalog.getTaskTypesForProject(fixture.project).byName("sample") is null);
	auto secondType = catalog.getTaskTypesForProject(second).byName("sample");
	assert(secondType !is null && secondType.agent_description == "second project");
	auto globalType = catalog.getTaskTypes().byName("sample");
	assert(globalType !is null && globalType.agent_description == "shipped");
}

unittest // A project without overlays sees the current global catalog.
{
	auto scratch = TestDir("tt");
	auto root = scratch.path;
	PackCatalogFixture fixture;
	fixture.setup(root);

	auto catalog = fixture.catalog;
	assert(fixture.description() == "shipped");
	assert(catalog.getTaskTypesForProject(fixture.project) == catalog.getTaskTypes());
	assert(catalog.getTaskTypesForProject(fixture.project).ptr is catalog.getTaskTypes().ptr);
	assert(catalog.getEntryPointsForProject(fixture.project) == catalog.getEntryPoints());
	assert(catalog.singletonsForProject(fixture.project) == catalog.singletonsForProject(""));
	assert(catalog.reachesWorktreeFor(fixture.project) == catalog.reachesWorktreeFor(""));
	assert(catalog.treeReadOnlyFor(fixture.project) == catalog.treeReadOnlyFor(""));
	assert(catalog.promptSearchPath(fixture.project)
		== [buildPath(fixture.projectConfig, "defs")] ~ catalog.promptSearchPath(""));

	fixture.writeLayer(fixture.userConfig, "updated global");
	catalog.reloadGlobal();
	catalog.reloadProjects();
	assert(fixture.description() == "updated global");
	assert(catalog.getTaskTypesForProject(fixture.project) == catalog.getTaskTypes());
	assert(catalog.getTaskTypesForProject(fixture.project).ptr is catalog.getTaskTypes().ptr);
}

unittest // Projects without overlays revalidate inherited prompts on load.
{
	auto scratch = TestDir("tt");
	auto root = scratch.path;
	PackCatalogFixture fixture;
	fixture.setup(root);

	enum promptName = "prompts/start.md";
	enum validPrompt = "User start\n";
	write(userTaskTypesPath(fixture.userConfig), PackCatalogFixture.yaml("global")
		~ "user_entry_points:\n  start:\n    description: Start\n"
		~ "    task_type: sample\n    prompt_template: " ~ promptName ~ "\n");
	auto prompt = buildPath(userDefsDir(fixture.userConfig), promptName);
	mkdirRecurse(buildPath(userDefsDir(fixture.userConfig), "prompts"));
	write(prompt, validPrompt);

	auto catalog = fixture.catalog;
	catalog.reloadGlobal();
	auto warmTypes = catalog.getTaskTypesForProject(fixture.project);
	assert(warmTypes.byName("sample") !is null);
	assert(catalog.loadError(fixture.project) is null);

	write(prompt, "\xff");
	auto freshProject = buildPath(fixture.root, "fresh-project");
	assert(!catalog.hasTaskTypes(freshProject));
	auto freshError = catalog.loadError(freshProject);
	assert(freshError.canFind(prompt), freshError);

	catalog.reloadProject(fixture.project);
	auto warmError = catalog.loadError(fixture.project);
	assert(warmError.canFind(prompt), warmError);
	assert(catalog.getTaskTypesForProject(fixture.project) is warmTypes);

	write(prompt, validPrompt);
	foreach (project; [freshProject, fixture.project])
	{
		catalog.reloadProject(project);
		assert(catalog.loadError(project) is null);
		assert(catalog.getTaskTypesForProject(project).byName("sample") !is null);
	}
}

unittest // A project prompt without YAML takes precedence and is validated on reload.
{
	import cydo.domain.task_types.definition : promptTemplateSource;

	auto scratch = TestDir("tt");
	auto root = scratch.path;
	PackCatalogFixture fixture;
	fixture.setup(root);

	enum promptName = "prompts/start.md";
	write(userTaskTypesPath(fixture.userConfig), PackCatalogFixture.yaml("global")
		~ "user_entry_points:\n  start:\n    description: Start\n"
		~ "    task_type: sample\n    prompt_template: " ~ promptName ~ "\n");
	auto projectDefs = buildPath(fixture.projectConfig, "defs");
	auto projectPrompt = buildPath(projectDefs, promptName);
	mkdirRecurse(buildPath(projectDefs, "prompts"));
	write(projectPrompt, "Project start\n");

	auto catalog = fixture.catalog;
	catalog.reloadGlobal();
	catalog.reloadProject(fixture.project);
	assert(catalog.hasTaskTypes(fixture.project));
	assert(catalog.loadError(fixture.project) is null);
	assert(promptTemplateSource(catalog.promptSearchPath(fixture.project), promptName) == "Project start\n");
	assert(promptTemplateSource(catalog.promptSearchPath(""), promptName) == "Start prompt\n");
	assert(catalog.getTaskTypesForProject(fixture.project).ptr is catalog.getTaskTypes().ptr);

	write(projectPrompt, "\xff");
	catalog.reloadProject(fixture.project);
	auto error = catalog.loadError(fixture.project);
	assert(error.canFind(projectPrompt), error);
	assert(catalog.hasTaskTypes(fixture.project));

	write(projectPrompt, "Repaired project start\n");
	catalog.reloadProject(fixture.project);
	assert(catalog.loadError(fixture.project) is null);
	assert(promptTemplateSource(catalog.promptSearchPath(fixture.project), promptName) == "Repaired project start\n");
}

unittest // Config reload rejects membership that breaks an accepted keep-context cluster.
{
	import std.exception : collectException;

	foreach (projectLocal; [false, true])
	{
		auto scratch = TestDir("tc");
		PackCatalogFixture fixture;
		fixture.setup(scratch.path);
		auto config = projectLocal ? fixture.projectConfig : fixture.userConfig;
		mkdirRecurse(config);
		write(userTaskTypesPath(config), q"EOS
task_types:
  pool-source:
    agent: first-pool
    continuations:
      continue: {task_type: pool-target, keep_context: true, prompt_template: prompts/start.md}
  pool-target:
    agent: second-pool
EOS");
		const(string)[] original(string name)
		{
			return ["first-pool", "second-pool"].canFind(name) ? ["a", "b"] : isKnownTestAgent(name);
		}
		auto catalog = new TaskTypeCatalog(fixture.userConfig, fixture.shipped,
			buildPath(fixture.shipped, "task-types.yaml"), &original);
		catalog.reloadGlobal();
		if (projectLocal)
			assert(catalog.hasTaskTypes(fixture.project));
		const(string)[] changed(string name)
		{
			return name == "second-pool" ? ["a"] : original(name);
		}
		auto error = collectException!ConfigFileException(catalog.checkAgents(&changed, (string name) => true));
		assert(error !is null && error.msg.canFind("keep_context cluster"));
		catalog.checkAgents(name => original(name), (string name) => true);
		if (projectLocal)
			assert(error.msg.canFind(fixture.project));
	}
}

unittest
{
	TaskTypeCatalog catalog;
	static assert(!__traits(compiles,
		catalog.getTaskTypesForProject("/project").byName("task").read_only = true));
	static assert(!__traits(compiles,
		catalog.getEntryPointsForProject("/project").byName("entry").task_type = "task"));
}
