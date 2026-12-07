module cydo.workflow.workspace.task_path_resolver;

import std.algorithm : endsWith, startsWith;
import std.exception : enforce;
import std.format : format;

import cydo.domain.tasks.model : TaskData, outputPathForTaskDir,
	resolveProjectRepoPath, resolveTaskDir, worktreePathForTaskDir;
import cydo.foundation.text.template_functions : PromptConfigException;
import cydo.runtime.config : WorkspaceConfig;

package(cydo):

struct TaskPathResolverHost
{
	TaskData* delegate(int tid) getTask;
	WorkspaceConfig[] delegate() workspaces;
	string delegate() taskDirTemplate;
}

class TaskPathResolver
{
	private TaskPathResolverHost host_;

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

	string workspaceRootForTask(int tid, string workspace, string projectPath)
	{
		if (workspace.length > 0)
		{
			auto wsRoot = findWorkspaceRoot(workspace);
			if (wsRoot.length == 0)
				throw new PromptConfigException(format!"Cannot resolve task_dir for task %d: unknown workspace '%s'"(
					tid, workspace));
			return wsRoot;
		}

		string matchedRoot;
		if (projectPath.length > 0)
			foreach (ref ws; host_.workspaces())
				if (pathIsUnderRoot(projectPath, ws.root))
				{
					if (matchedRoot.length > 0 && matchedRoot != ws.root)
						throw new PromptConfigException(format!"Cannot resolve task_dir for task %d: project path '%s' matches multiple workspace roots ('%s' and '%s')"(
							tid, projectPath, matchedRoot, ws.root));
					matchedRoot = ws.root;
				}
		if (matchedRoot.length > 0)
			return matchedRoot;

		throw new PromptConfigException(format!"Cannot resolve task_dir for task %d: missing workspace_root"(tid));
	}

	string resolveTaskDirForTask(int tid, string workspace, string projectPath)
	{
		auto root = workspaceRootForTask(tid, workspace, projectPath);
		auto repoPath = resolveProjectRepoPath(projectPath);
		return resolveTaskDir(tid, workspace, root, projectPath, repoPath,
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

		auto ownerTd = host_.getTask(td.worktreeTid);
		enforce(ownerTd !is null, format!"Task %d references missing worktree owner task %d"(
			td.tid, td.worktreeTid));
		return worktreePathForTaskDir(taskDir(ownerTd));
	}

	string tryEffectiveCwd(const TaskData* td)
	{
		try
			return effectiveCwd(td);
		catch (PromptConfigException)
			return null;
	}

	string effectiveCwd(const TaskData* td)
	{
		enforce(td !is null, "TaskData pointer must not be null");
		return td.effectiveCwd(worktreePath(td));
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
	string taskDirTemplate;
	auto resolver = new TaskPathResolver(TaskPathResolverHost(
		getTask: (int tid) => tid == task.tid ? &task : null,
		workspaces: () => [
			WorkspaceConfig(name: "outer", root: outer),
			WorkspaceConfig(name: "inner", root: inner),
		],
		taskDirTemplate: () => taskDirTemplate,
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
		Failure(defaultTaskDirTemplate, "", inner, "matches multiple workspace roots"),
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
		taskDirTemplate = failure.template_;
		task.workspace = failure.workspace;
		task.projectPath = failure.projectPath;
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
