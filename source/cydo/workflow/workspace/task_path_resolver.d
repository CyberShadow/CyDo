module cydo.workflow.workspace.task_path_resolver;

import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

import cydo.domain.tasks.model : TaskTable;

import std.algorithm : endsWith, startsWith;
import std.exception : enforce;
import std.format : format;

import cydo.domain.task_types.definition : PromptTemplate, UserEntryPointDef, WorktreeMode, byName, parsePromptTemplateText;
import cydo.domain.tasks.model : TaskData, checkoutCwdForProject, isHistoryCopyRelation, outputPathForTaskDir, ownerTid,
	resolveTaskDir, worktreePathForTaskDir;
import cydo.foundation.text.template_functions : PromptConfigException;
import cydo.runtime.config : WorkspaceConfig;

package(cydo):

struct TaskPathResolverHost
{
	ProjectRepoResolution delegate(string projectPath) projectRepo;
	TaskData* delegate(int tid) getTask;
	const(WorkspaceConfig)[] delegate() workspaces;
	PromptTemplate delegate() taskDirTemplate;
	string delegate() dataDir;
	const(UserEntryPointDef)[] delegate(string projectPath) entryPointsForProject;
}

struct ResolvedWorkspace
{
	string name;
	string root;
}

class TaskPathResolver
{
	private TaskPathResolverHost host_;
	private alias EntryPoints = typeof(TaskPathResolverHost.entryPointsForProject);

	this(TaskPathResolverHost host)
	{
		host_ = host;
	}

	string findWorkspaceRoot(string workspaceName)
	{
		foreach (ref ws; host_.workspaces())
			if (ws.name == workspaceName)
				return ws.root;
		return "";
	}

	ResolvedWorkspace workspaceForTask(int tid, string workspace, string projectPath)
	{
		if (workspace.length > 0)
		{
			auto wsRoot = findWorkspaceRoot(workspace);
			if (wsRoot.length == 0)
				throw new PromptConfigException(format!"Cannot resolve task_dir for task %d: unknown workspace '%s'"(
					tid, workspace));
			return ResolvedWorkspace(workspace, wsRoot);
		}

		ResolvedWorkspace matched;
		if (projectPath.length > 0)
			foreach (ref ws; host_.workspaces())
				if (pathIsUnderRoot(projectPath, ws.root))
				{
					if (matched.name.length > 0 && matched.name != ws.name)
						throw new PromptConfigException(format!"Cannot resolve task_dir for task %d: project path '%s' matches multiple workspace roots ('%s' at '%s' and '%s' at '%s')"(
							tid, projectPath, matched.name, matched.root, ws.name, ws.root));
					matched = ResolvedWorkspace(ws.name, ws.root);
				}
		if (matched.name.length > 0)
			return matched;

		throw new PromptConfigException(format!"Cannot resolve task_dir for task %d: missing workspace_root"(tid));
	}

	string delegate(int) captureTaskDir(const TaskData* task)
	{
		auto projectPath = task.projectPath;
		auto workspace = workspaceForTask(task.tid, task.workspace, projectPath);
		auto repoPath = host_.projectRepo(projectPath).repoPath;
		auto taskDirTemplate = host_.taskDirTemplate();
		auto dataDir = host_.dataDir();
		return (int tid) => resolveTaskDir(tid, workspace.name, workspace.root, dataDir, projectPath, repoPath, taskDirTemplate);
	}

	string resolveTaskDirForTask(int tid, string workspace, string projectPath)
	{
		auto resolved = workspaceForTask(tid, workspace, projectPath);
		auto repoPath = host_.projectRepo(projectPath).repoPath;
		return resolveTaskDir(tid, resolved.name, resolved.root, host_.dataDir(), projectPath, repoPath,
			host_.taskDirTemplate());
	}

	string taskDir(ref const TaskData td)
	{
		return resolveTaskDirForTask(td.tid, td.workspace, td.projectPath);
	}

	string taskDir(const TaskData* td)
	{
		enforce(td !is null, "TaskData pointer must not be null");
		return taskDir(*td);
	}

	string outputPath(ref const TaskData td)
	{
		return outputPathForTaskDir(taskDir(td));
	}

	string outputPath(const TaskData* td)
	{
		enforce(td !is null, "TaskData pointer must not be null");
		return outputPath(*td);
	}

