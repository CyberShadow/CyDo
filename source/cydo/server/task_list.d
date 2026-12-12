module cydo.server.task_list;

import std.exception : enforce;
import std.typecons : Nullable;

package(cydo):

struct TaskListScope
{
	int tid;
	int parentTid;
	string workspace;
	string projectPath;
}

bool countsAsTaskListChild(TaskListScope parent, TaskListScope child)
{
	return child.parentTid == parent.tid
		&& parent.projectPath.length > 0
		&& child.workspace == parent.workspace
		&& child.projectPath == parent.projectPath;
}

size_t[int] countTaskListChildren(TaskListScope[] scopes)
{
	size_t[int] indexByTid;
	size_t[int] childCounts;
	foreach (index, taskScope; scopes)
	{
		enforce(taskScope.tid > 0, "Task list scope tid must be positive");
		enforce((taskScope.tid in indexByTid) is null,
			"Task list scopes must not contain duplicate tids");
		indexByTid[taskScope.tid] = index;
		childCounts[taskScope.tid] = 0;
	}

	foreach (child; scopes)
	{
		auto parentIndex = child.parentTid in indexByTid;
		if (parentIndex is null)
			continue;
		auto parent = scopes[*parentIndex];
		if (countsAsTaskListChild(parent, child))
			childCounts[parent.tid]++;
	}
	return childCounts;
}

struct TaskLaunchAvailability
{
	bool nonOfferBrowseOnly;
	Nullable!(string[]) importDestinations;
	string importUnavailableReason;
}

unittest
{
	auto childCounts = countTaskListChildren([
		TaskListScope(1, 0, "main", "/repo"),
		TaskListScope(2, 1, "main", "/repo"),
		TaskListScope(3, 2, "main", "/repo"),
		TaskListScope(4, 1, "main", "/other-project"),
		TaskListScope(5, 1, "other", "/repo"),
		TaskListScope(6, 0, "main", ""),
		TaskListScope(7, 6, "main", ""),
		TaskListScope(8, 1, "main", "/repo"),
	]);
	assert(childCounts[1] == 2,
		"Only same-workspace, same-project direct children count");
	assert(childCounts[2] == 1, "Grandchildren count only for their direct parent");
	assert(childCounts[6] == 0, "Parents without a project do not advertise children");
	assert(childCounts[3] == 0 && childCounts[4] == 0 && childCounts[5] == 0
		&& childCounts[7] == 0 && childCounts[8] == 0);
}
