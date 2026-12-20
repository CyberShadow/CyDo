module cydo.workflow.discovery.scanner;

import cydo.runtime.config : ProjectDiscoveryConfig;

import djinja.render : Render;

import std.path : baseName, buildPath, relativePath;
import std.file : exists, isDir, isSymlink, dirEntries, SpanMode;
import std.logger : warningf;

// ---------------------------------------------------------------------------
// Discovery constants and types
// ---------------------------------------------------------------------------

enum HARD_DEPTH_CAP = 20;

struct DiscoveredProject
{
	string workspace;   // workspace name
	string path;        // absolute path to repo root
	string name;        // path relative to workspace root (e.g., "cydo", "libs/ae")
}

package(cydo) string discoveryProjectName(string path, string workspaceRoot)
{
	return path == workspaceRoot ? baseName(path) : relativePath(path, workspaceRoot);
}

// ---------------------------------------------------------------------------
// Djinja expression evaluation helpers
// ---------------------------------------------------------------------------

// Context struct for djinja evaluation
private struct DiscoverCtx
{
	long depth;
	string relative_path;
	string name;
	bool is_project;
}

private Render compileExpression(string expr)
{
	import cydo.foundation.text.template_functions : compileDiscoveryExpression, loadTemplate;

	return compileDiscoveryExpression(loadTemplate(expr));
}

private bool evalExprBool(Render renderer, string dirPath,
	uint depth, string relativePath, string dirName,
	bool isProject = false)
{
	import cydo.foundation.text.template_functions : renderDiscoveryExpression;
	import uninode.serialization : serialize = serializeToUniNode;

	auto data = serialize(DiscoverCtx(cast(long) depth, relativePath, dirName, isProject));
	string result = renderDiscoveryExpression(renderer, data, dirPath);

	import std.string : strip;
	return result.strip() == "true";
}

// ---------------------------------------------------------------------------
// runDiscover — entry point for the CLI subcommand
// ---------------------------------------------------------------------------

/// Handle the discover subcommand.
/// Writes a JSON array of {path, name} objects to stdout and exits.
void runDiscover(string root, string name,
	string isProjectExpr, string recurseWhenExpr, string[] exclude)
{
	import std.json : JSONValue;
	import std.stdio : writeln;

	ProjectDiscoveryConfig pdConfig;
	pdConfig.is_project = isProjectExpr;
	pdConfig.recurse_when = recurseWhenExpr;

	auto projects = discoverProjects(root, name, exclude, pdConfig);

	JSONValue[] arr;
	foreach (ref p; projects)
		arr ~= JSONValue(["path": JSONValue(p.path), "name": JSONValue(p.name)]);

	writeln(JSONValue(arr).toString());
}

// ---------------------------------------------------------------------------
// discoverProjects — main discovery entry point
// ---------------------------------------------------------------------------

/// Discover projects within a workspace using configurable djinja expressions.
DiscoveredProject[] discoverProjects(
	string root, string name, string[] exclude, ProjectDiscoveryConfig pdConfig)
{
	import cydo.foundation.platform.path : expandTilde;

	root = expandTilde(root);

	if (!exists(root) || !isDir(root))
		return null;

	string isProjectExpr = pdConfig.is_project.length > 0
		? pdConfig.is_project
		: "{{ has_entry('.git') }}";

	string recurseWhenExpr = pdConfig.recurse_when.length > 0
		? pdConfig.recurse_when
		: "{{ not is_project and depth < 3 }}";

	auto isProject = compileExpression(isProjectExpr);
	auto recurseWhen = compileExpression(recurseWhenExpr);
	DiscoveredProject[] results;

	bool rootIsProject = evalExprBool(isProject, root, 0, ".", baseName(root));
	if (rootIsProject)
		results ~= DiscoveredProject(name, root, discoveryProjectName(root, root));

	if (evalExprBool(recurseWhen, root, 0, ".", baseName(root), rootIsProject))
		scanDir(root, root, 1, exclude, name, isProject, recurseWhen, results);

	return results;
}