	string tryResolveTaskDir(int tid, string workspace, string projectPath)
	{
		try
			return resolveTaskDirForTask(tid, workspace, projectPath);
		catch (PromptConfigException)
			return null;
	}

	string worktreePath(const TaskData* td)
	{
		enforce(td !is null, "TaskData pointer must not be null");
		if (td.worktreeTid <= 0)
			return null;

		auto owner = enforce(host_.getTask(td.worktreeTid), format!"Task %d references missing worktree owner task %d"(
			td.tid, td.worktreeTid));
		return worktreePathForTaskDir(taskDir(owner));
	}

	string tryEffectiveCwd(const TaskData* td, scope EntryPoints entries = null)
	{
		try
			return resolveEffectiveCwd(td, entries is null ? host_.entryPointsForProject : entries);
		catch (PromptConfigException)
			return null;
	}

	string effectiveCwd(const TaskData* td)
	{
		return resolveEffectiveCwd(td, host_.entryPointsForProject);
	}

	private string resolveEffectiveCwd(const TaskData* td, scope EntryPoints entries)
	{
		auto placement = effectiveCwdPlacement(td);
		return launchesInCheckout(placement, entries)
			? workDirectory(placement) : placement.projectPath;
	}

	private const(TaskData)* effectiveCwdPlacement(const TaskData* td)
	{
		enforce(td !is null, "TaskData pointer must not be null");
		return td.resource.isVirtual ? host_.getTask(ownerTid(*td, host_.getTask)) : td;
	}

	string workDirectory(const TaskData* td)
	{
		enforce(td !is null, "TaskData pointer must not be null");
		return td.hasWorktree
			? checkoutCwdForProject(td.projectPath, host_.projectRepo(td.projectPath).repoPath, worktreePath(td))
			: td.projectPath;
	}

	private bool launchesInCheckout(const TaskData* td, scope EntryPoints entries)
	{
		if (!td.hasWorktree)
			return false;
		auto origin = checkoutOrigin(td);
		if (origin.parentTid > 0)
			return true;
		if (origin.entryPoint.length == 0)
			return false;

		assert(entries !is null);
		auto ep = entries(origin.projectPath).byName(origin.entryPoint);
		return ep !is null && (ep.worktree == WorktreeMode.require || ep.worktree == WorktreeMode.fork);
	}

	private const(TaskData)* checkoutOrigin(const(TaskData)* origin)
	{
		while (origin.resource.isVirtual || isHistoryCopyRelation(origin.relationType))
		{
			auto parent = host_.getTask(origin.parentTid);
			enforce(parent !is null, format!"Task %d references missing history origin task %d"(
				origin.tid, origin.parentTid));
			origin = parent;
		}
		return origin;
	}

	static bool pathIsUnderRoot(string path, string root)
	{
		return root.length > 0
			&& (path == root || path.startsWith(root.endsWith("/") ? root : root ~ "/"));
	}
}

