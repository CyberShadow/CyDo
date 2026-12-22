module cydo.server.task_resume;

import cydo.agent.session : SessionStartSuperseded, startFailureReported;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : TaskStatus;
import cydo.workflow.sessions.task_runner : TaskSessionRunner;

package(cydo.server) void resumeBrowserTask(int tid, TaskData* td, TaskSessionRunner taskSessionRunner,
	void delegate(string) reply, void delegate() onGrant)
{
	if (td is null)
		return reply("Task does not exist");

	const joining = td.treeKilled ? td.currentUserWakePending : td.processQueue.alivePending;
	assert(joining || (!td.treeKilled && taskSessionRunner.writableSession(tid) !is null)
		|| td.agentSessionId.length);

	auto start = taskSessionRunner.startTask(tid, {
		// A coalesced wake can lose its own write to a history reset.
		// Preserve the Resume unless the replacement is already in use.
		if (joining && (td.status == TaskStatus.alive || td.turns.turnOpen))
			return;
		onGrant();
	}, userReopen: true);
	start.then({ reply(null); }, (Exception e) {
		reply(cast(SessionStartSuperseded) e || startFailureReported(e) ? null : e.msg);
	}).ignoreResult();
}
