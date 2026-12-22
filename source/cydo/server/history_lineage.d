module cydo.server.history_lineage;

import core.time : MonoTime, minutes;
import std.exception : enforce;
import std.logger : infof;

import ae.sys.timing : mainTimer, Timer, TimerTask;

import cydo.agent.contract : TaskHistoryResolution, TaskHistoryResolutionKind, UnavailableHistoryKind;
import cydo.domain.storage.persistence : LoadedHistory;
import cydo.domain.tasks.model : historyWatermark, TaskData, Watermark;
import cydo.protocol : TaskReloadReason;
import cydo.server.app : App;
import cydo.server.history_operations_publisher : HistoryOperationsPublisher;
import cydo.web.client_hub : ClientHub;
import cydo.workflow.history.jsonl_tracker : JsonlTracker;
import cydo.workflow.history.native_history : unavailableHistoryBody;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.workflow.sessions.task_runner : HistoryOwner, TaskSessionRunner;

package(cydo):

void rebindUndoneSession(App app, int tid, int childTid, string oldSid, string newSid, ref bool committed)
{
	auto task = app.lookupTask(tid);
	enforce(task !is null, "Task not found");
	auto child = app.lookupTask(childTid);
	assert(child !is null && child.agentSessionId.length == 0);
	enforce(task.agentSessionId == oldSid, "Task history changed before undo completed");
	app.withTaskMutationTransaction({
		app.persistence.setAgentSessionId(childTid, oldSid);
		app.persistence.setAgentSessionId(tid, newSid);
	});
	committed = true;
	TaskData.rebindSessionIds(*task, *child, newSid, oldSid);
	app.publishImportOwnershipChange(oldSid);
	app.publishImportOwnershipChange(newSid);
	app.taskList.catalogChanged(childTid);
	app.taskList.catalogChanged(tid);
}

struct HistoryLineageHost
{
	ClientHub clientHub;
	JsonlTracker* jsonlTracker;
	HistoryOperationsPublisher historyOperationsPublisher;
	TaskSessionRunner delegate() taskSessionRunner;
	HistoryEventPipeline delegate() historyPipeline;
	TaskData* delegate(int tid) getTask;
	TaskHistoryResolution delegate(int tid) resolveTaskHistory;
	void delegate(int tid, TaskReloadReason reason, string undoAnchor) emitTaskReload;
	bool delegate() shuttingDown;
}

final class HistoryLineage
{
	private enum gracePeriod = 5.minutes;
	private TimerTask[int] pending;
	private bool closed;
	private HistoryLineageHost host;

	version (unittest) package(cydo.server) Timer testTimer;

	this(HistoryLineageHost host)
	{
		this.host = host;
	}

	void schedule(int tid)
	{
		if (closed || host.clientHub.hasSubscribers(tid) || tid in pending)
			return;
		auto timer = mainTimer;
		version (unittest)
			if (testTimer !is null)
				timer = testTimer;
		auto expiry = new TimerTask((Timer, TimerTask) {
			pending.remove(tid);
			release(tid);
		});
		expiry.daemon = true;
		pending[tid] = expiry;
		timer.add(expiry, MonoTime.currTime + gracePeriod);
	}

	void cancel(int tid)
	{
		if (auto expiry = tid in pending)
		{
			(*expiry).cancel();
			pending.remove(tid);
		}
	}

	void close()
	{
		closed = true;
		foreach (tid; pending.keys)
			cancel(tid);
	}

	version (unittest) package(cydo.server) TimerTask pendingTimer(int tid)
	{
		return pending.get(tid, null);
	}

	void reportUnavailableHistory(int tid,
		const ref TaskHistoryResolution resolution)
	{
		handleUnavailableHistory(tid, resolution, false);
	}

	private void handleUnavailableHistory(int tid,
		const ref TaskHistoryResolution resolution, bool reload)
	{
		assert(resolution.kind == TaskHistoryResolutionKind.unavailable,
			"Only unavailable history resolutions may be reported");
		auto td = host.getTask(tid);
		assert(td !is null, "Unavailable history report requires an existing task");
		assert(!td.resource.isVirtual, "The pipeline installs virtual history diagnostics");
		auto unavailable = resolution.requireUnavailable();
		auto body = unavailableHistoryBody(unavailable);
		if (unavailable.kind == UnavailableHistoryKind.driverRead)
		{
			host.historyPipeline().appendLoadDiagnostic(tid, "Failed to load session history", body);
			return;
		}
		if (reload)
			td.history.reload(Watermark.unreadable());
		else
			resetSubmissionLineage(tid, Watermark.unreadable());
		td.history.load((ulong) => LoadedHistory.init);
		host.emitTaskReload(tid, TaskReloadReason.history_unavailable, null);
		host.historyPipeline().appendTaskDiagnostic(tid, "Failed to load session history", body);
	}

