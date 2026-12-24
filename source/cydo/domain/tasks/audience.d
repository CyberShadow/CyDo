module cydo.domain.tasks.audience;

import cydo.agent.contract : TaskResource;
import cydo.domain.tasks.model : TaskTable;
import std.exception : enforce;
import std.format : format;

import cydo.domain.task_types.definition : SingletonDef, TaskTypeDef, UserEntryPointDef, byName, isUserFacingType;
public import cydo.domain.task_types.definition : TaskAudience;
import cydo.domain.tasks.model : TaskData, isHistoryCopyRelation;

/// Identify the actual singleton instance, using its entry point.
inout(SingletonDef)* singletonOf(ref const TaskData td, inout SingletonDef[] singletons)
{
	return td.parentTid <= 0 && td.entryPoint.length > 0
		? singletons.byName(td.entryPoint) : null;
}

/// With task types, entry points and singletons unchanged, a task's audience
/// is fixed for its lifetime. See docs/assumptions.md.
TaskAudience taskAudience(const(TaskData)* td, scope const(TaskData)* delegate(int) lookup,
	const(TaskTypeDef)[] types, const(UserEntryPointDef)[] entryPoints, const(SingletonDef)[] singletons)
{
	auto origin = td;
	while (!origin.resource.isVirtual && isHistoryCopyRelation(origin.relationType))
	{
		auto parent = lookup(origin.parentTid);
		enforce(parent !is null, format!"Task %d references missing history origin task %d"(
			origin.tid, origin.parentTid));
		origin = parent;
	}
	if (origin.parentTid > 0)
		return TaskAudience.agentic;
	if (singletonOf(*origin, singletons) !is null)
		return TaskAudience.singleton;
	if (isUserFacingType(types, entryPoints, td.taskType))
		return TaskAudience.userFacing;
	return TaskAudience.agentic;
}

unittest
{
	import std.exception : assertThrown;

	import cydo.domain.task_types.definition : loadTaskTypes, packagedTaskTypesPath;
	import cydo.protocol : TaskResourceKind;

	auto config = loadTaskTypes(packagedTaskTypesPath());
	TaskTable tasks;
	void add(int tid, string type, int parentTid = 0, string relation = "", string entry = "")
	{
		tasks[tid] = TaskData(tid, "local", "");
		auto task = tid in tasks;
		task.taskType = type;
		task.parentTid = parentTid;
		task.relationType = relation;
		task.entryPoint = entry;
	}
	TaskAudience audience(int tid)
	{
		return taskAudience(tid in tasks, id => id in tasks,
			config.types, config.entryPoints, config.singletons);
	}

	foreach (i, type; ["conversation", "blank", "write_mode", "isolated", "plan_mode"])
	{
		auto tid = cast(int) i + 1;
		add(tid, type);
		assert(audience(tid) == TaskAudience.userFacing, type);
	}

	add(6, "integrator", 0, "", "integrator");
	assert(audience(6) == TaskAudience.singleton);
	add(7, "conversation", 1, "subtask");
	add(8, "conversation", 1, "continuation");
	add(9, "conversation", 42, "subtask");
	add(10, "conversation", 1, "fork");
	add(11, "conversation", 10, "fork");
	add(12, "conversation", 10, "undo-backup");
	add(13, "integrator", 6, "fork");
	assert(audience(13) == TaskAudience.singleton);
	add(14, "conversation", 7, "fork");
	add(15, "write_mode", 17, "fork");
	add(16, "conversation", 1);
	tasks[16].resource = TaskResource(TaskResourceKind.claude_subagent);
	add(17, "implement");
	add(19, TaskData.init.taskType, 1, "undo-backup");
	tasks[19].resource = TaskResource(TaskResourceKind.claude_pre_undo);
	add(20, "conversation", 19, "fork");
	add(21, "implement", 1, "subtask");
	add(22, "write_mode", 1, "fork");
	foreach (tid; [7, 8, 9, 14, 16, 17, 19, 20, 21])
		assert(audience(tid) == TaskAudience.agentic);
	foreach (tid; [10, 11, 12, 15, 22])
		assert(audience(tid) == TaskAudience.userFacing);

	add(18, "conversation", 42, "fork");
	assertThrown(audience(18));
}

unittest // Launch prompt helpers enable guidance for the shipped integrator singleton and omit it for plan.
{
	import cydo.domain.task_types.definition : loadTaskTypes, loadTaskTypeSystemPrompt, packagedTaskTypesPath;
	import cydo.domain.tasks.model : outputPathForTaskDir, statusFilePromptVar;
	import cydo.foundation.testing : TestDir;
	import std.algorithm : canFind;
	import std.path : buildPath, dirName;

	auto config = loadTaskTypes(packagedTaskTypesPath());
	auto dirs = [dirName(packagedTaskTypesPath())];
	auto taskDir = TestDir("status-launch");
	auto output = outputPathForTaskDir(taskDir.path);
	auto path = buildPath(taskDir.path, "STATUS.md");

	string render(string type, string entryPoint = "")
	{
		auto task = TaskData(1, "local", "");
		task.taskType = type;
		task.entryPoint = entryPoint;
		auto audience = taskAudience(&task, id => null,
			config.types, config.entryPoints, config.singletons);
		auto def = *config.types.byName(type);
		auto statusFile = statusFilePromptVar(def, audience == TaskAudience.userFacing,
			audience == TaskAudience.singleton, output);
		return loadTaskTypeSystemPrompt(def, config.types, type, dirs,
			audience, false, output, statusFile: statusFile);
	}

	auto integrator = render("integrator", "integrator");
	assert(integrator.canFind("## Status File") && integrator.canFind(path), integrator);
	assert(integrator.canFind("## Reaching the User"), integrator);

	auto plan = render("plan");
	assert(!plan.canFind("## Status File") && !plan.canFind(path), plan);
	assert(!plan.canFind("## Reaching the User"), plan);

	auto conversation = render("conversation");
	assert(!conversation.canFind("## Reaching the User"), conversation);
}
