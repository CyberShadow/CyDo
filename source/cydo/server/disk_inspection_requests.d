module cydo.server.disk_inspection_requests;

import cydo.workflow.worktree_lock : AdmissionOrigin;

import std.conv : to;
import std.string : representation;
import std.typecons : Nullable;

import ae.sys.data : Data;
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.session : SubmissionOutcome;
import cydo.domain.tasks.model : TaskData;
import cydo.foundation.client : Client;
import cydo.foundation.json : toJson;
import cydo.protocol : DiskNixClosureView, DiskUsageView, TaskDiskUsageMessage, WsMessage, WsRequestType;
import cydo.server.session_steering : refusalText;
import cydo.web.client_hub : ClientHub;
import cydo.workflow.sessions.disk_inspection : DiskInspections;
import cydo.workflow.sessions.disk_usage : DiskEvaluation, measureDiskUsageAsync;
import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity;
import cydo.workflow.sessions.task_runner : TaskAction, TaskActionDecision, TaskSessionRunner;
import cydo.workflow.sessions.yield_gates : DiskCleanupTrigger, diskCleanupVars;
import cydo.workflow.tools.backend : WorkflowToolsBackend;

package(cydo.server):

struct DiskInspectionRequestsHost
{
	TaskData* delegate(int tid) lookupTask;
	TaskActionDecision delegate(int tid) admitCleanup;
	void delegate(int tid, const ref TaskActionDecision decision, string command) recordUnavailableAgentRefusal;
	void delegate(Exception error) failFast;
	TaskSessionRunner runner;
	WorkflowToolsBackend workflow;
	ClientHub clients;
}

final class DiskInspectionRequests
{
	private DiskInspectionRequestsHost host_;
	private DiskInspections inspections_;

	this(DiskInspectionRequestsHost host)
	{
		host_ = host;
		inspections_ = new DiskInspections((int tid) {
			try
				return measureDiskUsageAsync(host_.runner.inspectionScanInput(tid));
			catch (Exception error)
				return reject!(DiskEvaluation, Exception)(error);
		});
	}

	version (unittest) void setScanForTest(Promise!DiskEvaluation delegate(int tid) scan)
	{
		inspections_ = new DiskInspections(scan);
	}

	void forget(int tid)
	{
		inspections_.forget(tid);
	}

	void handle(Client ws, WsMessage request)
	{
		if (request.type == WsRequestType.request_disk_usage)
			requestDiskUsage(ws, request);
		else
			requestDiskCleanup(ws, request);
	}

	private void requestDiskUsage(Client ws, WsMessage request)
	{
		const tid = request.tid;
		auto correlationId = request.correlation_id;
		void reply(Nullable!DiskUsageView usage, Nullable!string error)
		{
			auto message = TaskDiskUsageMessage(tid: tid, correlation_id: correlationId,
				usage: usage, error: error);
			host_.clients.sendTo(ws, Data(toJson(message).representation));
		}
		auto task = host_.lookupTask(tid);
		if (task is null)
			return reply(Nullable!DiskUsageView.init, Nullable!string("Task does not exist"));
		if (task.resource.isVirtual || !task.firstSubmissionAccepted)
			return reply(Nullable!DiskUsageView.init, Nullable!string("This task does not support disk usage"));
		inspections_.fresh(tid).then(
			(DiskEvaluation evaluation) => reply(Nullable!DiskUsageView(toView(evaluation)), Nullable!string.init),
			(Exception error) => reply(Nullable!DiskUsageView.init, Nullable!string(error.msg))
		).except(host_.failFast).ignoreResult();
	}

	private void requestDiskCleanup(Client ws, WsMessage request)
	{
		const tid = request.tid;
		auto correlationId = request.correlation_id;
		void finish(Client client, WsMessage json, string error)
		{
			host_.clients.finishTaskWrite(client, json, error, asynchronous: true);
		}
		void finishRequest(string error)
		{
			finish(ws, WsMessage(type: WsRequestType.request_disk_cleanup, tid: tid, correlation_id: correlationId), error);
		}
		bool admitted(TaskData* task)
		{
			if (task is null)
			{
				finishRequest("Task does not exist");
				return false;
			}
			auto decision = host_.admitCleanup(tid);
			if (!decision.admitted)
			{
				finishRequest(refusalText(decision.refusal.get, TaskAction.disk_cleanup,
					task.resource.isVirtual));
				host_.recordUnavailableAgentRefusal(tid, decision, WsRequestType.request_disk_cleanup);
			}
			return decision.admitted;
		}
		auto task = host_.lookupTask(tid);
		if (task is null)
			return finish(ws, request, "Task does not exist");
		assert(host_.admitCleanup(tid).admitted);
		const turnGeneration = task.turns.generation;
		bool turnStarted(TaskData* current)
		{
			return current !is null && current.turns.generation != turnGeneration;
		}
		inspections_.fresh(tid).then((DiskEvaluation evaluation) {
			host_.runner.admitWorktree(tid, AdmissionOrigin.diskCleanup, {
				auto current = host_.lookupTask(tid);
				if (turnStarted(current))
				{
					finishRequest("Task is busy");
					return;
				}
				if (!admitted(current))
					return;
				host_.workflow.requestDiskCleanup(tid, {
					Nullable!SharedTmpExclusivity exclusivity;
					if (evaluation.sharedTmpDir.length)
						exclusivity = host_.runner.liveSharedTmpExclusivity(tid);
					auto paths = host_.runner.diskDisplayPaths(tid);
					return diskCleanupVars(evaluation, DiskCleanupTrigger.manual, paths.taskDir,
						paths.temporaryDir, paths.sharedTmpDir, paths.hostTemporaryDir, exclusivity);
				}).then((SubmissionOutcome outcome) {
					finishRequest(outcome.rejection is null ? null : outcome.rejection.msg);
				}).except(host_.failFast).ignoreResult();
			}, {
				finishRequest("Disk cleanup was cancelled while waiting for the worktree");
			});
			return resolve();
		}, (Exception error) {
			finishRequest(turnStarted(host_.lookupTask(tid)) ? "Task is busy" : error.msg);
			return resolve();
		}).except(host_.failFast).ignoreResult();
	}
}

private DiskUsageView toView(DiskEvaluation evaluation)
{
	const usage = evaluation.usage;
	auto view = DiskUsageView(total_bytes: usage.totalBytes, task_bytes: usage.taskBytes,
		temporary_bytes: usage.temporaryBytes, task_dir: evaluation.taskDir, temporary_dir: evaluation.temporaryDir,
		has_fork_worktree: evaluation.hasForkWorktree, candidate_count: usage.topPaths.length + usage.remainingFileCount,
		candidate_bytes: usage.remainingFileBytes, unmeasured_count: usage.unmeasured.length,
		closure_count: evaluation.nix.entries.length, measured_at: evaluation.measuredAt);
	if (evaluation.sharedTmpDir.length)
	{
		view.shared_tmp_dir = evaluation.sharedTmpDir;
		view.shared_temporary_bytes = usage.sharedTemporaryBytes;
	}
	foreach (category; usage.absentRoots)
		view.absent ~= category.to!string;
	foreach (path; usage.topPaths)
		view.candidate_bytes += path.bytes;
	foreach (closure; evaluation.nix.entries)
		if (view.largest_closure.isNull || closure.closureSize > view.largest_closure.get.bytes
			|| (closure.closureSize == view.largest_closure.get.bytes
				&& closure.storePath < view.largest_closure.get.store_path))
			view.largest_closure = DiskNixClosureView(closure.storePath, closure.closureSize, closure.linkPaths.length);
	return view;
}