// ---------------------------------------------------------------------------
// scanDir — recursive directory scanner
// ---------------------------------------------------------------------------

private void scanDir(string dir, string wsRoot, uint depth,
	const(string)[] exclude, string wsName,
	Render isProject, Render recurseWhen,
	ref DiscoveredProject[] results)
{
	if (depth >= HARD_DEPTH_CAP)
		return;

	try
	{
		foreach (entry; dirEntries(dir, SpanMode.shallow))
		{
			if (!entry.isDir)
				continue;

			auto dirName = baseName(entry.name);

			// Skip hidden directories
			if (dirName.length > 0 && dirName[0] == '.')
				continue;

			// Skip symlinks
			if (entry.isSymlink)
				continue;

			// Skip excluded names
			bool excluded = false;
			foreach (ex; exclude)
			{
				if (dirName == ex)
				{
					excluded = true;
					break;
				}
			}
			if (excluded)
				continue;

			auto relPath = discoveryProjectName(entry.name, wsRoot);

			bool isProj = evalExprBool(isProject, entry.name, depth, relPath, dirName);

			if (isProj)
				results ~= DiscoveredProject(wsName, entry.name, relPath);

			if (evalExprBool(recurseWhen, entry.name, depth, relPath, dirName, isProj))
				scanDir(entry.name, wsRoot, depth + 1, exclude, wsName,
					isProject, recurseWhen, results);
		}
	}
	catch (Exception e)
	{
		warningf("scanDir: error scanning %s: %s", dir, e.msg);
	}
}

@("Project discovery evaluates default and custom expressions across a directory tree")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.algorithm : map, sort;
	import std.array : array;
	import std.file : mkdirRecurse, symlink, write;
	import std.typecons : tuple;

	auto scratch = TestDir("discovery-scanner");
	auto root = buildPath(scratch.path, "workspace");
	auto child = buildPath(root, "child");
	auto nested = buildPath(child, "nested");

	foreach (project; [root, child, nested, buildPath(nested, "too-deep"),
		buildPath(root, ".hidden"), buildPath(root, "excluded")])
	{
		mkdirRecurse(buildPath(project, ".git"));
		write(buildPath(project, "project.marker"), "");
	}
	mkdirRecurse(buildPath(root, "missing-marker", ".git"));
	auto gitFile = buildPath(root, "git-file");
	mkdirRecurse(gitFile);
	write(buildPath(gitFile, ".git"), "");
	write(buildPath(gitFile, "project.marker"), "");
	symlink(child, buildPath(root, "linked-project"));

	string[] exclude = ["excluded"];
	auto defaultProjects = discoverProjects(root, "test", exclude, ProjectDiscoveryConfig.init);
	assert(defaultProjects.map!(p => tuple(p.name, p.path)).array ==
		[tuple("workspace", root)]);

	auto custom = ProjectDiscoveryConfig(
		"{{ has_file('project.marker') and has_dir('.git') }}",
		"{{ is_project and depth < 2 and (depth != 0 or (relative_path == '.' and name == 'workspace')) }}");
	auto customProjects = discoverProjects(root, "test", exclude, custom);
	assert(customProjects.map!(p => tuple(p.name, p.path)).array.sort().release ==
		[tuple("child", child), tuple(buildPath("child", "nested"), nested), tuple("workspace", root)]);
}

unittest // Project discovery expressions expose numeric helpers.
{
	import cydo.foundation.testing : TestDir;
	import std.file : mkdir;

	auto scratch = TestDir("discovery-min");
	auto project = buildPath(scratch.path, "project");
	mkdir(project);

	ProjectDiscoveryConfig config;
	config.is_project = "{{ min(depth, 2) == 1 }}";
	config.recurse_when = "{{ min(depth, 2) == 0 }}";
	auto projects = discoverProjects(scratch.path, "work", null, config);
	assert(projects.length == 1);
	assert(projects[0].path == project);
}
