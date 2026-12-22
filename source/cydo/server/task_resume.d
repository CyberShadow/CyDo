module cydo.server.task_resume;

import cydo.agent.resolver : PrivilegedTaskOverrideRefusal;
import cydo.agent.session : SessionStartSuperseded;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : TaskStatus;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.workflow.sessions.task_runner : TaskSessionRunner;

package(cydo.server) void resumeBrowserTask(int tid, TaskData* td, lazy bool archiveTransitioning,
	string delegate(ref const TaskData) taskLaunchRefusal, TaskSessionRunner taskSessionRunner,
	HistoryEventPipeline historyPipeline, void delegate(string) reply, void delegate() onGrant)
{
	if (td is null)
		return reply("Task does not exist");
	if (td.status == TaskStatus.sleeping)
		return reply("Use Wake to end the wait");
	if (td.archived)
		return reply("Task is archived");
	if (archiveTransitioning)
		return reply("Task is being archived");
	if (taskSessionRunner.nativeHistorySourceOperationInProgress(tid))
		return reply("Wait for the history operation before resuming this session");
	if (!td.firstSubmissionAccepted)
		return reply("Send a message to start this task");

	const joining = td.treeKilled ? td.currentUserWakePending : td.processQueue.alivePending;
	if ((td.treeKilled || taskSessionRunner.writableSession(tid) is null) && !joining)
	{
		if (auto refusal = taskLaunchRefusal(*td))
			return reply(refusal);
		if (td.agentSessionId.length == 0)
			return reply("This task has no saved session to resume");
		try
			taskSessionRunner.preflightRetryableTaskLaunch(tid);
		catch (PrivilegedTaskOverrideRefusal e)
		{
			historyPipeline.appendTaskDiagnostic(tid, "Failed to resume session", e.msg);
			return reply(e.msg);
		}
	}

	auto start = taskSessionRunner.startTask(tid, {
		// A coalesced wake can lose its own write to a history reset.
		// Preserve the Resume unless the replacement is already in use.
		if (joining && (td.status == TaskStatus.alive || td.turns.turnOpen))
			return;
		onGrant();
	}, userReopen: true);
	start.then({ reply(null); }, (Exception e) {
		reply(cast(SessionStartSuperseded) e ? null : e.msg);
	}).ignoreResult();
}