@("Worktree configuration failures and missing owners, rows 7, 9, 12, 15–18")
unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.file : FileException;
	import std.path : buildPath;
	import cydo.domain.tasks.model : defaultTaskDirTemplate;
	import cydo.foundation.testing : TestDir, testGitEnvironment;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("wp");
	auto outer = scratch.path;
	auto inner = buildPath(outer, "project");
	auto missingFile = buildPath(outer, "missing");
	auto missingInput = `{{ read_file("` ~ missingFile ~ `") }}/{{ tid }}`;
	auto task = TaskData(7, "outer", "");
	task.worktreeTid = task.tid;
	task.entryPoint = "isolated";
	PromptTemplate taskDirTemplate;
	auto resolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int tid) => tid == task.tid ? &task : null,
		workspaces: () => [
			WorkspaceConfig(name: "outer", root: outer),
			WorkspaceConfig(name: "inner", root: inner),
		],
		taskDirTemplate: () => taskDirTemplate,
		dataDir: () => buildPath(scratch.path, "data"),
		entryPointsForProject: (string) => [UserEntryPointDef(name: "isolated", worktree: WorktreeMode.require)],
	));

	struct Failure
	{
		string template_;
		string workspace;
		string projectPath;
		string reason;
	}
	auto failures = [
		Failure("/x/{{ range(tid) }}", "outer", "", "Trying to convert long"),
		Failure(missingInput, "outer", "", missingFile),
		Failure("tasks/{{ tid }}", "outer", "", "must render an absolute path"),
		Failure(defaultTaskDirTemplate, "unknown", "", "unknown workspace 'unknown'"),
		Failure(defaultTaskDirTemplate, "", inner, "multiple workspace"),
		Failure(defaultTaskDirTemplate, "", "/elsewhere", "missing workspace_root"),
	];
	string delegate()[] strictResolvers = [
		() => resolver.taskDir(&task),
		() => resolver.outputPath(&task),
		() => resolver.worktreePath(&task),
		() => resolver.effectiveCwd(&task),
	];
	foreach (ref failure; failures)
	{
		taskDirTemplate = parsePromptTemplateText(failure.template_);
		import core.lifetime : move;
		auto replacement = TaskData(task.tid, failure.workspace, failure.projectPath);
		replacement.entryPoint = task.entryPoint;
		replacement.worktreeTid = task.worktreeTid;
		move(replacement, task);
		foreach (resolve; strictResolvers)
		{
			auto error = collectException!PromptConfigException(resolve());
			assert(error !is null, failure.reason);
			assert(error.msg.canFind(failure.reason), error.msg);
			if (failure.template_ == missingInput)
			{
				auto inputError = cast(PromptConfigException) error.next;
				assert(inputError !is null && cast(FileException) inputError.next !is null, error.msg);
			}
		}
		assert(resolver.tryEffectiveCwd(&task) is null);
		assert(resolver.tryResolveTaskDir(task.tid, task.workspace, task.projectPath) is null);
		auto projectOnly = TaskData(8, task.workspace, "/project-only");
		assert(resolver.tryEffectiveCwd(&projectOnly) == projectOnly.projectPath);
	}

	task.worktreeTid = 42;
	foreach (resolve; [() => resolver.tryEffectiveCwd(&task), () => resolver.effectiveCwd(&task)])
	{
		auto error = collectException(resolve());
		assert(error !is null && cast(PromptConfigException) error is null);
		assert(error.msg == "Task 7 references missing worktree owner task 42", error.msg);
	}
}

@("Task directories derive a missing workspace name from the project")
unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.path : buildPath;
	import cydo.domain.tasks.model : defaultTaskDirTemplate;
	import cydo.foundation.testing : TestDir;

	auto scratch = TestDir("wp");
	auto root = buildPath(scratch.path, "workspace");
	auto project = buildPath(root, "project");
	auto dataDir = buildPath(scratch.path, "data");
	auto workspaces = [WorkspaceConfig(name: "inferred", root: root)];
	auto task = TaskData(7, "", project);
	auto resolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		workspaces: () => workspaces,
		taskDirTemplate: () => parsePromptTemplateText(defaultTaskDirTemplate),
		dataDir: () => dataDir,
	));

	auto expected = buildPath(dataDir, "tasks", "inferred", "7");
	assert(resolver.taskDir(&task) == expected);
	assert(resolver.captureTaskDir(&task)(7) == expected);

	// Equal roots still leave the directory name ambiguous.
	workspaces ~= WorkspaceConfig(name: "alias", root: root);
	auto error = collectException!PromptConfigException(resolver.taskDir(&task));
	assert(error !is null);
	foreach (fragment; ["inferred", "alias", root])
		assert(error.msg.canFind(fragment), error.msg);
}