	void resetHistoryWatermarkAfterExit(int tid)
	{
		resetHistoryWatermark(tid, true);
	}

	void resetHistoryWatermarkOnly(int tid)
	{
		resetHistoryWatermark(tid, false);
	}

	void handleHistoryLineageInvalidated(int tid)
	{
		auto td = host.getTask(tid);
		assert(td !is null, "history lineage invalidated for missing task");
		host.jsonlTracker.invalidateLineage(tid);
		auto resolution = host.resolveTaskHistory(tid);
		if (resolution.kind == TaskHistoryResolutionKind.access)
			resetSubmissionLineage(tid, historyWatermark(resolution.requireAccess()), TaskReloadReason.history_lineage);
		else if (resolution.kind == TaskHistoryResolutionKind.unavailable)
		{
			reportUnavailableHistory(tid, resolution);
			return;
		}
		else
			resetSubmissionLineage(tid, Watermark.none(), TaskReloadReason.history_lineage);
		host.jsonlTracker.startJsonlWatch(tid);
	}

	void resetSubmissionLineage(int tid, Watermark wm)
	{
		if (auto session = host.taskSessionRunner().sessionForTask(tid))
			session.invalidatePendingSubmittedMessages();
		auto task = host.getTask(tid);
		assert(task !is null);
		task.clearSubmissionCorrelationState();
		task.history.reset(wm);
	}

	void resetSubmissionLineage(int tid, Watermark wm, TaskReloadReason reason, string undoAnchor = null)
	{
		resetSubmissionLineage(tid, wm);
		host.emitTaskReload(tid, reason, undoAnchor);
	}

	private void release(int tid)
	{
		if (host.shuttingDown())
			return;
		auto task = host.getTask(tid);
		if (task is null || task.resource.isVirtual || host.clientHub.hasSubscribers(tid)
			|| host.taskSessionRunner().historyOwner(tid) != HistoryOwner.none
			|| !task.history.isLoaded || host.historyPipeline().hasPendingHistory(tid))
			return;
		auto resolution = host.resolveTaskHistory(tid);
		if (resolution.kind != TaskHistoryResolutionKind.access)
			return;
		auto watermark = historyWatermark(resolution.requireAccess());
		if (!watermark.isDeferred)
			return;
		host.jsonlTracker.invalidateLineage(tid);
		deferLoadedHistory(task, watermark);
		infof("Released history for task %d", tid);
	}

	private static void deferLoadedHistory(TaskData* task, Watermark watermark)
	{
		task.clearSubmissionCorrelationState();
		task.history.reload(watermark);
	}

	private void resetHistoryWatermark(int tid, bool continuingLineage)
	{
		auto task = host.getTask(tid);
		if (task is null)
			return;
		assert(!task.resource.isVirtual, "The pipeline owns virtual history invalidation");
		auto previousHistoryMode = host.historyOperationsPublisher.servedHistoryMode(tid);
		host.jsonlTracker.invalidateLineage(tid);
		auto resolution = host.resolveTaskHistory(tid);
		if (resolution.kind == TaskHistoryResolutionKind.unavailable)
		{
			if (continuingLineage)
				task.clearSubmissionCorrelationState();
			handleUnavailableHistory(tid, resolution, continuingLineage);
		}
		else
		{
			Watermark wm;
			if (resolution.kind == TaskHistoryResolutionKind.access)
				wm = historyWatermark(resolution.requireAccess());
			else if (resolution.kind == TaskHistoryResolutionKind.orphanAgent)
				wm = Watermark.unreadable();
			if (continuingLineage)
			{
				deferLoadedHistory(task, wm);
				host.emitTaskReload(tid, TaskReloadReason.exit, null);
			}
			else
				resetSubmissionLineage(tid, wm, TaskReloadReason.exit);
		}
		if (!continuingLineage && previousHistoryMode != host.historyOperationsPublisher.servedHistoryMode(tid))
			host.historyOperationsPublisher.schedule(tid);
	}
}
