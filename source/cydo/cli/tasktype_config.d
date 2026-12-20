module cydo.cli.tasktype_config;

version (unittest) import cydo.foundation.testing : initTestRepo, testGitEnvironment, TestDir;

import std.stdio : stderr;

import cydo.domain.task_types.definition : TaskTypeConfig;

private string selectTaskTypeProject(string cwd, string project)
{
	import cydo.workflow.workspace.project_repos : probeProjectRepo;
	import cydo.foundation.platform.path : canonicalProjectPath;

	if (project !is null)
		return canonicalProjectPath(project);

	auto repo = probeProjectRepo(cwd);
	return repo.isGitCheckout ? repo.repoPath : null;
}

unittest
{
	import ae.sys.file : realPath;
	import std.exception : assertThrown;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.process : execute;
	import std.uuid : randomUUID;

	auto gitEnv = testGitEnvironment();

	auto scratch = TestDir("tt");
	auto root = realPath(scratch.path);

	auto repo = buildPath(root, "repo");
	auto nested = buildPath(repo, "src", "nested");
	auto plain = buildPath(root, "plain");
	mkdirRecurse(nested);
	mkdirRecurse(plain);
	initTestRepo(gitEnv, repo);

	assert(selectTaskTypeProject(nested, null) == repo);
	assert(selectTaskTypeProject(nested, plain) == plain);
	assert(selectTaskTypeProject(plain, null) is null);
	assertThrown!Exception(selectTaskTypeProject(nested, buildPath(root, "missing")));
}

TaskTypeConfig loadCliTaskTypes(string configDir, string taskTypesPath, string project, out string[] promptDirs,
	string* selectedProject = null)
{
	import std.array : join;
	import std.file : getcwd;
	import std.path : dirName;

	import cydo.domain.task_types.catalog : discoverTaskTypeLayers;
	import cydo.domain.task_types.definition : loadTaskTypeLayers;

	auto projectPath = selectTaskTypeProject(getcwd(), project);
	if (selectedProject !is null)
		*selectedProject = projectPath;
	auto layers = discoverTaskTypeLayers(configDir, dirName(taskTypesPath), taskTypesPath, projectPath);
	promptDirs = layers.promptDirs;
	string[] loadedPaths;
	auto config = loadTaskTypeLayers(layers.yamlPaths, loadedPaths);
	stderr.writefln("Loaded task type YAML layers in order: %s", loadedPaths.join(", "));
	stderr.writefln("Task type prompt search path: %s", promptDirs.join(", "));
	return config;
}