@("Launch cwd follows placement at the history origin")
unittest
{
	import std.conv : to;
	import std.exception : collectException;
	import std.file : mkdirRecurse;
	import std.path : buildPath;
	import cydo.domain.task_types.definition : UserEntryPointDef, WorktreeMode;
	import cydo.domain.tasks.model : defaultTaskDirTemplate;
	import cydo.foundation.testing : TestDir, initTestRepo, testGitEnvironment;
	import cydo.protocol : TaskResourceKind;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("cwd");
	auto repo = buildPath(scratch.path, "repo");
	auto project = buildPath(repo, "nested", "project");
	mkdirRecurse(project);
	initTestRepo(gitEnv, repo);

	TaskTable tasks;
	UserEntryPointDef[] entryPoints = [
		UserEntryPointDef(name: "default", worktree: WorktreeMode.inherit),
		UserEntryPointDef(name: "isolated", worktree: WorktreeMode.require),
		UserEntryPointDef(name: "forked", worktree: WorktreeMode.fork),
	];
	import cydo.workflow.workspace.project_repos : probeProjectRepo;
	auto projectRepo = probeProjectRepo(project);
	int entryPointLookups;
	auto resolver = new TaskPathResolver(TaskPathResolverHost(
		projectRepo: path => projectRepo,
		getTask: (int tid) => tid in tasks,
		workspaces: () => [WorkspaceConfig(name: "local", root: scratch.path)],
		taskDirTemplate: () => parsePromptTemplateText(defaultTaskDirTemplate),
		dataDir: () => buildPath(scratch.path, "data"),
		entryPointsForProject: (string path) {
			assert(path == project);
			entryPointLookups++;
			return entryPoints;
		},
	));

	struct Placement
	{
		string description;
		int tid;
		int worktreeTid;
		int parentTid;
		string relation;
		string entryPoint;
		bool checkout;
		int lookups;
		TaskResourceKind kind;
	}
	foreach (row; [
		Placement("project only", 1, 0, 0, "", "isolated", false, 0),
		Placement("root after CreateWorktree", 3, 3, 0, "", "default", false, 1),
		Placement("child using parent's worktree", 2, 3, 3, "", "", true, 0),
		Placement("require entry point", 4, 4, 0, "", "isolated", true, 1),
		Placement("fork entry point", 5, 5, 0, "", "forked", true, 1),
		Placement("no entry point", 6, 6, 0, "", "", false, 0),
		Placement("unknown entry point", 7, 7, 0, "", "unknown", false, 1),
		Placement("fork of a root after CreateWorktree", 8, 3, 3, "fork", "", false, 1),
		Placement("fork of an isolated root", 9, 4, 4, "fork", "", true, 1),
		Placement("fork of a child", 10, 3, 2, "fork", "", true, 0),
		Placement("undo backup of a fork of a child", 11, 3, 10, "undo-backup", "", true, 0),
		Placement("undo backup of a fork of a project root", 13, 3, 8, "undo-backup", "", false, 1),
		Placement("native child of a project root", 15, 0, 3, "native-subagent", "", false, 1, TaskResourceKind.codex_thread),
		Placement("fork of a native child", 16, 3, 15, "fork", "", false, 1),
		Placement("fork of a native child's fork", 17, 3, 16, "fork", "", false, 1),
		Placement("native child of an isolated root", 18, 0, 4, "native-subagent", "", true, 1, TaskResourceKind.codex_thread),
		Placement("fork of a native child of an isolated root", 19, 4, 18, "fork", "", true, 1),
		Placement("native child of a fork of a native child", 20, 0, 16, "native-subagent", "", false, 1, TaskResourceKind.codex_thread),
	])
	{
		tasks[row.tid] = TaskData(row.tid, "local", project);
		auto task = row.tid in tasks;
		task.worktreeTid = row.worktreeTid;
		task.parentTid = row.parentTid;
		task.relationType = row.relation;
		task.entryPoint = row.entryPoint;
		task.resource = typeof(task.resource)(row.kind, task.resource.id);

		const placementWorktreeTid = row.kind == TaskResourceKind.whole_session
			? row.worktreeTid : tasks[row.parentTid].worktreeTid;
		auto expected = row.checkout
			? buildPath(scratch.path, "data", "tasks", "local", placementWorktreeTid.to!string, "worktree",
				"nested", "project")
			: project;
		entryPointLookups = 0;
		assert(resolver.effectiveCwd(task) == expected, row.description);
		assert(entryPointLookups == row.lookups, row.description);
	}

	entryPoints[1].worktree = WorktreeMode.inherit;
	assert(resolver.effectiveCwd(&tasks[4]) == project);
	entryPoints = null;
	assert(resolver.effectiveCwd(&tasks[5]) == project);

	auto orphan = TaskData(14, "local", project);
	orphan.worktreeTid = 4;
	orphan.parentTid = 42;
	orphan.relationType = "fork";
	foreach (resolve; [() => resolver.tryEffectiveCwd(&orphan), () => resolver.effectiveCwd(&orphan)])
	{
		auto error = collectException(resolve());
		assert(error !is null && cast(PromptConfigException) error is null);
		assert(error.msg == "Task 14 references missing history origin task 42", error.msg);
	}
}
