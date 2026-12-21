module cydo.workflow.worktree_lock;

import cydo.domain.tasks.model : TaskData;

int lockKey(const TaskData* task) pure
{
	if (task.worktreeTid > 0)
		return task.worktreeTid;
	return task.parentTid == 0 ? task.tid : 0;
}

bool writesWorktree(const TaskData* task, bool readOnly) pure
{
	const key = lockKey(task);
	return key > 0 && !task.resource.isVirtual && writesCheckout(readOnly, key == task.tid);
}

bool writesCheckout(bool readOnly, bool ownsCheckout) pure
{
	return !readOnly || ownsCheckout;
}

bool sharesKey(const TaskData* first, const TaskData* second) pure
{
	const key = lockKey(first);
	return key > 0 && key == lockKey(second);
}
