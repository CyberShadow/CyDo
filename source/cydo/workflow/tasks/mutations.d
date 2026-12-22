module cydo.workflow.tasks.mutations;

import cydo.domain.tasks.model : TaskTable;

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, withTestAdmissionDefaults;

version (unittest) import cydo.foundation.client : TestClient;

import cydo.runtime.launch.types : MemoryKill;

import cydo.agent.resolver : TaskAgent, TaskAgentUnavailable;
version (unittest) import cydo.agent.resolver : testTaskAgent;
version (unittest) import cydo.foundation.testing : drainNextTicks, TestDir;

import core.lifetime : move;

import std.exception : enforce;
import std.file : exists, read, readText;
import std.logger : errorf, warningf;
import std.string : representation;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : OwnedJSONFragment, JSONFragment, JSONOptional, JSONPartial, isOwnedJson, jsonParse, toJson;
import ae.utils.promise : Promise, resolve;

import cydo.agent.drivers.agy : AgyAgent, AgySession;
import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
import cydo.agent.contract : ActionState, Agent, FileRewind, RewindResult, SessionConfig;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, ClaudeRewindUnconfirmed;
import cydo.agent.drivers.claude_branches : ClaudeAppendUndo, classifyClaudeUndo;
import cydo.agent.drivers.copilot : CopilotAgent, CopilotSession, CopilotSubagentHistoryRefused;
import cydo.agent.drivers.opencode : OpencodeAgent;
import cydo.agent.drivers.opencode.children : OpencodeChildRoute;
import cydo.agent.drivers.opencode.history : OpencodeUndoCut, opencodeUndoFiles, opencodeCutDigest, opencodeUndoScopeChanged, selectOpencodeUndoCut, translateHistoryRecords;
import cydo.agent.drivers.opencode.session : OpencodeSession;
import cydo.agent.drivers.codex : CodexAgent, CodexSession, codexTurnId;
version (unittest) import cydo.agent.drivers.codex : ThreadForkOutcome;
import cydo.agent.session : AgentSession, NativeHistoryMutationSession, EndingCause, EndMode, SessionEnding, SessionSubmissionCancelled, SubmissionOutcome, TaskWakeFailed;
import cydo.domain.storage.persistence : Durability, Persistence, createForkTask, noSourceLine;
import cydo.domain.task_types.definition : TaskTypeDef;
import cydo.domain.tasks.model : HistoryStore, NativeUndoState, TaskEnvelope, parseTaskEnvelope, ProcessState, TaskData, TaskProcessQueue, TaskWakeWrite, Watermark, ownerTid, watermarkFromPath;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.protocol : TaskReloadReason, ErrorMessage, FileRevertPreview, FileRevertSkips, HistoryOperationMechanism, TaskCreatedMessage, TaskStatus, UndoPreviewMessage, UndoResultMessage, ErrorOperation, UndoCountUnit, WsMessage, WsRequestType;
import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, ContentBlock, extractContentText, TaskDiagnosticSeverity,
	TranslatedEvent, translatedEventAs;
import cydo.foundation.text.jsonl : jsonlRows, readCompleteJsonl;
version (unittest) import cydo.workflow.history.pipeline : assertHistoryScanCandidatesMatchParse;
import cydo.workflow.history.jsonl_edit : replaceClaudeQueueMessageContent, replaceUserMessageContent;
import cydo.domain.tasks.history_operations : HistoryOperation, NativeSessionState;
import cydo.workflow.history.operations : HistoryBoundaryEvent, allowsFileRevert, allowsOperation, operationMechanism,
	selectHistoryOperations;
import cydo.workflow.history.jsonl_store : countedHistoryRowsAfter, historyRowAt,
	AmbiguousClaudePromptUuid, editClaudeJsonlMessage, editJsonlMessage, forkTask, HistoryForkDestination, HistorySnapshot, HistorySnapshotBoundary, spliceJsonlByLine,
	truncateJsonl;
import cydo.agent.contract : HistoryAccess, TaskHistoryResolution, TaskHistoryResolutionKind;
import cydo.workflow.sessions.task_runner : CodexForkSourceOperation, GitMetadataSource, HistoryOwner, LaunchGitProbes, NativeHistorySourceOperation,
	HistoryOperationLaunchContext, HistorySourceLaunch, NativeHistorySource, TaskAction, TaskRefusal, TaskActionDecision, TaskSessionLaunch, undoRequiresHistoryChild;
import cydo.runtime.launch.types : LaunchLease, ProcessLaunch;
import cydo.runtime.config : AgentDriver;

import cydo.workflow.sessions.capabilities : taskCapabilities;

package(cydo):

alias MutationReply = void delegate(Data);

package(cydo) struct MutationReplySocket
{
	MutationReply reply;
	ErrorOperation operation;
	string correlationId;
	void delegate() onReply;

	static MutationReplySocket forUndo(MutationReply reply, WsMessage request)
	{
		return MutationReplySocket(reply,
			request.dry_run ? ErrorOperation.undo_preview
				: request.correlation_id is null ? ErrorOperation.none : ErrorOperation.undo,
			request.correlation_id);
	}

	MutationReplySocket leased(void delegate() release)
	{
		auto socket = this;
		socket.onReply = release;
		return socket;
	}

	void send(Data data)
	{
		if (onReply !is null)
			onReply();
		reply(data);
	}

	void sendUndoResult(int tid, string output, Nullable!FileRevertSkips skipped = Nullable!FileRevertSkips.init)
	{
		send(Data(toJson(UndoResultMessage("undo_result", tid, output, correlationId, skipped)).representation));
	}

	void sendError(int tid, string message)
	{
		send(Data(toJson(ErrorMessage("error", message, tid, operation, correlationId)).representation));
	}
}


struct TaskMutationServiceHost
{
	string delegate(const TaskData* source) taskCreationRefusal;
	TaskActionDecision delegate(int tid, TaskAction action) admitTaskAction;
	void delegate(MutationReplySocket, int tid, const ref TaskActionDecision) reportTaskRefusal;
	TaskData* delegate(int tid) getTask;
	void delegate(int tid, TaskData td) putTask;

	TaskAgent delegate(const TaskData*) historySourceAgent;
	void delegate(int, string, string,
		TaskDiagnosticSeverity severity = TaskDiagnosticSeverity.error) appendTaskDiagnostic;
	AgentSession delegate(int tid) sessionForTask;
	AgentSession delegate(int tid) writableSession;
	HistoryOwner delegate(int tid) historyOwner;
	AgentSession delegate(ref TaskData task) resourceSessionForTask;
	void delegate() delegate(int tid) beginHistoryOperation;
	Promise!LaunchGitProbes delegate(int tid) probeLaunchGitMetadata;

	const(TaskTypeDef)* delegate(string projectPath, string taskTypeName) taskTypeForProject;
	Promise!ProcessState delegate(ProcessState) delegate(int tid) makeProcessQueueSF;
	Promise!void delegate(int tid, void delegate() granted, EndMode mode) requestTaskDead;
	Promise!void delegate(int tid, Promise!void delegate() granted, EndMode mode) holdTaskDead;
	Promise!void delegate(int tid, void delegate() granted) waitForTaskExit;
	Promise!void delegate(int tid, TaskWakeWrite write) wakeSession;

	Persistence* delegate() persistence;
	void delegate(int tid) deleteTask;
	void delegate(int tid, string agentSessionId) setAgentSessionId;
	void delegate(int tid, int childTid, string oldSid, string newSid, ref bool committed) rebindUndoneSession;
	void delegate(int tid, string relationType) setRelationType;
	void delegate(int tid, string title) setTitle;
	void delegate(int tid, TaskStatus expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTask;
	void delegate(int tid, TaskStatus[] expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTaskFrom;

	string delegate(string translated, int tid) normalizeHistoryUserMessage;
	Promise!(OwnedJSONFragment[]) delegate(int tid, HistoryAccess access, AgentSession owner) loadOpencodeUndoRecords;
	void delegate(int tid) ensureHistoryLoaded;
	void delegate(int tid, void delegate() ready, void delegate(string) fail) whenHistoryLoaded;
	ubyte delegate(int tid) servedHistoryMode;
	TaskHistoryResolution delegate(int tid) resolveTaskHistory;
	void delegate(int tid, const ref TaskHistoryResolution resolution)
		reportUnavailableHistory;
	ProcessLaunch delegate(int tid, const ref HistoryAccess access)
		requireLiveHistoryLaunch;
	NativeHistorySource delegate(int tid, const ref HistoryAccess access,
		HistoryOperationLaunchContext destination, GitMetadataSource gitMetadata) captureNativeHistorySource;
	NativeHistorySourceOperation delegate(int tid, const ref HistoryAccess source,
		NativeHistorySource captured, string driverName, bool matchesDriver,
		NativeHistorySourceOperation function(ProcessLaunch) create,
		void delegate(NativeHistorySourceOperation, TaskSessionLaunch) attach)
		openNativeHistorySourceOperation;
	CodexForkSourceOperation delegate(int tid, const ref HistoryAccess access,
		NativeHistorySource context) openCodexForkSourceOperation;
	NativeSessionState delegate(int tid) nativeSessionState;
	void delegate(int tid) historyOperationsChanged;
	HistorySnapshot delegate(int tid, HistoryAccess access) readHistorySnapshot;
	HistorySnapshot delegate(int tid, HistoryAccess access, string bytes) validateHistorySnapshot;
	void delegate(int tid, string prefix) attachClaudeRewindPrefix;
	HistoryForkDestination delegate(int sourceTid, const ref HistoryAccess, const ref HistoryOperationLaunchContext) prepareHistoryForkDestination;
	void delegate(int tid, const ref HistoryAccess source, ref HistoryOperationLaunchContext destination, bool child, GitMetadataSource gitMetadata) captureHistoryOperationLaunch;
	TaskSessionLaunch delegate(int tid, HistoryOperationLaunchContext destination) prepareHistoryOperationLaunch;
	void delegate(int tid) invalidateJsonlLineage;
	void delegate(int tid, Watermark wm, TaskReloadReason reason, string undoAnchor) resetSubmissionLineage;
	void delegate(int tid) stopJsonlWatch;

	void delegate(int tid, TaskReloadReason reason, string undoAnchor) emitTaskReload;
	void delegate(int tid, string undoAnchor) reloadResourceHistory;
	void delegate(int tid) invalidateTaskReload;
	void delegate(TaskCreatedMessage message) broadcastTaskCreated;
	void delegate(int fromTid, int toTid) broadcastFocusHint;
}

version (unittest) void rejectBusyCodexRevertForTest(TaskData* task)
{
	string reply;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int tid) => task,
		historyOperationsChanged: (int tid) {},
		emitTaskReload: (int tid, TaskReloadReason reason, string undoAnchor) {},
		invalidateTaskReload: (int tid) {},
	));
	auto socket = MutationReplySocket((Data data) { reply = cast(string) data.toGC(); });
	auto revert = service.new CodexRevert(socket, task.tid, "anchor");
	revert.markDispatchedAfterStopForTest();
	revert.settle(new Exception("revert rejected"));
	assert(jsonParse!ErrorMessage(reply).message == "Undo failed: revert rejected");
	assert(task.applyCodexUndoStopStatus is null);
}

private final class FallbackUndoTransaction
{
	private bool finalized_;
	private void delegate(bool succeeded) finalize_;

	this(void delegate(bool succeeded) finalize)
	{
		finalize_ = finalize;
	}

	bool finalize(bool succeeded = true)
	{
		if (finalized_)
			return false;
		finalized_ = true;
		finalize_(succeeded);
		return true;
	}

	void fail(void delegate() report)
	{
		if (finalize(false))
			report();
	}
}

unittest
{
	string[] calls;
	auto transaction = new FallbackUndoTransaction((bool succeeded) {
		assert(succeeded);
		calls ~= "reset";
		calls ~= "reload";
	});
	transaction.finalize();
	transaction.finalize();
	transaction.fail(() { calls ~= "error"; });
	assert(calls == ["reset", "reload"]);

	string[] rejectionCalls;
	auto rejected = new FallbackUndoTransaction((bool succeeded) {
		assert(!succeeded);
		rejectionCalls ~= "reset";
		rejectionCalls ~= "reload";
	});
	rejected.fail(() { rejectionCalls ~= "dead-rejected"; });
	assert(rejectionCalls == ["reset", "reload", "dead-rejected"]);

	string[] rewindCalls;
	auto rewindFailed = new FallbackUndoTransaction((bool succeeded) {
		assert(!succeeded);
		rewindCalls ~= "reset";
		rewindCalls ~= "reload";
	});
	rewindFailed.fail(() { rewindCalls ~= "rewind-failed"; });
	assert(rewindCalls == ["reset", "reload", "rewind-failed"]);
}

version (unittest) package(cydo) TaskMutationService makeTestTaskMutationService(TaskMutationServiceHost host)
{
	if (host.normalizeHistoryUserMessage is null)
		host.normalizeHistoryUserMessage = (string translated, int) => translated;
	if (host.invalidateTaskReload is null)
		host.invalidateTaskReload = (int tid) {};
	if (host.taskCreationRefusal is null)
		host.taskCreationRefusal = (const TaskData*) => null;
	if (host.probeLaunchGitMetadata is null)
		host.probeLaunchGitMetadata = (int) => resolve(LaunchGitProbes.init);
	if (host.captureHistoryOperationLaunch is null)
		host.captureHistoryOperationLaunch = (int, const ref HistoryAccess, ref HistoryOperationLaunchContext, bool, GitMetadataSource) {};
	if (host.admitTaskAction is null)
		host.admitTaskAction = (int tid, TaskAction action) {
			import cydo.workflow.history.operations : supportsMessageEditing, supportsRawEventEditing;

			auto task = host.getTask(tid);
			auto history = host.resolveTaskHistory(tid);
			auto agent = history.kind == TaskHistoryResolutionKind.access ? history.requireAccess().agent : null;
			auto decision = TaskActionDecision(action, agent: agent, launchTid: tid);
			if (history.kind == TaskHistoryResolutionKind.access)
			{
				decision.sourceProfile = history.requireAccess().profile;
				decision.destination.history.profile = decision.sourceProfile;
			}
			if (host.historySourceAgent !is null)
			{
				decision.agentName = host.historySourceAgent(task).name;
				if (decision.agentName.unavailable.length)
				{
					decision.refusal = TaskRefusal(TaskRefusal.Kind.unavailableAgent,
						decision.agentName.unavailable, decision.agentName.state);
					return decision;
				}
			}
			auto session = host.writableSession is null ? null : host.writableSession(tid);
			decision.inPlace = action == TaskAction.undo && !undoRequiresHistoryChild(*task, session);
			decision.fileRevert = taskCapabilities(*task, agent).file_revert == ActionState.available;
			if (action == TaskAction.edit_message && (agent is null || !supportsMessageEditing(agent)))
				decision.refusal = TaskRefusal(TaskRefusal.Kind.unsupported, "Editing messages is not supported for this agent");
			if (action == TaskAction.edit_raw_event && (agent is null || !supportsRawEventEditing(agent)))
				decision.refusal = TaskRefusal(TaskRefusal.Kind.unsupported, "Editing events is not supported for this agent");
			return decision;
		};
	if (host.reportTaskRefusal is null)
		host.reportTaskRefusal = (MutationReplySocket reply, int tid, const ref TaskActionDecision decision) {
			auto refusal = decision.refusal.get;
			reply.sendError(tid, refusal.reason);
			if (refusal.kind == TaskRefusal.Kind.unavailableAgent && host.appendTaskDiagnostic !is null)
				host.appendTaskDiagnostic(tid, decision.action == TaskAction.fork ? "Fork failed" : "Undo failed",
					refusal.reason);
		};
	if (host.historyOperationsChanged is null)
		host.historyOperationsChanged = (int) {};
	if (host.beginHistoryOperation is null)
	{
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: host.getTask, catalogChanged: (int) {}));
		host.beginHistoryOperation = &runner.beginHistoryOperation;
	}
	return new TaskMutationService(host);
}

private struct UndoRequest
{
	string anchor, expected_scope;
	bool dry_run, revert_conversation, revert_files;

	this(const WsMessage json)
	{
		anchor = json.anchor;
		expected_scope = json.expected_scope;
		dry_run = json.dry_run;
		revert_conversation = json.revert_conversation;
		revert_files = json.revert_files;
	}
}

static assert(isOwnedJson!UndoRequest);

class TaskMutationService
{
private:
	TaskMutationServiceHost host_;

public:
	this(TaskMutationServiceHost host)
	{
		host_ = host;
	}

	void handleForkTaskMsg(MutationReply reply, WsMessage json)
	{
		auto tid = json.tid;
		auto td = host_.getTask(tid);
		if (tid < 0 || td is null)
			return;

		if (!td.resource.isVirtual && td.agentSessionId.length == 0)
		{
			reply(Data(toJson(ErrorMessage("error", "Task has no agent session ID", tid)).representation));
			return;
		}

		HistoryAccess source;
		if (!requireHistoryAccess(MutationReplySocket(reply), tid,
			"Fork failed: task history file not found", source))
			return;
		auto ta = source.agent;
		if (auto mutation = source.agent.driver in nativeHistoryMutations)
		{
			forkNativeHistory(MutationReplySocket(reply), tid, json.anchor, source, mutation);
			return;
		}
		import cydo.workflow.history.jsonl_store : ForkResult;

		auto ws = MutationReplySocket(reply);
		auto decision = host_.admitTaskAction(tid, TaskAction.fork);
		if (!decision.admitted)
			return host_.reportTaskRefusal(ws, tid, decision);

		ForkResult result;
		auto sourceAgentName = decision.agentName.configured;
		auto launchTid = decision.launchTid;
		auto launchTask = host_.getTask(launchTid);
		try
		{
			HistorySnapshotBoundary entry;
			auto snapshot = host_.readHistorySnapshot(tid, source);
			if (!snapshot.find(json.anchor, entry))
			{
				reply(Data(toJson(ErrorMessage("error",
					"Fork failed: message UUID not found in task history", tid)).representation));
				return;
			}
			auto operations = selectHistoryOperations(ta.driver,
				host_.nativeSessionState(tid), 0);
			if (!allowsOperation(entry.boundary, entry.opensConversation, operations, HistoryOperation.fork))
			{
				reply(Data(toJson(ErrorMessage("error",
					"Fork failed: message UUID not found in task history", tid)).representation));
				return;
			}
			assert(operationMechanism(entry.boundary, entry.opensConversation, operations,
				HistoryOperation.fork) == HistoryOperationMechanism.jsonl,
				"A file-backed history forks by its file");

			auto destination = host_.prepareHistoryForkDestination(launchTid, source, decision.destination);
			result = forkTask(*host_.persistence(), tid, source, snapshot.content, entry.lastLine,
				launchTask.projectPath, launchTask.workspace, td.title, destination,
				&ta.rewriteSessionId, &ta.historyLinesDependentOn, launchTask.description, launchTask.taskType,
				sourceAgentName, launchTid);
		}
		catch (TaskAgentUnavailable error)
		{
			reply(Data(toJson(ErrorMessage("error", "Fork failed: " ~ error.msg, tid)).representation));
			return;
		}
		catch (ClaudeHistoryError error)
		{
			reply(Data(toJson(ErrorMessage("error", "Fork failed: " ~ error.msg, tid)).representation));
			return;
		}
		if (result.tid < 0)
		{
			reply(Data(toJson(ErrorMessage("error",
				"Fork failed: message UUID not found in task history", tid)).representation));
			return;
		}

		import std.datetime : Clock;

		if (launchTask.worktreeTid > 0)
			host_.persistence().setWorktreeTid(result.tid, launchTask.worktreeTid);
		auto newTd = TaskData(result.tid, launchTask.workspace, launchTask.projectPath, true);
		newTd.title = td.title.length > 0 ? td.title ~ " (fork)" : "(fork)";
		newTd.agentSessionId = result.agentSessionId;
		newTd.parentTid = tid;
		newTd.relationType = "fork";
		newTd.status = TaskStatus.completed;
		newTd.agentName = sourceAgentName;
		newTd.description = launchTask.description;
		newTd.firstSubmissionAccepted = true;
		newTd.taskType = launchTask.taskType;
		newTd.overrides = launchTask.overrides;
		newTd.worktreeTid = launchTask.worktreeTid;
		newTd.createdAt = Clock.currStdTime;
		newTd.lastActive = newTd.createdAt;
		host_.putTask(result.tid, move(newTd));
		auto child = host_.getTask(result.tid);
		assert(child !is null, "Fork child task must exist after insertion");
		child.installProcessQueue(new TaskProcessQueue(
			host_.makeProcessQueueSF(result.tid),
			ProcessState.Dead,
		));
		child.history.reset(watermarkFromPath(result.destinationPath));

		host_.broadcastTaskCreated(TaskCreatedMessage("task_created", result.tid,
			launchTask.workspace, launchTask.projectPath, tid, "fork"));
		host_.broadcastFocusHint(tid, result.tid);
		child.catalogPending = false;
	}

	private alias undoScopeChanged = opencodeUndoScopeChanged;

	private static string undoScope(int count, scope const(char[])[] identities)
	{
		import std.digest : LetterCase, toHexString;
		import std.digest.sha : SHA256;
		import std.format : format;
		import std.string : representation;

		SHA256 hash;
		hash.start();
		foreach (identity; identities)
		{
			hash.put(identity.representation);
			hash.put("\n".representation);
		}
		return format("%d %s", count, toHexString!(LetterCase.lower)(hash.finish()));
	}

	private static string historyUndoScope(const ref HistorySnapshot snapshot,
		const ref HistorySnapshotBoundary entry, Agent agent, out int count)
	{
		// Count the JSONL rows the undo removes. A single API-message span can
		// cover several rows, so the tracker also publishes counted appends.
		auto rows = countedHistoryRowsAfter(snapshot.content, entry.firstLine,
			&agent.isForkableLine, snapshot.ineligible);
		count = 1 + cast(int) rows.length;
		return undoScope(count, historyRowAt(snapshot.content, entry.firstLine) ~ rows);
	}

	static void rejectUndoTask(MutationReply reply, WsMessage request, string message)
	{
		MutationReplySocket.forUndo(reply, request)
			.sendError(request.tid, message);
	}

	private struct JsonlUndoPlan
	{
		string refusal;
		HistorySnapshotBoundary entry;
		HistoryOperationMechanism mechanism;
		ClaudeAppendUndo appendUndo;
		int backupLine;
		bool canRevertFiles;
	}

	static assert(isOwnedJson!JsonlUndoPlan);

	private static JsonlUndoPlan planJsonlUndo(const HistorySnapshot snapshot, string anchor,
		Agent agent, NativeSessionState state, bool revertFiles, bool fileRevertCapability)
	{
		JsonlUndoPlan plan;
		if (!snapshot.find(anchor, plan.entry))
			return JsonlUndoPlan(refusal: "UUID not found in task history");

		auto boundary = plan.entry.boundary;
		auto opens = plan.entry.opensConversation;
		auto operations = selectHistoryOperations(agent.driver, state, 0);
		if (!allowsOperation(boundary, opens, operations, HistoryOperation.undo))
		{
			plan.refusal = opens
				? "Undoing the first message needs its agent session running and idle"
				: "UUID not found in task history";
			return plan;
		}

		plan.mechanism = operationMechanism(boundary, opens, operations, HistoryOperation.undo);
		if (plan.mechanism == HistoryOperationMechanism.copilot_native)
			return JsonlUndoPlan(refusal: "Copilot history is served by the SDK");
		plan.canRevertFiles = fileRevertCapability && allowsFileRevert(boundary);
		if (revertFiles && !plan.canRevertFiles)
		{
			plan.refusal = "File revert is unavailable for this history boundary";
			return plan;
		}

		if (plan.mechanism == HistoryOperationMechanism.jsonl)
		{
			if (agent.driver == AgentDriver.claude && !snapshot.hasPartialTail)
				plan.appendUndo = classifyClaudeUndo(snapshot.content, plan.entry.firstLine,
					boundary.kind);
			if (agent.driver == AgentDriver.claude && opens && !plan.appendUndo.append)
			{
				plan.refusal = "Undoing this first message requires a running, idle Claude session";
				return plan;
			}
			if (!plan.appendUndo.append)
				plan.backupLine = snapshot.completeRowCount;
		}
		return plan;
	}

	void handleUndoTaskMsg(MutationReply reply, WsMessage json)
	{
		auto ws = MutationReplySocket.forUndo(reply, json);
		auto tid = json.tid;
		auto td = host_.getTask(tid);
		if (tid < 0 || td is null)
		{
			ws.sendError(tid, "Task not found");
			return;
		}

		if (!json.dry_run && td.status == TaskStatus.sleeping)
		{
			ws.sendError(tid, "Wake or end the wait before undoing");
			return;
		}
		if (!td.resource.isVirtual && td.agentSessionId.length == 0)
		{
			ws.sendError(tid, "Task has no agent session ID");
			return;
		}
		if (!json.dry_run && td.historyOperations > 0)
		{
			ws.sendError(tid, "Fork or undo is in progress");
			return;
		}
		if (!json.dry_run && (td.nativeUndoState == NativeUndoState.backingUp
			|| td.nativeUndoState == NativeUndoState.inFlight))
		{
			ws.sendError(tid, "Native undo is already in progress");
			return;
		}

		try
		{
			HistoryAccess access;
			if (!requireHistoryAccess(ws, tid, "UUID not found in task history", access))
				return;
			if (auto mutation = access.agent.driver in nativeHistoryMutations)
			{
				undoNativeHistory(ws, tid, UndoRequest(json), access, mutation);
				return;
			}
			if (!json.dry_run)
				ws = ws.leased(host_.beginHistoryOperation(tid));
			undoJsonl(ws, tid, UndoRequest(json), access);
		}
		catch (Exception error)
		{
			ws.sendError(tid, "Undo failed: " ~ error.msg);
		}
	}

	private void undoJsonl(MutationReplySocket ws, int tid, UndoRequest json, HistoryAccess access)
	{
		auto td = host_.getTask(tid);
		auto ta = access.agent;

		auto decision = host_.admitTaskAction(tid, TaskAction.undo);
		if (!decision.admitted)
			return host_.reportTaskRefusal(ws, tid, decision);
		auto snapshot = host_.readHistorySnapshot(tid, access);
		auto plan = planJsonlUndo(snapshot, json.anchor, ta, host_.nativeSessionState(tid),
			json.revert_files, decision.fileRevert);
		if (plan.refusal.length)
		{
			ws.sendError(tid, plan.refusal);
			return;
		}
		auto entry = plan.entry;
		auto boundary = entry.boundary;
		if (plan.mechanism == HistoryOperationMechanism.claude_native
			&& json.revert_conversation && snapshot.lastUserAnchorAmbiguous)
		{
			ws.sendError(tid, "Native undo is unavailable because the latest Claude prompt UUID is ambiguous");
			return;
		}
		auto destination = decision.destination;
		auto canRevertFiles = plan.canRevertFiles;
		int count;
		auto undoScope = historyUndoScope(snapshot, entry, ta, count);
		// A running Claude or Copilot turn can write more of its already counted
		// response while the process stops. Undo also removes that continuation.
		if (!json.dry_run && json.expected_scope != undoScope)
		{
			ws.sendError(tid, undoScopeChanged);
			return;
		}
		if (json.dry_run)
		{
			auto message = UndoPreviewMessage("undo_preview", tid, ws.correlationId,
				count, UndoCountUnit.history_entries, canRevertFiles, undoScope);
			auto claudeSession = cast(ClaudeCodeSession) host_.sessionForTask(tid);
			if (canRevertFiles && claudeSession !is null && claudeSession.alive)
			{
				claudeSession.previewFileRewind(boundary.checkpoint_uuid)
					.then((Nullable!FileRevertPreview preview) {
						message.can_revert_files = !preview.isNull && preview.get.changesFiles();
						if (!preview.isNull && (message.can_revert_files || preview.get.failed_backup_files > 0))
							message.file_changes = preview;
						ws.send(Data(toJson(message).representation));
					}, (Exception e) {
						ws.sendError(tid, "File revert preview failed: " ~ e.msg);
					}).ignoreResult();
				return;
			}
			ws.send(Data(toJson(message).representation));
			return;
		}


		if (plan.mechanism == HistoryOperationMechanism.claude_native)
		{
			if (td.nativeUndoState == NativeUndoState.unverified)
			{
				ws.sendError(tid, "Claude may already have changed history; native undo is blocked in this running CyDo process");
				return;
			}
			auto claudeSession = cast(ClaudeCodeSession) host_.writableSession(tid);
			assert(claudeSession !is null,
				"Claude-native undo policy requires a live Claude session");
			executeClaudeNativeUndo(ws, tid, json, boundary, access, snapshot, claudeSession);
			return;
		}

		final switch (host_.historyOwner(tid))
		{
			case HistoryOwner.none:
				void reportFailure(Exception error) { ws.sendError(tid, "Undo failed: " ~ error.msg); }
				host_.holdTaskDead(tid, () =>
					undoJsonlWhenDead(ws, tid, json, boundary, access, ProcessLaunch.init, destination,
						(string reason) => ws.sendError(tid, reason), &reportFailure), EndMode.cancelTurn)
					.except(&reportFailure).ignoreResult();
				break;
			case HistoryOwner.unbound:
				fallbackUndoAfterStop(ws, tid, json, boundary, access,
					ProcessLaunch.init, destination);
				break;
			case HistoryOwner.bound:
				fallbackUndoAfterStop(ws, tid, json, boundary, access,
					host_.requireLiveHistoryLaunch(tid, access), destination);
				break;
		}
	}

	void handleEditMessage(MutationReply reply, WsMessage json)
	{
		import std.algorithm : startsWith;

		enforce(json.anchor.length, "Edit message requires an anchor");
		auto newContent = json.content.json !is null ? jsonParse!string(json.content.json) : "";
		auto tid = json.tid;
		auto td = host_.getTask(tid);
		if (tid < 0 || td is null)
			return;
		if (td.status == TaskStatus.sleeping)
		{
			reply(Data(toJson(ErrorMessage("error", "Wake or end the wait before editing", tid)).representation));
			return;
		}
		if (td.agentSessionId.length == 0)
		{
			reply(Data(toJson(ErrorMessage("error", "Task has no agent session ID", tid)).representation));
			return;
		}
		if (td.historyOperations > 0)
			return MutationReplySocket(reply).sendError(tid, "Fork or undo is in progress");
		if (host_.historyOwner(tid) != HistoryOwner.none)
		{
			reply(Data(toJson(ErrorMessage("error", "Stop the session before editing messages", tid)).representation));
			return;
		}

		auto decision = host_.admitTaskAction(tid, TaskAction.edit_message);
		if (!decision.admitted)
			return host_.reportTaskRefusal(MutationReplySocket(reply), tid, decision);

		HistoryAccess access;
		if (!requireHistoryAccess(MutationReplySocket(reply), tid,
			"Message UUID not found in history", access))
			return;
		auto ta = access.agent;
		auto jsonlPath = access.path;
		auto targetUuid = json.anchor;
		string fallbackUuid;
		if (targetUuid.startsWith("enqueue-"))
		{
			host_.ensureHistoryLoaded(tid);
			fallbackUuid = td.visibleTurnAnchors.checkpointUuidForAnchor(targetUuid);
		}

		bool edited;
		if (ta.driver == AgentDriver.claude && targetUuid.startsWith("enqueue-"))
		{
			import std.file : exists, write;
			if (jsonlPath.length > 0 && exists(jsonlPath))
			{
				string tail;
				auto prefix = readCompleteJsonl(jsonlPath, tail);
				string rewritten;
				try
				{
					rewritten = replaceClaudeQueueMessageContent(prefix, targetUuid, newContent,
						ta.inactiveHistoryLines(prefix, access.path), access.path);
				}
				catch (ClaudeHistoryError error)
				{
					reply(Data(toJson(ErrorMessage("error", error.msg, tid)).representation));
					return;
				}
				if (rewritten.length > 0)
				{
					write(jsonlPath, rewritten ~ tail);
					edited = true;
				}
			}
		}
		try
		{
			if (ta.driver == AgentDriver.claude)
			{
				if (!targetUuid.startsWith("enqueue-"))
					edited = editClaudeJsonlMessage(jsonlPath, ta, targetUuid, newContent);
				if (!edited && fallbackUuid.length > 0)
					edited = editClaudeJsonlMessage(jsonlPath, ta, fallbackUuid, newContent);
			}
			else
				edited = editJsonlMessage(jsonlPath, targetUuid, &ta.historyRecordIdMatchesLine,
					line => replaceUserMessageContent(line, newContent));
		}
		catch (AmbiguousClaudePromptUuid error)
		{
			reply(Data(toJson(ErrorMessage("error", error.msg, tid)).representation));
			return;
		}
		if (!edited)
		{
			reply(Data(toJson(ErrorMessage("error", "Message UUID not found in history", tid)).representation));
			return;
		}

		host_.invalidateJsonlLineage(tid);
		td.history.reset(watermarkFromPath(jsonlPath));
		host_.emitTaskReload(tid, TaskReloadReason.edit, null);
	}

	void handleEditRawEvent(MutationReply reply, WsMessage json)
	{
		auto seq = json.seq;
		enforce(seq >= 0, "Invalid seq number");
		auto newContent = json.content.json !is null ? jsonParse!string(json.content.json) : "";
		auto tid = json.tid;
		auto td = host_.getTask(tid);
		if (tid < 0 || td is null)
			return;
		if (td.status == TaskStatus.sleeping)
		{
			reply(Data(toJson(ErrorMessage("error", "Wake or end the wait before editing", tid)).representation));
			return;
		}
		if (td.agentSessionId.length == 0)
		{
			reply(Data(toJson(ErrorMessage("error", "Task has no agent session ID", tid)).representation));
			return;
		}
		if (td.historyOperations > 0)
			return MutationReplySocket(reply).sendError(tid, "Fork or undo is in progress");
		if (host_.historyOwner(tid) != HistoryOwner.none)
		{
			reply(Data(toJson(ErrorMessage("error", "Stop the session before editing events", tid)).representation));
			return;
		}

		auto decision = host_.admitTaskAction(tid, TaskAction.edit_raw_event);
		if (!decision.admitted)
			return host_.reportTaskRefusal(MutationReplySocket(reply), tid, decision);

		HistoryAccess access;
		if (!requireHistoryAccess(MutationReplySocket(reply), tid,
			"Raw event not found in JSONL file", access))
			return;
		host_.ensureHistoryLoaded(tid);
		auto raw = seq < td.history.length ? td.history.rawAt(seq) : null;
		if (raw is null)
		{
			reply(Data(toJson(ErrorMessage("error", "Seq out of range or no raw source", tid)).representation));
			return;
		}

		auto sourceLine = td.history.sourceLineAt(seq);
		if (sourceLine == noSourceLine)
		{
			reply(Data(toJson(ErrorMessage("error", "Raw event not found in JSONL file", tid)).representation));
			return;
		}

		auto ta = access.agent;
		auto jsonlPath = access.path;

		string[] compactLines;
		try
		{
			compactLines = compactEditableRawEvent(newContent,
				ta.driver == AgentDriver.claude ? raw : null);
		}
		catch (Exception e)
		{
			reply(Data(toJson(ErrorMessage("error", e.msg, tid)).representation));
			return;
		}

		auto edited = spliceJsonlByLine(jsonlPath, sourceLine, compactLines, ta.driver == AgentDriver.claude);
		if (!edited)
		{
			reply(Data(toJson(ErrorMessage("error", "Raw event not found in JSONL file", tid)).representation));
			return;
		}

		host_.invalidateJsonlLineage(tid);
		td.history.reset(watermarkFromPath(jsonlPath));
		host_.emitTaskReload(tid, TaskReloadReason.edit, null);
	}

private:
	bool requireHistoryAccess(MutationReplySocket ws, int tid, string failure,
		out HistoryAccess access)
	{
		auto resolution = host_.resolveTaskHistory(tid);
		if (resolution.kind == TaskHistoryResolutionKind.access)
		{
			access = resolution.requireAccess();
			return true;
		}
		ws.sendError(tid, failure);
		if (resolution.kind == TaskHistoryResolutionKind.unavailable)
			host_.reportUnavailableHistory(tid, resolution);
		return false;
	}

	private TaskAgent requireSourceAgent(const TaskData* task, string subject)
	{
		auto selected = host_.historySourceAgent(task);
		try
			selected.name.require();
		catch (TaskAgentUnavailable e)
		{
			reportUnavailableSourceAgent(task.tid, subject, e.msg);
			throw e;
		}
		return selected;
	}

	private void reportUnavailableSourceAgent(int tid, string subject, string reason)
	{
		warningf("Task %d: %s: %s", tid, subject, reason);
		host_.appendTaskDiagnostic(tid, subject, reason);
	}

	private struct NativeHistoryOwner
	{
		Promise!void delegate(void delegate(AgentSession) ready, void delegate(Exception) failed) whenReady;
		void delegate() close;
		Promise!void closeSettled;
		NativeHistorySourceOperation source;
	}

	private static final class CopilotHistorySourceOperation : NativeHistorySourceOperation
	{
		CopilotSession owner;
		Promise!void exited;

		this(ProcessLaunch launch)
		{
			super(launch, "Copilot");
			exited = new Promise!void;
		}

		void attachOwner(CopilotSession session)
		{
			import std.conv : to;
			owner = session;
			owner.onHistoryOwnerClosing(&notifyClosing);
			owner.onHistoryOwnerExit((int status) {
				release();
				if (status == 0)
					exited.fulfill();
				else
					exited.reject(new Exception("Copilot history owner exited with status "
						~ status.to!string));
			});
		}

		@property override bool acceptsClose() const
		{
			return !released_ && (owner is null || owner.historyOwnerAcceptsClose);
		}

		override void closeStdin(EndMode mode = EndMode.finishTurn)
		{
			if (released_)
				return;
			if (owner is null)
				release();
			else
				owner.closeHistoryOwner(mode);
		}
	}

	private static final class OpencodeHistorySourceOperation : NativeHistorySourceOperation
	{
		OpencodeSession owner;

		this(ProcessLaunch launch) { super(launch, "OpenCode"); }

		void attachOwner(OpencodeSession session)
		{
			owner = session;
			owner.onEnding = (EndingCause, string) { notifyClosing(); };
			owner.onExit = (int) { release(); };
		}

		@property override bool acceptsClose() const { return !released_; }

		override void closeStdin(EndMode mode = EndMode.finishTurn)
		{
			if (released_)
				return;
			if (owner is null)
				release();
			else
				owner.end(mode);
		}
	}

	private struct NativeFileRevertPlan
	{
		bool available;
		string refusal;
		string[] files;
	}

	private struct NativeHistoryMutation
	{
		HistoryOperationMechanism mechanism;
		string ownerName;
		string sessionNoun;
		UndoCountUnit previewUnit;
		NativeHistoryMutationSession function(AgentSession) ownerSession;
		NativeHistoryOwner function(TaskMutationService, int, const ref HistoryAccess, NativeHistorySource) openOwner;
		Promise!void function(AgentSession) whenReady;
		void function(Agent, AgentSession, int, string, HistoryBoundary, ProcessLaunch, SessionConfig,
			void delegate(string) completed, void delegate(string) failed) fork;
		string function(ref HistoryStore, size_t, AgentSession, out int, out bool) undoScope;
		Promise!void function(AgentSession, HistoryBoundary, bool, string, void delegate()) undo;
		void function(Agent, string, HistoryBoundary, ProcessLaunch,
			void delegate(string), void delegate(string)) coldFork;
		bool stopsBeforeBackup;
		bool wakesAfterStoppedUndo;
		bool backsUpEveryUndo;
		NativeFileRevertPlan function(ref HistoryStore, size_t, HistoryBoundary) filePlan;
		bool filesRequireConversation;
		bool rebindsSource;
	}

	private static immutable NativeHistoryMutation[AgentDriver] nativeHistoryMutations = [
		AgentDriver.codex: NativeHistoryMutation(
			HistoryOperationMechanism.codex_native, "Codex", "thread", UndoCountUnit.codex_turns,
			(AgentSession owner) => cast(CodexSession) owner,
			&openCodexHistoryOwner,
			(AgentSession owner) => (cast(CodexSession) owner).whenRouteReady(),
			(Agent agent, AgentSession owner, int childTid, string sessionId,
				HistoryBoundary boundary, ProcessLaunch launch, SessionConfig config,
				void delegate(string) completed, void delegate(string) failed)
				=> (cast(CodexAgent) agent).forkHistory(owner, childTid, sessionId, boundary, launch,
					config, completed, failed),
			&codexUndoScope,
			(AgentSession owner, HistoryBoundary boundary, bool revertFiles, string confirmedCut, void delegate() dispatched) {
				assert(!revertFiles && !confirmedCut.length);
				return (cast(CodexSession) owner).revertThread(codexTurnId(boundary), dispatched);
			},
		),
		AgentDriver.copilot: NativeHistoryMutation(
			HistoryOperationMechanism.copilot_native, "Copilot", "session", UndoCountUnit.history_entries,
			(AgentSession owner) => cast(CopilotSession) owner,
			&openCopilotHistoryOwner,
			(AgentSession owner) => (cast(CopilotSession) owner).whenHistoryReady(),
			(Agent agent, AgentSession owner, int childTid, string sessionId,
				HistoryBoundary boundary, ProcessLaunch launch, SessionConfig config,
				void delegate(string) completed, void delegate(string) failed) {
				(cast(CopilotSession) owner).forkHistory(sessionId, boundary)
					.then(completed, (Exception error) { failed(error.msg); }).ignoreResult();
			},
			&copilotUndoScope,
			(AgentSession owner, HistoryBoundary boundary, bool revertFiles, string confirmedCut, void delegate() dispatched) {
				assert(!revertFiles && !confirmedCut.length);
				return (cast(CopilotSession) owner).truncateHistory(boundary, dispatched);
			},
			(Agent agent, string sessionId, HistoryBoundary boundary, ProcessLaunch launch,
				void delegate(string) completed, void delegate(string) failed) {
				(cast(CopilotAgent) agent).coldForkHistory(sessionId, boundary, launch)
					.then(completed, (Exception error) { failed(error.msg); }).ignoreResult();
			},
			true,
			true, // Preserve Copilot's offline undo wake.
		),
		AgentDriver.opencode: NativeHistoryMutation(
			HistoryOperationMechanism.opencode_native, "OpenCode", "session", UndoCountUnit.history_entries,
			(AgentSession owner) => cast(NativeHistoryMutationSession) owner,
			&openOpencodeHistoryOwner,
			(AgentSession owner) => (cast(OpencodeSession) owner).whenHistoryReady(),
			(Agent agent, AgentSession owner, int childTid, string sessionId,
				HistoryBoundary boundary, ProcessLaunch launch, SessionConfig config,
				void delegate(string) completed, void delegate(string) failed) {
				auto child = cast(OpencodeChildRoute) owner;
				auto fork = child !is null ? child.forkNative(sessionId, boundary)
					: (cast(OpencodeSession) owner).forkNative(sessionId, boundary);
				fork.then(completed, (Exception error) { failed(error.msg); }).ignoreResult();
			},
			null,
			(AgentSession owner, HistoryBoundary boundary, bool revertFiles, string confirmedCut, void delegate() dispatched) {
				if (auto child = cast(OpencodeChildRoute) owner)
					return child.revertNative(boundary, revertFiles, confirmedCut, dispatched);
				auto root = cast(OpencodeSession) owner;
				return root.revertNative(root.nativeSessionId, boundary, revertFiles, confirmedCut, dispatched);
			},
			(Agent agent, string sessionId, HistoryBoundary boundary, ProcessLaunch launch,
				void delegate(string) completed, void delegate(string) failed) {
				(cast(OpencodeAgent) agent).coldForkHistory(sessionId, boundary, launch)
					.then(completed, (Exception error) { failed(error.msg); }).ignoreResult();
			},
			false, false, true, null, true,
		),
		AgentDriver.agy: NativeHistoryMutation(
			HistoryOperationMechanism.agy_native, "Antigravity", "session", UndoCountUnit.history_entries,
			(AgentSession owner) => cast(AgySession) owner,
			null, null, null, &agyUndoScope, null,
			(Agent agent, string sessionId, HistoryBoundary boundary, ProcessLaunch launch,
				void delegate(string) completed, void delegate(string) failed) {
				(cast(AgyAgent) agent).coldForkHistory(sessionId, boundary, launch)
					.then(completed, (Exception error) { failed(error.msg); }).ignoreResult();
			},
			true, false, false, null, false, true,
		),
	];

	private static NativeHistoryOwner openCodexHistoryOwner(TaskMutationService service,
		int tid, const ref HistoryAccess access, NativeHistorySource captured)
	{
		auto operation = service.host_.openCodexForkSourceOperation(tid, access, captured);
		return NativeHistoryOwner(
			(void delegate(AgentSession) ready, void delegate(Exception) failed)
				=> operation.routeReady.then((CodexSession owner) { ready(owner); }, failed),
			() { operation.closeStdin(); }, operation.closed, operation);
	}

	private static NativeHistoryOwner openCopilotHistoryOwner(TaskMutationService service,
		int tid, const ref HistoryAccess access, NativeHistorySource captured)
	{
		auto copilot = cast(CopilotAgent) access.agent;
		auto sessionId = access.sessionId;
		auto operation = cast(CopilotHistorySourceOperation) service.host_.openNativeHistorySourceOperation(
			tid, access, captured, "Copilot", copilot !is null && access.profile.driver == AgentDriver.copilot,
			(ProcessLaunch launch) => new CopilotHistorySourceOperation(launch),
			(NativeHistorySourceOperation operation, TaskSessionLaunch launch) {
				(cast(CopilotHistorySourceOperation) operation).attachOwner(
					copilot.openHistoryOwner(tid, sessionId, launch.processLaunch, launch.sessionConfig));
			});
		return NativeHistoryOwner(
			(void delegate(AgentSession) ready, void delegate(Exception) failed)
				=> operation.owner.whenHistoryReady().then(() { ready(operation.owner); }, failed),
			() { operation.closeStdin(); }, operation.exited, operation);
	}

	private static NativeHistoryOwner openOpencodeHistoryOwner(TaskMutationService service,
		int tid, const ref HistoryAccess access, NativeHistorySource captured)
	{
		auto opencode = cast(OpencodeAgent) access.agent;
		auto sessionId = access.sessionId;
		auto operation = cast(OpencodeHistorySourceOperation) service.host_.openNativeHistorySourceOperation(
			tid, access, captured, "OpenCode", opencode !is null && access.profile.driver == AgentDriver.opencode,
			(ProcessLaunch launch) => new OpencodeHistorySourceOperation(launch),
			(NativeHistorySourceOperation operation, TaskSessionLaunch launch) {
				(cast(OpencodeHistorySourceOperation) operation).attachOwner(
					opencode.openHistoryOwner(tid, sessionId, launch.processLaunch, launch.sessionConfig));
			});
		return NativeHistoryOwner(
			(void delegate(AgentSession) ready, void delegate(Exception) failed)
				=> operation.owner.whenHistoryReady().then(() { ready(operation.owner); }, failed),
			() { operation.closeStdin(); }, operation.closed, operation);
	}

	private static string opencodeUndoScope(ref HistoryStore history, const ref OpencodeUndoCut cut, out int count)
	{
		import ae.utils.array : as;

		bool[string] loadedIds;
		foreach (seq; 0 .. history.length)
		{
			TaskEnvelope!HistoryBoundaryEvent entry;
			history[seq].enter((scope const(ubyte)[] bytes) {
				entry = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			});
			if (entry.isUnconfirmed)
				continue;
			auto row = entry.event;
			if (countsNativeUndoRow(row))
				loadedIds[row.uuid] = true;
		}

		count = 0;
		foreach (ref row; translateHistoryRecords(cut.removed))
		{
			auto event = translatedEventAs!HistoryBoundaryEvent(row.translated);
			if (countsNativeUndoRow(event))
			{
				enforce(event.uuid in loadedIds,
					"OpenCode native undo row is missing from loaded history: " ~ event.uuid);
				++count;
			}
		}

		return opencodeCutDigest(cut);
	}

	private static bool countsNativeUndoRow(const ref HistoryBoundaryEvent row)
	{
		return row.uuid.length && ((row.type == "item/started" && row.item_type == "user_message" && !row.is_synthetic)
			|| (row.type == "turn/stop" && row.history_boundary.kind == HistoryBoundaryKind.agent_turn));
	}

	private static NativeFileRevertPlan opencodeFilePlan(const ref OpencodeUndoCut cut, HistoryBoundary boundary)
	{
		if (boundary.kind == HistoryBoundaryKind.agent_turn)
			return NativeFileRevertPlan(false, "File revert is only available when undoing a message");

		auto files = opencodeUndoFiles(cut.removed);
		if (files.startedSubagents)
			return NativeFileRevertPlan(false, "This turn started subagents; their changes are not reverted");
		if (!files.paths.length)
			return NativeFileRevertPlan(false, "No file changes recorded (OpenCode needs a Git workspace for file snapshots)");
		return NativeFileRevertPlan(true, null, files.paths);
	}

	private static string copilotUndoScope(ref HistoryStore history, size_t matchedSeq,
		AgentSession owner, out int count, out bool bound)
	{
		auto live = cast(CopilotSession) owner;
		bound = live is null || live.nativeUndoScopeBound;
		return nativeAnchorUndoScope(history, matchedSeq, count);
	}

	private static string agyUndoScope(ref HistoryStore history, size_t matchedSeq,
		AgentSession owner, out int count, out bool bound)
	{
		import ae.utils.array : as;

		auto live = cast(AgySession) owner;
		bound = live is null || live.nativeUndoScopeBound;
		string[] rows;
		for (auto seq = matchedSeq; seq < history.length; seq++)
		{
			TaskEnvelope!HistoryBoundaryEvent entry;
			history[seq].enter((scope const(ubyte)[] bytes) {
				entry = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			});
			if (entry.isUnconfirmed)
				continue;
			auto row = entry.event;
			const reply = row.type == "turn/stop" && row.ends_root_turn;
			if (reply || (row.type == "item/started" && row.item_type == "user_message"))
			{
				rows ~= row.uuid.length > 0 ? row.uuid : (reply ? "<reply>" : "<user>");
				if (!row.is_synthetic)
					++count;
			}
		}
		return undoScope(count, rows);
	}

	private static string nativeAnchorUndoScope(ref HistoryStore history, size_t matchedSeq, out int count)
	{
		import ae.utils.array : as;

		TaskEnvelope!HistoryBoundaryEvent entryAt(size_t seq)
		{
			TaskEnvelope!HistoryBoundaryEvent entry;
			history[seq].enter((scope const(ubyte)[] bytes) {
				entry = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			});
			return entry;
		}
		auto start = matchedSeq;
		if (entryAt(start).event.history_boundary.kind == HistoryBoundaryKind.agent_turn)
		{
			while (start > 0)
			{
				auto entry = entryAt(--start);
				if (!entry.isUnconfirmed && entry.event.isConversationUser)
				{
					++start;
					break;
				}
			}
		}

		string[] anchors;
		for (auto seq = start; seq < history.length; seq++)
		{
			auto entry = entryAt(seq);
			if (entry.isUnconfirmed)
				continue;
			auto row = entry.event;
			if (countsNativeUndoRow(row))
				anchors ~= row.uuid;
		}
		count = cast(int) anchors.length;
		return undoScope(count, anchors);
	}

	private struct NativeHistoryChildSpec
	{
		string titleSuffix;
		string emptyTitle;
		string relationType;
		string failurePrefix;
		string draft;
		void delegate(int childTid, string forkedId, ref bool committed) bind;
	}

	private alias NativeHistoryChildMaterialized =
		void delegate(int childTid, string workspace, string projectPath);

	void beginNativeHistoryFork(MutationReplySocket ws, int tid, HistoryAccess source,
		HistoryBoundary boundary, string prompt, const(NativeHistoryMutation)* mutation, AgentSession forkOwner,
		void delegate() closeOwner, HistoryOperationLaunchContext destination, void delegate() release,
		Promise!void closeSettled = null)
	{
		NativeHistoryChildSpec childSpec;
		childSpec.titleSuffix = " (fork)";
		childSpec.emptyTitle = "(fork)";
		childSpec.relationType = "fork";
		childSpec.failurePrefix = "Fork failed";
		childSpec.draft = prompt;
		materializeNativeHistoryChild(
			ws, tid, source,
			boundary, mutation, forkOwner, closeOwner, childSpec, destination,
			(int childTid, string workspace, string projectPath) {
				release();
				host_.broadcastTaskCreated(TaskCreatedMessage("task_created", childTid,
					workspace, projectPath, tid, "fork"));
				host_.broadcastFocusHint(tid, childTid);
				host_.getTask(childTid).catalogPending = false;
			},
			null,
			closeSettled,
		);
	}

	private static void reportNativeOperationFailure(MutationReplySocket ws, int tid,
		string message, void delegate(Exception) onFailure)
	{
		import std.algorithm : startsWith;

		if (onFailure is null)
			ws.sendError(tid, message);
		else
		{
			enum prefix = "Undo failed: ";
			assert(message.startsWith(prefix));
			onFailure(new Exception(message[prefix.length .. $]));
		}
	}

	void materializeNativeHistoryChild(MutationReplySocket ws, int tid,
		HistoryAccess source, HistoryBoundary boundary, const(NativeHistoryMutation)* mutation,
		AgentSession forkOwner, void delegate() closeOwner,
		NativeHistoryChildSpec childSpec, HistoryOperationLaunchContext destination,
		NativeHistoryChildMaterialized onMaterialized, void delegate(Exception) onFailure = null,
		Promise!void closeSettled = null)
	{
		import std.datetime : Clock;

		int childTid = -1;
		bool bindingCommitted;
		ProcessLaunch childLaunch;
		LaunchLease childLease;
		bool settled;

		void cleanupChildLaunch()
		{
			if (childLease !is null)
			{
				childLease.release();
				childLease = null;
			}
		}

		void cleanupFailure()
		{
			scope (exit)
				if (closeOwner)
					closeOwner();
			cleanupChildLaunch();
			if (childTid >= 0 && !bindingCommitted)
			{
				host_.deleteTask(childTid);
				childTid = -1;
			}
		}

		void fail(string message)
		{
			if (settled)
				return;
			settled = true;
			try
				cleanupFailure();
			catch (Exception e)
				if (onFailure !is null)
					message ~= "; child cleanup failed: " ~ e.msg;
			void finishFailure()
			{
				reportNativeOperationFailure(ws, tid,
					childSpec.failurePrefix ~ ": " ~ message, onFailure);
			}
			if (closeSettled is null)
				finishFailure();
			else
				closeSettled.then(&finishFailure, (Exception) => finishFailure())
					.except(&failFastNativeUndo).ignoreResult();
		}

		auto td = host_.getTask(tid);
		if (td is null)
		{
			if (onFailure)
				fail("Task not found");
			else
			{
				if (closeOwner)
					closeOwner();
				if (closeSettled)
					closeSettled.ignoreResult();
			}
			return;
		}
		assert(forkOwner !is null || mutation.coldFork !is null,
			mutation.ownerName ~ "-native fork requires its exact live source owner");
		enforce(childSpec.titleSuffix.length > 0 && childSpec.emptyTitle.length > 0
			&& childSpec.relationType.length > 0 && childSpec.failurePrefix.length > 0,
			mutation.ownerName ~ "-native child requires complete durable child metadata");
		enforce(onMaterialized !is null,
			mutation.ownerName ~ "-native child requires a completion continuation");

		auto launchTid = td.resource.isVirtual ? ownerTid(*td, host_.getTask) : tid;
		auto launchTask = host_.getTask(launchTid);
		auto sourceWorkspace = launchTask.workspace.idup;
		auto sourceProjectPath = launchTask.projectPath.idup;
		auto sourceTitle = td.title.idup;
		auto sourceDescription = launchTask.description.idup;
		auto sourceTaskType = launchTask.taskType.idup;
		auto sourceWorktreeTid = launchTask.worktreeTid;

		try
		{
			if (childSpec.relationType == "fork")
			{
				if (auto refusal = host_.taskCreationRefusal(launchTask))
				{
					fail(refusal);
					return;
				}
			}
			auto selected = requireSourceAgent(launchTask, childSpec.failurePrefix);
			auto sourceAgentName = selected.name.configured;
			childTid = createForkTask(*host_.persistence(), tid, "", sourceProjectPath,
				sourceWorkspace, sourceTitle, sourceDescription, sourceTaskType,
				sourceAgentName, launchTid, childSpec.draft);
			if (sourceWorktreeTid > 0)
				host_.persistence().setWorktreeTid(childTid, sourceWorktreeTid);
			auto newTd = TaskData(childTid, sourceWorkspace, sourceProjectPath, true);
			newTd.title = sourceTitle.length > 0
				? sourceTitle ~ childSpec.titleSuffix : childSpec.emptyTitle;
			newTd.parentTid = tid;
			newTd.relationType = childSpec.relationType;
			newTd.status = TaskStatus.completed;
			newTd.agentName = sourceAgentName;
			newTd.description = sourceDescription;
			newTd.firstSubmissionAccepted = true;
			newTd.taskType = sourceTaskType;
			newTd.overrides = launchTask.overrides;
			newTd.worktreeTid = sourceWorktreeTid;
			newTd.createdAt = Clock.currStdTime;
			newTd.lastActive = newTd.createdAt;
			host_.setRelationType(childTid, childSpec.relationType);
			host_.setTitle(childTid, newTd.title);
			if (childSpec.draft.length > 0)
				newTd.updateComposer(childSpec.draft, "fork-seed");
			host_.putTask(childTid, move(newTd));
			auto child = host_.getTask(childTid);
			assert(child !is null, "Fork child task must exist after insertion");
			child.history.reset(Watermark.none());

			auto launch = host_.prepareHistoryOperationLaunch(childTid, destination);
			childLaunch = launch.processLaunch;
			childLease = launch.lease;
			enforce(childLaunch.nativeHistoryProfile == destination.history.profile,
				mutation.ownerName ~ " native fork child launch must use the captured destination profile");

			void complete(string sessionId)
			{
				if (settled)
					return;

				try
				{
					auto currentChild = host_.getTask(childTid);
					assert(currentChild !is null,
						"Fork child task must exist until fork completion");
					if (childSpec.bind)
						childSpec.bind(childTid, sessionId, bindingCommitted);
					else
					{
						currentChild.agentSessionId = sessionId;
						host_.setAgentSessionId(childTid, sessionId);
					}
					currentChild.installProcessQueue(new TaskProcessQueue(
						host_.makeProcessQueueSF(childTid), ProcessState.Dead));
					// The child's history is driver-served, like its parent's.
					assert(currentChild.catalogPending);
					host_.invalidateTaskReload(childTid);
					currentChild.history.reset(Watermark.driverServed());

					cleanupChildLaunch();
					if (closeOwner)
						closeOwner();
					settled = true;
					void finishMaterialized()
					{
						try
							onMaterialized(childTid, sourceWorkspace, sourceProjectPath);
						catch (Exception e)
							reportNativeOperationFailure(ws, tid,
								childSpec.failurePrefix ~ ": " ~ e.msg, onFailure);
					}
					if (closeSettled is null)
						finishMaterialized();
					else
						closeSettled.then(&finishMaterialized, (Exception) => finishMaterialized())
							.except(&failFastNativeUndo).ignoreResult();
				}
				catch (Exception e)
				{
					fail(e.msg);
				}
			}
			auto sourceSessionId = source.target.isSession ? source.sessionId : source.target.id;
			if (forkOwner is null)
				mutation.coldFork(cast(Agent) source.agent, sourceSessionId, boundary, childLaunch, &complete, &fail);
			else
				mutation.fork(cast(Agent) source.agent, forkOwner, childTid, sourceSessionId,
					boundary, childLaunch, launch.sessionConfig, &complete, &fail);
		}
		catch (Exception e)
		{
			fail(e.msg);
		}
	}

	private void rebindNativeUndo(MutationReplySocket ws, int tid, HistoryAccess source,
		HistoryBoundary boundary, const(NativeHistoryMutation)* mutation, AgentSession mapped,
		HistoryOperationLaunchContext destination)
	{
		auto undo = new NativeHistoryRevert(ws, tid, boundary.anchor);
		undo.reloadsOnFailure_ = true;
		Promise!void rebind()
		{
			auto done = new Promise!void;
			NativeHistoryChildSpec childSpec;
			childSpec.titleSuffix = " (pre-undo)";
			childSpec.emptyTitle = "(pre-undo)";
			childSpec.relationType = "undo-backup";
			childSpec.failurePrefix = "Undo failed: pre-undo backup";
			childSpec.bind = (int childTid, string forkedId, ref bool committed) {
				host_.rebindUndoneSession(tid, childTid, source.sessionId, forkedId, committed);
			};
			materializeNativeHistoryChild(ws, tid, source, boundary, mutation, null, null, childSpec, destination,
				(int childTid, string workspace, string projectPath) {
					host_.broadcastTaskCreated(TaskCreatedMessage("task_created", childTid,
						workspace, projectPath, tid, "undo-backup"));
					host_.getTask(childTid).catalogPending = false;
					done.fulfill();
				}, (Exception error) { done.reject(error); });
			return done.then(() {
				undo.backedUp();
				undo.revertDispatched_ = true;
				undo.settle(null);
			}, &undo.settle);
		}
		if (mapped !is null)
			undo.stop(&rebind);
		else
		{
			try
				host_.holdTaskDead(tid, &rebind, EndMode.cancelTurn)
					.except(&undo.settle).except(&failFastNativeUndo).ignoreResult();
			catch (Exception error)
				undo.settle(error);
		}
	}

	/// The pre-undo copy of a Codex thread: a fork of all of it, an unfinished
	/// turn included. `owner` is the thread's live session; a stopped thread
	/// is resumed into an operation of its own for the fork.
	void backUpNativeHistory(MutationReplySocket ws, int tid, HistoryAccess source,
		const(NativeHistoryMutation)* mutation, AgentSession owner, HistoryOperationLaunchContext destination,
		NativeHistorySource sourceLaunch, void delegate() continueUndo, void delegate(Exception) onFailure)
	{
		NativeHistoryChildSpec childSpec;
		childSpec.titleSuffix = " (pre-undo)";
		childSpec.emptyTitle = "(pre-undo)";
		childSpec.relationType = "undo-backup";
		childSpec.failurePrefix = "Undo failed: pre-undo backup";
		void materialize(AgentSession forkOwner, void delegate() closeOwner, Promise!void closeSettled)
		{
			materializeNativeHistoryChild(ws, tid, source, HistoryBoundary(null, HistoryBoundaryKind.agent_turn),
				mutation, forkOwner, closeOwner, childSpec, destination,
				(int childTid, string workspace, string projectPath) {
					try
					{
						host_.broadcastTaskCreated(TaskCreatedMessage("task_created", childTid,
							workspace, projectPath, tid, "undo-backup"));
						host_.getTask(childTid).catalogPending = false;
					}
					catch (Exception e)
					{
						return reportNativeOperationFailure(ws, tid,
							childSpec.failurePrefix ~ ": " ~ e.msg, onFailure);
					}
					try continueUndo();
					catch (Exception e)
						onFailure(e);
				}, onFailure, closeSettled);
		}
		if (owner !is null || mutation.coldFork !is null)
		{
			materialize(owner, null, null);
			return;
		}
		withNativeHistoryOperation(ws, tid, source, sourceLaunch, mutation, childSpec.failurePrefix,
			&materialize, onFailure);
	}

	/// Resume a stopped Codex thread into an operation of its own and hand
	/// it over once its route is ready. The receiver closes the operation.
	void withNativeHistoryOperation(MutationReplySocket ws, int tid, HistoryAccess source,
		NativeHistorySource sourceLaunch, const(NativeHistoryMutation)* mutation, string failurePrefix,
		void delegate(AgentSession owner, void delegate() closeOwner, Promise!void closeSettled) run,
		void delegate(Exception) onFailure = null)
	{
		void fail(string message)
		{
			reportNativeOperationFailure(ws, tid, failurePrefix ~ ": " ~ message, onFailure);
		}
		NativeHistoryOwner operation;
		try
		{
			auto task = host_.getTask(tid);
			requireSourceAgent(task, failurePrefix);
			operation = mutation.openOwner(this, tid, source, sourceLaunch);
		}
		catch (Exception e)
		{
			fail(e.msg);
			return;
		}
		operation.whenReady((AgentSession owner) {
			run(owner, operation.close, operation.closeSettled);
		}, null).except((Exception e) {
			operation.close();
			if (operation.closeSettled is null)
				fail(e.msg);
			else
				operation.closeSettled.then(() { fail(e.msg); }, (Exception) { fail(e.msg); })
					.except(&failFastNativeUndo).ignoreResult();
		}).ignoreResult();
	}

	/// The boundary `anchor` names in a loaded history.
	/// `opensConversation`: no user message precedes it.
	static bool resolveLoadedBoundary(ref HistoryStore history, string anchor,
		out HistoryBoundary boundary, out bool opensConversation, out size_t matchedSeq)
	{
		import ae.utils.array : as;

		if (anchor.length == 0)
			return false;
		bool userBefore;
		foreach (seq, ref const(Data) entry; history)
		{
			auto facts = history.factsAt(seq);
			if (!facts.mayCarryHistoryBoundary)
				continue;
			TaskEnvelope!HistoryBoundaryEvent view;
			entry.enter((scope const(ubyte)[] bytes) {
				view = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			});
			auto probe = view.event;
			auto current = probe.history_boundary;
			if (current.anchor == anchor)
			{
				boundary = current;
				matchedSeq = seq;
				opensConversation = current.kind == HistoryBoundaryKind.user && !userBefore;
				return true;
			}
			userBefore |= facts.isConversationUser;
		}
		return false;
	}

	version (unittest)
	private static bool resolveLoadedBoundaryByParse(ref HistoryStore history, string anchor,
		out HistoryBoundary boundary, out bool opensConversation, out size_t matchedSeq)
	{
		import ae.utils.array : as;

		if (anchor.length == 0)
			return false;
		bool userBefore;
		foreach (seq, ref const(Data) entry; history)
		{
			TaskEnvelope!HistoryBoundaryEvent view;
			entry.enter((scope const(ubyte)[] bytes) {
				view = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			});
			if (view.isUnconfirmed)
				continue;
			auto probe = view.event;
			auto current = probe.history_boundary;
			if (current.anchor == anchor)
			{
				boundary = current;
				matchedSeq = seq;
				opensConversation = current.kind == HistoryBoundaryKind.user && !userBefore;
				return true;
			}
			userBefore = userBefore || probe.isConversationUser;
		}
		return false;
	}

	version (unittest)
	private static void assertLoadedBoundaryLookupMatchesParse(ref HistoryStore history)
	{
		import ae.utils.array : as;
		import std.typecons : tuple;

		bool[string] anchors;
		foreach (ref const(Data) entry; history)
			entry.enter((scope const(ubyte)[] bytes) {
				auto view = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
				if (!view.isUnconfirmed && view.event.history_boundary.anchor.length > 0)
					anchors[view.event.history_boundary.anchor] = true;
			});
		assert(anchors.length > 0);

		enum absent = "absent-test-boundary";
		assert(absent !in anchors);
		anchors[absent] = true;
		foreach (anchor, _; anchors)
		{
			HistoryBoundary expectedBoundary, boundary;
			bool expectedOpens, opens;
			size_t expectedSeq, seq;
			auto expectedFound = resolveLoadedBoundaryByParse(history, anchor, expectedBoundary,
				expectedOpens, expectedSeq);
			auto found = resolveLoadedBoundary(history, anchor, boundary, opens, seq);
			assert(tuple(found, boundary, opens, seq) == tuple(expectedFound, expectedBoundary, expectedOpens, expectedSeq),
				anchor);
		}
	}

	static string[] codexNativeTurnsFrom(ref HistoryStore history, size_t fromSeq)
	{
		import ae.utils.array : as;

		string[] turns;
		bool[string] seen;
		for (auto seq = fromSeq; seq < history.length; seq++)
		{
			TaskEnvelope!HistoryBoundaryEvent view;
			static assert(isOwnedJson!(typeof(view)));
			history[seq].enter((scope const(ubyte)[] bytes) {
				view = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			});
			if (view.isUnconfirmed)
				continue;
			auto boundary = view.event.history_boundary;
			if (boundary.anchor.length == 0 || boundary.kind == HistoryBoundaryKind.provisional_user)
				continue;
			auto turn = codexTurnId(boundary);
			if (turn !in seen)
			{
				seen[turn] = true;
				turns ~= turn;
			}
		}
		return turns;
	}

	private static string codexUndoScope(ref HistoryStore history, size_t matchedSeq,
		AgentSession owner, out int count, out bool bound)
	{
		import std.algorithm : canFind, find;

		auto live = cast(CodexSession) owner;

		auto turns = codexNativeTurnsFrom(history, matchedSeq);
		assert(turns.length > 0, "Codex Undo must address a native turn");
		string openTurn;
		bound = live is null || live.openNativeTurn(openTurn);
		if (openTurn.length > 0 && !turns.canFind(openTurn))
			turns ~= openTurn;
		count = cast(int) turns.length;

		// Native rollback removes the whole suffix, including turns that
		// never acquired a countable boundary.
		auto suffix = history.nativeTurnIds.find(turns[0]);
		return undoScope(count, suffix.length > 0 ? suffix : turns);
	}

	void forkCodexTask(MutationReplySocket ws, int tid, string anchor, HistoryAccess source)
	{
		forkNativeHistory(ws, tid, anchor, source, AgentDriver.codex in nativeHistoryMutations);
	}

	/// Fork a Codex thread at the boundary the client names, which must be
	/// one of the task's loaded history.
	void forkNativeHistory(MutationReplySocket ws, int tid, string anchor, HistoryAccess source,
		const(NativeHistoryMutation)* mutation)
	{
		auto release = host_.beginHistoryOperation(tid);
		ws = ws.leased(release);
		void refuse()
		{
			ws.send(Data(toJson(ErrorMessage("error",
				"Fork failed: message UUID not found in task history", tid)).representation));
		}
		Promise!LaunchGitProbes probe;
		try
		{
			auto task = host_.getTask(tid);
			auto probeTid = task.resource.isVirtual ? ownerTid(*task, host_.getTask) : tid;
			probe = host_.probeLaunchGitMetadata(probeTid);
		}
		catch (Exception error)
			return ws.sendError(tid, "Fork failed: " ~ error.msg);
		probe.then((LaunchGitProbes probes) {
			host_.whenHistoryLoaded(tid, () {
				auto td = host_.getTask(tid);
				if (td is null)
					return ws.sendError(tid, "Fork failed: Task not found");
				if (td.nativeUndoBlocksDelivery)
				{
					ws.send(Data(toJson(ErrorMessage("error",
						"An undo is already in progress", tid)).representation));
					return;
				}
				HistoryBoundary boundary;
				bool opensConversation;
				size_t matchedSeq;
				if (!resolveLoadedBoundary(td.history, anchor, boundary, opensConversation,
					matchedSeq))
					return refuse();
				auto operations = selectHistoryOperations(source.agent.driver,
					host_.nativeSessionState(tid), host_.servedHistoryMode(tid));
				if (operationMechanism(boundary, opensConversation, operations, HistoryOperation.fork) != mutation.mechanism)
					return refuse();
				auto decision = host_.admitTaskAction(tid, TaskAction.fork);
				if (!decision.admitted)
					return host_.reportTaskRefusal(ws, tid, decision);
				if (source.profile != decision.sourceProfile)
					return ws.sendError(tid, "Task history changed while loading; open Fork again");
				auto launchTid = decision.launchTid;
				auto destination = decision.destination;
				// Before capture, re-admit after each wait. After capture, the
				// transaction owns the captured launch.
				try
					host_.captureHistoryOperationLaunch(launchTid, source, destination, true, &probes.grant);
				catch (Exception e)
				{
					ws.sendError(tid, "Fork failed: " ~ e.msg);
					return;
				}
				string prompt;
				if (boundary.kind == HistoryBoundaryKind.user)
				{
					import cydo.protocol : CydoMeta;

					@JSONPartial static struct UserPrompt
					{
						@JSONOptional ContentBlock[] content;
						@JSONOptional string text;
						@JSONOptional CydoMeta[] meta;
					}
					import ae.utils.array : as;
					td.history[matchedSeq].enter((scope const(ubyte)[] bytes) {
						auto event = parseTaskEnvelope!JSONFragment(bytes.as!(const(char)[])).event;
						auto item = translatedEventAs!UserPrompt(host_.normalizeHistoryUserMessage(event.json.idup, tid));
						prompt = item.content.length > 0 ? extractContentText(item.content) : item.text;
						if (item.meta.length)
						{
							const meta = item.meta[0];
							if (auto body = meta.bodyVar in meta.vars)
								if (body.length)
									prompt = *body;
						}
					});
				}
				if (mutation.fork is null)
					return beginNativeHistoryFork(ws, tid, source, boundary, prompt, mutation,
						null, null, destination, release);
				auto owner = mutation.ownerSession(td.resource.isVirtual
					? host_.resourceSessionForTask(*td) : host_.writableSession(tid));
				if (owner !is null)
				{
					beginNativeHistoryFork(ws, tid, source, boundary, prompt, mutation, owner, null, destination, release);
					return;
				}
				assert(!td.resource.isVirtual, mutation.ownerName ~ " child fork requires the attached source route");
				NativeHistorySource sourceLaunch;
				try
				{
					if (mutation.coldFork is null)
						sourceLaunch = host_.captureNativeHistorySource(tid, source, destination, &probes.grant);
				}
				catch (Exception e)
				{
					ws.send(Data(toJson(ErrorMessage("error", "Fork failed: " ~ e.msg, tid)).representation));
					return;
				}
				void forkStopped()
				{
					if (mutation.coldFork !is null)
						return beginNativeHistoryFork(ws, tid, source, boundary, prompt, mutation, null, null, destination, release);
					withNativeHistoryOperation(ws, tid, source, sourceLaunch, mutation,
						"Fork failed", (AgentSession owner, void delegate() closeOwner, Promise!void closeSettled) {
							beginNativeHistoryFork(ws, tid, source, boundary, prompt, mutation, owner, closeOwner,
								destination, release, closeSettled);
						});
				}
				if (host_.sessionForTask(tid) is null)
					forkStopped();
				else
				{
					Promise!void ordering;
					if (td.processQueue.alivePending)
						ordering = host_.wakeSession(tid, (AgentSession target) {
							void refuseSource(string reason)
							{
								TaskActionDecision refusal = TaskActionDecision(TaskAction.fork);
								refusal.refusal = TaskRefusal(TaskRefusal.Kind.destination, "Fork failed: " ~ reason);
								host_.reportTaskRefusal(ws, tid, refusal);
							}
							auto replacement = mutation.ownerSession(target);
							if (replacement is null)
							{
								refuseSource(mutation.ownerName ~ " fork source changed drivers before the queued wake");
								return resolve();
							}
							return mutation.whenReady(replacement).then(() {
								enforce(host_.writableSession(tid) is replacement,
									mutation.ownerName ~ " fork source ended before its route was ready");
								try
								{
									enforce(td.agentSessionId == source.sessionId,
										mutation.ownerName ~ " fork source no longer owns the saved " ~ mutation.sessionNoun);
									host_.requireLiveHistoryLaunch(tid, source);
								}
								catch (Exception e)
									return refuseSource(e.msg);
								beginNativeHistoryFork(ws, tid, source, boundary, prompt, mutation, replacement, null, destination, release);
							});
						});
					else
						ordering = host_.waitForTaskExit(tid, &forkStopped);
					ordering.except((Exception e) {
						ws.send(Data(toJson(ErrorMessage("error", "Fork failed: " ~ e.msg, tid)).representation));
					}).ignoreResult();
				}
			}, (string reason) => ws.sendError(tid, "Fork failed: " ~ reason));
		}).except((Exception error) {
			ws.sendError(tid, "Fork failed: " ~ error.msg);
		}).ignoreResult();
	}

	/// Undo a Codex thread back to before the user message the client names:
	/// `thread/revert` at that message's turn.
	void undoNativeHistory(MutationReplySocket ws, int tid, UndoRequest json, HistoryAccess access,
		const(NativeHistoryMutation)* mutation)
	{
		ws = ws.leased(host_.beginHistoryOperation(tid));
		void fail(string message)
		{
			ws.sendError(tid, message);
		}
		void loadHistory(bool probed, LaunchGitProbes probes)
		{
			void prepare(Nullable!(OwnedJSONFragment[]) records = Nullable!(OwnedJSONFragment[]).init,
				AgentSession recordOwner = null)
			{
				auto td = host_.getTask(tid);
				if (td is null)
					return fail("Task not found");
				HistoryBoundary boundary;
				bool opensConversation;
				size_t matchedSeq;
				if (!resolveLoadedBoundary(td.history, json.anchor, boundary, opensConversation,
					matchedSeq))
					return fail("UUID not found in task history");
				auto route = td.resource.isVirtual ? host_.resourceSessionForTask(*td) : null;
				if (td.resource.isVirtual && route is null)
					return fail(mutation.ownerName ~ " child undo requires the attached source route");
				auto operations = selectHistoryOperations(access.agent.driver,
					host_.nativeSessionState(tid), host_.servedHistoryMode(tid));
				if (operationMechanism(boundary, opensConversation, operations, HistoryOperation.undo) != mutation.mechanism)
					return fail("UUID not found in task history");
				auto decision = host_.admitTaskAction(tid, TaskAction.undo);
				if (!decision.admitted)
					return host_.reportTaskRefusal(ws, tid, decision);
				if (access.profile != decision.sourceProfile)
					return fail("Task history changed while loading; open Undo again");
				auto session = mutation.ownerSession(td.resource.isVirtual ? route : host_.writableSession(tid));
				bool needsBackup = mutation.backsUpEveryUndo || !decision.inPlace;
				auto destination = decision.destination;
				auto mapped = td.resource.isVirtual ? route : host_.sessionForTask(tid);
				if (mutation.mechanism == HistoryOperationMechanism.opencode_native)
				{
					if (records.isNull)
					{
						host_.loadOpencodeUndoRecords(tid, access, mapped).then((OwnedJSONFragment[] loaded) {
							prepare(Nullable!(OwnedJSONFragment[])(loaded), mapped);
						}).except((Exception error) { fail(error.msg); }).ignoreResult();
						return;
					}
					if (mapped !is recordOwner)
						return fail("Task state changed while preparing undo; try again");
					auto live = cast(NativeHistoryMutationSession) mapped;
					if (live !is null && !live.nativeHistoryTreeIdle)
						return fail("Undo needs the OpenCode session and its subagents idle");
				}
				void continueUndo(int count, bool bound, string undoScope, NativeFileRevertPlan filePlan)
				{
					if (!json.dry_run && json.revert_files)
					{
						if (!filePlan.available)
							return fail(filePlan.refusal);
						if (!json.revert_conversation)
							return fail(mutation.ownerName ~ " reverts files only together with the conversation");
					}
					if (json.dry_run)
					{
						auto preview = UndoPreviewMessage("undo_preview", tid, ws.correlationId,
							count, mutation.previewUnit, filePlan.available, bound ? undoScope : "");
						if (filePlan.available)
							preview.file_changes = FileRevertPreview(Nullable!(string[])(filePlan.files));
						preview.files_require_conversation = mutation.filesRequireConversation;
						ws.send(Data(toJson(preview).representation));
						return;
					}
					if (!json.revert_conversation)
					{
						ws.sendUndoResult(tid, "");
						return;
					}
					if (td.nativeUndoState != NativeUndoState.idle)
						return fail("An undo is already in progress");
					if (!bound || json.expected_scope != undoScope)
						return fail(undoScopeChanged);


					Promise!void request(AgentSession owner, void delegate() dispatched)
					{
						return mutation.undo(owner, boundary, json.revert_files,
							mutation.mechanism == HistoryOperationMechanism.opencode_native ? undoScope : null, dispatched);
					}
					if (!needsBackup)
						(new NativeHistoryRevert(ws, tid, boundary.anchor, session)).dispatch(session, &request);
					else
					{
						if (!probed)
							return fail("Task state changed while preparing undo; try again");
						// Before capture, re-admit after each wait. After capture,
						// the transaction owns the captured launch.
						NativeHistorySource sourceLaunch;
						try
						{
							auto launchTid = td.resource.isVirtual ? ownerTid(*td, host_.getTask) : tid;
							host_.captureHistoryOperationLaunch(launchTid, access, destination, true, &probes.grant);
							// Capture the mapped owner's launch context before waiting for its exit.
							if (!mutation.rebindsSource && (!mutation.backsUpEveryUndo || session is null))
								sourceLaunch = host_.captureNativeHistorySource(launchTid, access, destination, &probes.grant);
						}
						catch (Exception e)
							return fail(e.msg);
						if (mutation.rebindsSource)
							return rebindNativeUndo(ws, tid, access, boundary, mutation, mapped, destination);
						auto undo = new NativeHistoryRevert(ws, tid, boundary.anchor, mutation.wakesAfterStoppedUndo);
						const tookStop = mapped !is null && (session is null || mutation.stopsBeforeBackup);
						void revert()
						{
							revertStoppedNativeHistory(undo, access, mutation, sourceLaunch, &request);
						}
						void backUp()
						{
							backUpNativeHistory(ws, tid, access, mutation, tookStop ? null : session, destination, sourceLaunch, () {
								undo.backedUp();
								if (mutation.backsUpEveryUndo)
								{
									if (session !is null)
										undo.dispatch(session, &request);
									else
										revert();
								}
								else if (!tookStop && session !is null && host_.sessionForTask(tid) is session)
									undo.stop(&revert);
								else
									host_.requestTaskDead(tid, &revert, EndMode.cancelTurn)
										.except(&undo.settle).except(&failFastNativeUndo).ignoreResult();
							}, &undo.settle);
						}
						try
						{
							if (!tookStop)
								backUp();
							else if (mutation.backsUpEveryUndo)
								host_.waitForTaskExit(tid, &backUp)
									.except(&undo.settle).except(&failFastNativeUndo).ignoreResult();
							else
								undo.stop(&backUp);
						}
						catch (Exception e)
							undo.settle(e);
					}
				}

				int count;
				if (!records.isNull)
				{
					auto cut = selectOpencodeUndoCut(records.get, boundary);
					auto scope_ = opencodeUndoScope(td.history, cut, count);
					continueUndo(count, true, scope_, opencodeFilePlan(cut, boundary));
				}
				else
				{
					bool bound;
					auto scope_ = mutation.undoScope(td.history, matchedSeq, mutation.ownerSession(mapped), count, bound);
					auto filePlan = mutation.filePlan is null
						? NativeFileRevertPlan(false, "File revert is unavailable for this history boundary")
						: mutation.filePlan(td.history, matchedSeq, boundary);
					continueUndo(count, bound, scope_, filePlan);
				}
			}
			host_.whenHistoryLoaded(tid, () => prepare(), (string reason) => fail("Undo failed: " ~ reason));
		}
		try
		{
			if (!json.dry_run && json.revert_conversation
				&& (!json.revert_files || mutation.filesRequireConversation))
			{
				auto decision = host_.admitTaskAction(tid, TaskAction.undo);
				if (decision.admitted && (mutation.backsUpEveryUndo || !decision.inPlace))
				{
					auto td = host_.getTask(tid);
					auto launchTid = td.resource.isVirtual ? ownerTid(*td, host_.getTask) : tid;
					host_.probeLaunchGitMetadata(launchTid).then((LaunchGitProbes probes) {
						loadHistory(true, probes);
					}).except((Exception error) {
						fail("Undo failed: " ~ error.msg);
					}).ignoreResult();
					return;
				}
			}
			loadHistory(false, LaunchGitProbes.init);
		}
		catch (Exception error)
			fail("Undo failed: " ~ error.msg);
	}

	alias RevertRequest = Promise!void delegate(AgentSession, void delegate());

	class NativeHistoryRevert
	{
		int tid;
		private MutationReplySocket ws_;
		private enum Phase { backingUp, reverting }
		private Phase phase_;
		private bool stopClaimed_;
		private bool revertDispatched_;
		private AgentSession live_;
		private bool wakesAfterStoppedUndo_;
		private bool reloadsOnFailure_;
		private string anchor_;
		private void delegate() closeOwner_;
		private Promise!void closeSettled_;
		private NativeHistorySourceOperation privateOwner_;
		private bool settled_;

		this(MutationReplySocket ws, int tid, string anchor, bool wakesAfterStoppedUndo = false)
		{
			this.tid = tid;
			ws_ = ws;
			anchor_ = anchor;
			wakesAfterStoppedUndo_ = wakesAfterStoppedUndo;
			auto task = host_.getTask(tid);
			scope (failure) task.releaseNativeUndoBackup((int) {});
			task.beginNativeUndoBackup(host_.historyOperationsChanged);
		}

		this(MutationReplySocket ws, int tid, string anchor, AgentSession live)
		{
			assert(live !is null);
			this.tid = tid;
			ws_ = ws;
			anchor_ = anchor;
			live_ = live;
			phase_ = Phase.reverting;
			auto task = host_.getTask(tid);
			scope (failure) task.clearNativeUndoRefusalBeforeDispatch((int) {});
			task.beginConfirmedNativeUndo(host_.historyOperationsChanged);
		}

		void stop(Grant)(Grant granted)
		{
			try
			{
				claimStop();
				if (auto live = host_.sessionForTask(tid))
					live.invalidatePendingSubmittedMessages();
				static if (is(Grant == Promise!void delegate()))
					auto stopped = host_.holdTaskDead(tid, granted, EndMode.cancelTurn);
				else
					auto stopped = host_.requestTaskDead(tid, granted, EndMode.cancelTurn);
				stopped.except(&settle).except(&failFastNativeUndo).ignoreResult();
			}
			catch (Exception e)
				settle(e);
		}

		private void claimStop()
		{
			assert(!stopClaimed_ && live_ is null && !settled_);
			stopClaimed_ = true;
			host_.getTask(tid).setUndoStopInProgress(true, host_.historyOperationsChanged);
		}

		version (unittest) void markDispatchedAfterStopForTest()
		{
			claimStop();
			backedUp();
			revertDispatched_ = true;
		}

		void backedUp()
		{
			assert(phase_ == Phase.backingUp && !settled_);
			auto task = host_.getTask(tid);
			task.releaseNativeUndoBackup((int) {});
			phase_ = Phase.reverting;
			task.beginConfirmedNativeUndo(host_.historyOperationsChanged);
		}

		void attach(void delegate() closeOwner, Promise!void closeSettled = null,
			NativeHistorySourceOperation privateOwner = null)
		{
			assert(closeOwner_ is null && live_ is null);
			closeOwner_ = closeOwner;
			closeSettled_ = closeSettled;
			privateOwner_ = privateOwner;
		}

		void dispatch(AgentSession session, RevertRequest sendRequest)
		{
			Promise!void request;
			try
			{
				if (live_ is null)
					requireSourceAgent(host_.getTask(tid), "Undo failed");
				request = sendRequest(session, () { revertDispatched_ = true; });
			}
			catch (Exception e)
				return settle(e);
			request.then(() { settle(null); }, &settle).except(&failFastNativeUndo).ignoreResult();
		}

		void settle(Exception failure)
		{
			assert(!settled_, "Native history revert settled twice");
			settled_ = true;
			assert(failure !is null || phase_ == Phase.reverting);

			if (closeOwner_)
				closeOwner_();
			if (closeSettled_ is null)
				return finish(failure);
			closeSettled_.then(() { finish(failure); }, (Exception error) {
				finish(failure, error);
			}).except(&failFastNativeUndo).ignoreResult();
		}

		private void finish(Exception failure, Exception closeFailure = null)
		{
			auto task = host_.getTask(tid);
			void delegate() applyStopStatus;
			if (task !is null)
			{
				if (phase_ == Phase.backingUp)
				{
					task.releaseNativeUndoBackup((int) {});
				}
				else if (failure is null)
					task.completeVerifiedNativeUndoCleanup((int) {});
				else
					task.clearNativeUndoRefusalBeforeDispatch((int) {});
				if (stopClaimed_)
				{
					task.setUndoStopInProgress(false, (int) {});
					applyStopStatus = task.applyCodexUndoStopStatus;
					task.applyCodexUndoStopStatus = null;
				}
			}

			void recordFailure(Exception error)
			{
				if (failure is null)
					failure = error;
				else
					errorf("Secondary native undo settlement failure for task %d: %s", tid, error.msg);
			}

			void publishStopStatus()
			{
				if (failure !is null && applyStopStatus !is null)
				{
					auto publish = applyStopStatus;
					applyStopStatus = null;
					publish();
				}
			}

			const refusedBeforeDispatch = !revertDispatched_ && cast(CopilotSubagentHistoryRefused) failure !is null;
			if (live_ !is null && failure !is null && !refusedBeforeDispatch
				&& task !is null && !task.resource.isVirtual
				&& host_.sessionForTask(tid) is live_ && live_.alive)
				host_.requestTaskDead(tid, null, EndMode.cancelTurn).ignoreResult();

			try
			{
				try
				{
					enforce(task !is null, "Task not found");
					if (revertDispatched_ || (reloadsOnFailure_ && !refusedBeforeDispatch && !cast(TaskAgentUnavailable) failure))
					{
						auto anchor = failure is null ? anchor_ : null;
						if (task.resource.isVirtual)
							host_.reloadResourceHistory(tid, anchor);
						else
						{
							task.history.reset(Watermark.driverServed());
							host_.emitTaskReload(tid, TaskReloadReason.undo, anchor);
						}
					}
				}
				catch (Exception e)
					recordFailure(e);

				publishStopStatus();
				if (task !is null)
					host_.historyOperationsChanged(tid);
			}
			catch (Exception e)
			{
				recordFailure(e);
				try publishStopStatus();
				catch (Exception statusError) recordFailure(statusError);
			}
			if (task !is null)
			{
				if (failure is null && !task.wasKilledByUser && !task.treeKilled
					&& (privateOwner_ is null || !privateOwner_.closedByUser)
					&& (stopClaimed_ || wakesAfterStoppedUndo_) && !task.processQueue.deadPending)
					resumeAfterUndo(tid);
			}

			if (failure is null)
			{
				ws_.sendUndoResult(tid, "");
				// The confirmed truncate still owns the reload and draft recovery.
				if (closeFailure !is null)
					host_.appendTaskDiagnostic(tid, "Copilot history owner failed to close", closeFailure.msg,
						TaskDiagnosticSeverity.warning);
			}
			else
				ws_.sendError(tid, "Undo failed: " ~ failure.msg);
		}
	}

	/// Resume a stopped thread into a private operation for the revert.
	void revertStoppedNativeHistory(NativeHistoryRevert revert, HistoryAccess access,
		const(NativeHistoryMutation)* mutation, NativeHistorySource sourceLaunch,
		RevertRequest sendRequest)
	{
		revert.reloadsOnFailure_ = mutation.mechanism == HistoryOperationMechanism.copilot_native;
		NativeHistoryOwner operation;
		try
		{
			requireSourceAgent(host_.getTask(revert.tid), "Undo failed");
			operation = mutation.openOwner(this, revert.tid, access, sourceLaunch);
		}
		catch (Exception e)
			return revert.settle(e);
		revert.attach(operation.close, operation.closeSettled, operation.source);
		operation.whenReady((AgentSession owner) {
			revert.dispatch(owner, sendRequest);
		}, &revert.settle).except(&failFastNativeUndo).ignoreResult();
	}

	version (unittest) final class CodexRevert : NativeHistoryRevert
	{
		this(MutationReplySocket ws, int tid, string anchor, CodexSession live = null)
		{
			if (live is null)
				super(ws, tid, anchor);
			else
				super(ws, tid, anchor, live);
		}

		void dispatch(CodexSession session, string turnId)
		{
			super.dispatch(session, (AgentSession owner, void delegate() dispatched) =>
				(cast(CodexSession) owner).revertThread(turnId, dispatched));
		}
	}

	version (unittest) void revertStoppedCodexThread(CodexRevert revert, HistoryAccess access,
		string turnId, NativeHistorySource captured)
	{
		revertStoppedNativeHistory(revert, access, AgentDriver.codex in nativeHistoryMutations, captured,
			(AgentSession owner, void delegate() dispatched) =>
				(cast(CodexSession) owner).revertThread(turnId, dispatched));
	}

	/// Start the task's session again on the history an undo left.
	void resumeAfterUndo(int tid)
	{
		host_.wakeSession(tid, (AgentSession target) {
			auto current = host_.getTask(tid);
			assert(current !is null,
				"Undo task must exist while auto-resume is scheduled");
			// A busy undo keeps the task active: the status of the process
			// it stopped is dropped, so there is nothing to transition.
			if (current.status != TaskStatus.active)
				host_.transitionTaskFrom(tid,
					[TaskStatus.pending, TaskStatus.alive, TaskStatus.waiting,
						TaskStatus.completed, TaskStatus.failed], TaskStatus.active,
					TaskNotificationChange.preserve);
			return resolve();
		}).then({}, (Exception error) {
			// The runner records a launch failure if the process queue could not start.
			if (!cast(SessionSubmissionCancelled) error && !cast(TaskWakeFailed) error)
				throw error;
		}).except(&failFastNativeUndo).ignoreResult();
	}

	private void failFastNativeUndo(Exception error)
	{
		onNextTick(socketManager, { throw error; });
	}

	static string[] compactEditableRawEvent(string proposed, string original)
	{
		import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
		import cydo.protocol : RawHistorySource;

		auto rows = compactRawEventObjectSequence(proposed);
		if (!original.length)
			return rows;
		auto source = jsonParse!RawHistorySource(original);
		enforce(!claudeRewindMarkers(original).length
			&& (!source.cydo_attached.length || source.cydo_primary.json.length),
			"Claude rewind markers are read-only");
		if (source.cydo_attached.length)
			foreach (row; rows)
			{
				auto proposedSource = jsonParse!RawHistorySource(row);
				enforce(!proposedSource.cydo_primary.json.length && !proposedSource.cydo_attached.length
					&& !claudeRewindMarkers(row).length, "Attached rewind markers are read-only");
			}
		return rows;
	}

	unittest
	{
		import std.exception : assertThrown;
		import std.file : remove, tempDir, write;
		import std.json : parseJSON;
		import std.path : buildPath;
		import std.uuid : randomUUID;

		enum primary = `{"type":"user","message":{"content":"old"}}`;
		enum marker = `{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"cut"}`;
		enum source = `{"cydo_primary":` ~ primary ~ `,"cydo_attached":[` ~ marker ~ `]}`;
		enum edited = `{"type":"user","message":{"content":"new"}}`;
		auto rows = compactEditableRawEvent(edited, source);
		assert(rows.length == 1 && parseJSON(rows[0]) == parseJSON(edited));
		assertThrown(compactEditableRawEvent(edited ~ "\n" ~ marker, source));
		assertThrown(compactEditableRawEvent(source, source));
		assertThrown(compactEditableRawEvent(edited, marker));
		enum standalone = `{"cydo_attached":[` ~ marker ~ `]}`;
		assertThrown(compactEditableRawEvent(edited, standalone));

		auto scratch = TestDir("a");
		auto path = buildPath(scratch.path, "cydo-edit-marker-source.jsonl");
		write(path, primary ~ "\n" ~ marker ~ "\n");
		scope (exit) remove(path);
		assert(spliceJsonlByLine(path, 1, rows));
		assert(readText(path) == rows[0] ~ "\n" ~ marker ~ "\n");
	}

	static string[] compactRawEventObjectSequence(string input)
	{
		import std.ascii : isWhite;
		import std.json : JSONType, JSONValue, parseJSON;

		import cydo.foundation.json : JsonParser;

		string[] compactLines;
		auto parser = JsonParser(input, 0);
		while (true)
		{
			while (!parser.eof && isWhite(parser.peek()))
				parser.skip();
			if (parser.eof)
				return compactLines;
			auto start = parser.mark();
			JSONValue value;
			try
			{
				parser.skipValue();
				value = parseJSON(parser.slice(start, parser.mark()));
			}
			catch (Exception)
				throw new Exception("Invalid JSON in edited event");
			if (value.type != JSONType.object)
				throw new Exception("Edited event must contain only JSON objects");
			compactLines ~= value.toString();
		}
	}

	unittest
	{
		import std.exception : collectExceptionMsg;
		import std.json : parseJSON;

		assert(compactRawEventObjectSequence(" \n\t ").length == 0);
		foreach (input; ["{}\f{}", "{}\v{}"])
			assert(compactRawEventObjectSequence(input) == ["{}", "{}"], input);

		auto compact = compactRawEventObjectSequence(
			"{\n"
			~ "  \"message\": \"brace: } and quote: \\\\\\\"\",\n"
			~ "  \"nested\": {\"value\": 1}\n"
			~ "}\n"
			~ "{\"message\":\"two\"}{\"message\":\"three\"}");
		assert(compact.length == 3);
		assert(parseJSON(compact[0])["message"].str == `brace: } and quote: \"`);
		assert(parseJSON(compact[1])["message"].str == "two");
		assert(parseJSON(compact[2])["message"].str == "three");

		foreach (input; ["null", "[]", `"text"`, "42"])
			assert(collectExceptionMsg(compactRawEventObjectSequence(input)) ==
				"Edited event must contain only JSON objects", input);
		foreach (input; ["[", "garbage", "{\"message\":1} trailing", "{\"message\":"])
			assert(collectExceptionMsg(compactRawEventObjectSequence(input)) ==
				"Invalid JSON in edited event", input);
	}

	void fallbackUndoAfterStop(MutationReplySocket ws, int tid, UndoRequest json,
		HistoryBoundary boundary, HistoryAccess access, ProcessLaunch liveLaunch,
		HistoryOperationLaunchContext destination = HistoryOperationLaunchContext.init)
	{
		auto td = host_.getTask(tid);
		if (tid < 0 || td is null)
			return ws.sendError(tid, "Task not found");
		auto lease = json.revert_files && liveLaunch.nativeHistoryProfile.root.length
			? liveLaunch.hold() : null;
		auto transaction = new FallbackUndoTransaction((bool succeeded) {
			scope (exit)
				if (lease !is null)
					lease.release();
			finalizeFallbackUndo(tid, access, succeeded && json.revert_conversation ? json.anchor : null);
		});
		void delegate(string) failUndo = (string message) {
			try
			{
				if (!transaction.finalize(false))
					return;
			}
			catch (Exception e)
				message ~= "; undo cleanup failed: " ~ e.msg;
			ws.sendError(tid, message);
		};


		td.setUndoStopInProgress(true, host_.historyOperationsChanged);
		if (auto session = host_.sessionForTask(tid))
			session.invalidatePendingSubmittedMessages();
		host_.invalidateJsonlLineage(tid);
		try
		{
			host_.holdTaskDead(tid, () =>
				undoJsonlWhenDead(ws, tid, json, boundary, access, liveLaunch, destination, failUndo,
					(Exception error) => failUndo(error.msg), () {
					try transaction.finalize();
					catch (Exception e)
					{
						ws.sendError(tid, "Undo failed: " ~ e.msg);
						throw e;
					}
				}), EndMode.cancelTurn).except((Exception e) {
				failUndo(e.msg);
			}).ignoreResult();
		}
		catch (Exception e)
			failUndo(e.msg);
	}

	private Promise!void undoJsonlWhenDead(MutationReplySocket ws, int tid, UndoRequest json,
		HistoryBoundary boundary, HistoryAccess access, ProcessLaunch liveLaunch,
		HistoryOperationLaunchContext destination, void delegate(string) fail,
		void delegate(Exception) reportFailure, void delegate() onSuccess = null)
	{
		Promise!void applyUndo()
		{
			auto snapshot = host_.readHistorySnapshot(tid, access);
			auto plan = planJsonlUndo(snapshot, boundary.anchor, access.agent, NativeSessionState.dead,
				json.revert_files, json.revert_files);
			auto validatedBoundary = plan.entry.boundary;
			if (validatedBoundary.anchor.length && validatedBoundary.kind != boundary.kind)
				throw new ClaudeHistoryError("The undo target changed while preparing undo",
					0, validatedBoundary.kind == HistoryBoundaryKind.agent_turn ? "message.id" : "uuid");
			if (validatedBoundary.anchor.length && json.revert_files
				&& validatedBoundary.checkpoint_uuid != boundary.checkpoint_uuid)
				throw new ClaudeHistoryError("The undo target changed while preparing undo", 0, "checkpoint_uuid");
			if (plan.refusal.length)
			{
				fail(plan.refusal);
				return resolve();
			}
			return performUndoExecution(ws, tid, json, plan, access, liveLaunch, snapshot,
				destination, onSuccess is null ? null : fail, onSuccess);
		}

		try
		{
			auto execution = !json.revert_files || liveLaunch.nativeHistoryProfile.root.length
				? applyUndo()
				: host_.probeLaunchGitMetadata(tid).then((LaunchGitProbes probes) {
					host_.captureHistoryOperationLaunch(tid, access, destination, false, &probes.grant);
					return applyUndo();
				});
			// Reply before settling the grant and releasing its Dead lock.
			return execution.except(reportFailure);
		}
		catch (Exception error)
		{
			reportFailure(error);
			return resolve();
		}
	}

	void finalizeFallbackUndo(int tid, HistoryAccess access, string undoAnchor)
	{
		auto td = host_.getTask(tid);
		if (tid < 0 || td is null)
			return;
		td.setUndoStopInProgress(false, host_.historyOperationsChanged);
		td.history.reset(watermarkFromPath(access.path));
		host_.emitTaskReload(tid, TaskReloadReason.undo, undoAnchor);
	}

	/// Undo through the live Claude process (`rewind_files`,
	/// `rewind_conversation`) instead of stopping and resuming it. Switch
	/// lineage at the mirrored rewind marker, using the on-disk transcript
	/// prefix through that marker.
	void executeClaudeNativeUndo(MutationReplySocket ws, int tid, UndoRequest json,
		HistoryBoundary boundary, HistoryAccess access, const HistorySnapshot snapshot, ClaudeCodeSession session)
	{
		import std.algorithm : canFind, splitter, startsWith;

		void fail(string message)
		{
			ws.sendError(tid, message);
		}

		auto lastUserId = json.revert_conversation ? snapshot.lastUserAnchor : null;
		host_.getTask(tid).beginConfirmedNativeUndo(host_.historyOperationsChanged);
		session.withNativeUndo({
			auto files = json.revert_files
				? session.rewindFiles(boundary.checkpoint_uuid).then(
					(FileRewind result) => result,
					(Exception e) {
						// Same tolerance as the JSONL mechanism's --rewind-files.
						if (!e.msg.canFind("No file checkpoint found"))
							throw new Exception("File revert failed: " ~ e.msg);
						return FileRewind.init;
					})
				: resolve(FileRewind.init);
			return files.then((FileRewind rewind) {
				auto td = host_.getTask(tid);
				if (td is null)
				{
					fail("Task not found");
					return resolve();
				}
				if (!json.revert_conversation)
				{
					td.completeVerifiedNativeUndoCleanup(host_.historyOperationsChanged);
					ws.sendUndoResult(tid, rewind.output, rewind.skipped);
					return resolve();
				}
				if (host_.writableSession(tid) !is session)
				{
					td.clearNativeUndoRefusalBeforeDispatch(host_.historyOperationsChanged);
					fail("Session ended before the conversation rewind was sent");
					return resolve();
				}
				// A dispatched file rewind already began the combined operation.
				if (!json.revert_files)
				{
					try
						requireSourceAgent(td, "Undo failed");
					catch (TaskAgentUnavailable e)
					{
						td.clearNativeUndoRefusalBeforeDispatch(host_.historyOperationsChanged);
						fail("Undo failed: " ~ e.msg);
						return resolve();
					}
				}
				return session.rewindConversation(boundary.anchor, lastUserId, (string markerRow) {
					auto content = readCompleteJsonl(access.path);
					enforce(content.startsWith(snapshot.content),
						"Claude rewrote the pre-undo transcript");
					size_t end = snapshot.content.length;
					bool found;
					foreach (line; content[end .. $].splitter('\n'))
					{
						end += line.length + 1;
						if (line == markerRow)
						{
							found = true;
							break;
						}
					}
					enforce(found, "Claude rewind marker is missing from its transcript");
					auto prefix = content[0 .. end];
					auto confirmed = host_.validateHistorySnapshot(tid, access, prefix);
					HistorySnapshotBoundary active;
					enforce(!confirmed.find(boundary.anchor, active),
						"Claude rewind marker left the undo anchor active");

					trimPendingSteeringTexts(tid, confirmed);
					host_.resetSubmissionLineage(tid, Watermark.atBytes(prefix.length),
						TaskReloadReason.undo, boundary.anchor);
					host_.attachClaudeRewindPrefix(tid, prefix);
				}).then(() {
					auto task = host_.getTask(tid);
					if (task is null)
						return fail("Task not found");
					task.completeVerifiedNativeUndoCleanup(host_.historyOperationsChanged);
					ws.sendUndoResult(tid, rewind.output, rewind.skipped);
				}, (Exception e) {
					auto task = host_.getTask(tid);
					if (task is null)
						return fail(e.msg);
					if (cast(ClaudeRewindUnconfirmed) e)
					{
						task.markNativeUndoUnverified(host_.historyOperationsChanged);
						fail(e.msg ~ "; sends are blocked only in this running CyDo process");
						return;
					}
					task.clearNativeUndoRefusalBeforeDispatch(host_.historyOperationsChanged);
					fail(e.msg);
				});
			}, (Exception e) {
				if (auto task = host_.getTask(tid))
					task.clearNativeUndoRefusalBeforeDispatch(host_.historyOperationsChanged);
				fail(e.msg);
				return resolve();
			});
		}).ignoreResult();
	}

	/// Drop pending sends beyond the user boundaries retained by the cut.
	void trimPendingSteeringTexts(int tid, const ref HistorySnapshot snapshot, int firstRemovedLine = int.max)
	{
		auto td = host_.getTask(tid);
		size_t retained;
		foreach (ref entry; snapshot.boundaries)
			if (entry.boundary.kind == HistoryBoundaryKind.user && entry.firstLine < firstRemovedLine)
				retained++;
		if (retained < td.pendingSubmissions.length)
			td.pendingSubmissions.length = retained;
	}

	/// Preserve the history about to be undone as a completed "(pre-undo)"
	/// child task containing every complete row in the snapshot.
	string createUndoBackup(int tid, HistoryAccess access, string content, int lastKeptLine,
		const ref HistoryOperationLaunchContext captured)
	{
		import std.datetime : Clock;

		auto td = host_.getTask(tid);
		auto ta = access.agent;
		string sourceAgentName;
		try
			sourceAgentName = host_.historySourceAgent(td).name.require();
		catch (TaskAgentUnavailable e)
			// Publish after reconciliation resets the history lineage.
			return e.msg;
		auto destination = host_.prepareHistoryForkDestination(tid, access, captured);
		auto backup = forkTask(*host_.persistence(), tid, access, content,
			lastKeptLine, td.projectPath, td.workspace, td.title, destination,
			&ta.rewriteSessionId, &ta.historyLinesDependentOn,
			td.description, td.taskType, sourceAgentName);
		if (backup.tid >= 0)
		{
			if (td.worktreeTid > 0)
				host_.persistence().setWorktreeTid(backup.tid, td.worktreeTid);
			auto bTd = TaskData(backup.tid, td.workspace, td.projectPath, true);
			bTd.title = td.title.length > 0 ? td.title ~ " (pre-undo)" : "(pre-undo)";
			bTd.agentSessionId = backup.agentSessionId;
			bTd.parentTid = tid;
			bTd.relationType = "undo-backup";
			bTd.status = TaskStatus.completed;
			bTd.agentName = sourceAgentName;
			bTd.description = td.description;
			bTd.firstSubmissionAccepted = true;
			bTd.taskType = td.taskType;
			bTd.overrides = td.overrides;
			bTd.worktreeTid = td.worktreeTid;
			bTd.createdAt = Clock.currStdTime;
			bTd.lastActive = bTd.createdAt;
			host_.setRelationType(backup.tid, "undo-backup");
			host_.setTitle(backup.tid, bTd.title);
			host_.putTask(backup.tid, move(bTd));
			auto backupTd = host_.getTask(backup.tid);
			assert(backupTd !is null,
				"Undo backup task must exist after insertion");
			backupTd.installProcessQueue(new TaskProcessQueue(
				host_.makeProcessQueueSF(backup.tid),
				ProcessState.Dead,
			));
			backupTd.history.reset(watermarkFromPath(backup.destinationPath));
			host_.broadcastTaskCreated(TaskCreatedMessage("task_created",
				backup.tid, td.workspace, td.projectPath, tid, "undo-backup"));
			backupTd.catalogPending = false;
		}
		return null;
	}

	Promise!void performUndoExecution(MutationReplySocket ws, int tid, UndoRequest json,
		const JsonlUndoPlan plan, HistoryAccess access, ProcessLaunch capturedLiveLaunch,
		const HistorySnapshot snapshot, HistoryOperationLaunchContext destination,
		void delegate(string) onFailure = null, void delegate() onSuccess = null)
	{
		import std.algorithm : canFind;
		import std.file : append;

		auto td = host_.getTask(tid);
		if (tid < 0 || td is null)
		{
			if (onFailure !is null)
				onFailure("Task not found");
			else
				ws.sendError(tid, "Task not found");
			return resolve();
		}

		try
			requireSourceAgent(td, "Undo failed");
		catch (TaskAgentUnavailable e)
		{
			if (onFailure !is null)
				onFailure(e.msg);
			else
				ws.sendError(tid, "Undo failed: " ~ e.msg);
			return resolve();
		}
		auto ta = access.agent;
		assert(plan.mechanism == HistoryOperationMechanism.jsonl,
			"JSONL undo execution requires the JSONL mechanism");
		auto rewindLaunch = capturedLiveLaunch;
		LaunchLease freshLease;
		if (json.revert_files && rewindLaunch.nativeHistoryProfile.root.length == 0)
		{
			auto fresh = host_.prepareHistoryOperationLaunch(tid, destination);
			rewindLaunch = fresh.processLaunch;
			freshLease = fresh.lease;
		}
		void applyUndo(string rewindOutput, Nullable!FileRevertSkips skipped = Nullable!FileRevertSkips.init)
		{
			string backupFailure;
			if (json.revert_conversation)
			{
				// The lease excludes edits and other undos. The Dead hold
				// excludes agent writes, so the pre-rewind snapshot is current.
				if (plan.appendUndo.append)
					append(access.path, plan.appendUndo.marker(access.sessionId) ~ "\n");
				else
				{
					if (plan.backupLine > 0)
						backupFailure = createUndoBackup(tid, access, snapshot.content, plan.backupLine, destination);
					truncateJsonl(access.path, snapshot.content, plan.entry.firstLine, &ta.historyLinesDependentOn);
				}
				trimPendingSteeringTexts(tid, snapshot, plan.entry.firstLine);
			}

			if (onSuccess !is null)
			{
				onSuccess();
				ws.sendUndoResult(tid, rewindOutput, skipped);
			}
			else if (json.revert_conversation)
			{
				host_.invalidateJsonlLineage(tid);
				td.history.reset(watermarkFromPath(access.path));
			}

			if (onFailure is null)
				host_.emitTaskReload(tid, TaskReloadReason.undo, json.revert_conversation ? json.anchor : null);

			if (json.revert_conversation && td.agentSessionId.length > 0 && !td.processQueue.deadPending)
				resumeAfterUndo(tid);

			if (onSuccess is null)
				ws.sendUndoResult(tid, rewindOutput, skipped);
			if (backupFailure.length > 0)
				reportUnavailableSourceAgent(tid, "Undo backup failed", backupFailure);
		}

		if (!json.revert_files)
		{
			applyUndo(null);
			return resolve();
		}

		void releaseLaunch()
		{
			if (freshLease !is null)
				freshLease.release();
		}
		scope (failure) releaseLaunch();
		return ta.rewindFiles(access.sessionId, plan.entry.boundary.checkpoint_uuid, rewindLaunch)
			.then((RewindResult rewindResult) {
				releaseLaunch();
				if (rewindResult.success)
					applyUndo(rewindResult.output, rewindResult.skipped);
				else if (rewindResult.output.canFind("No file checkpoint found"))
					applyUndo(null);
				else if (onFailure !is null)
					onFailure("File revert failed: " ~ rewindResult.output);
				else
					ws.sendError(tid, "File revert failed: " ~ rewindResult.output);
			}, (Exception error) {
				releaseLaunch();
				throw error;
			}).except((Exception error) {
				if (onFailure !is null)
					onFailure(error.msg);
				else
					ws.sendError(tid, "Undo failed: " ~ error.msg);
			});
	}
}

@("Resuming after an undo keeps an active task active and surfaces its exceptions")
unittest
{
	import ae.utils.promise : reject, resolve;
	import cydo.foundation.testing : drainNextTicks;
	import std.exception : collectException;

	enum tid = 71;
	auto failure = new Exception("could not persist the resumed task");
	foreach (startRefused; [false, true])
		foreach (initialStatus; [TaskStatus.active, TaskStatus.waiting])
		{
			auto task = TaskData(tid, "local", "/tmp");
			task.status = initialStatus;
			task.installProcessQueue(new TaskProcessQueue(
				(ProcessState goal) => startRefused
					? reject!(ProcessState, Exception)(new TaskWakeFailed(new Exception("launch refused"))) : resolve(goal),
				ProcessState.Dead));
			int transitions;
			TaskMutationServiceHost host;
			host.getTask = (int id) => &task;
			host.wakeSession = (int id, TaskWakeWrite write) => task.processQueue.requestAlive(() => write(null));
			host.transitionTaskFrom = (int id, TaskStatus[] from, TaskStatus to,
				TaskNotificationChange notification) {
				transitions++;
				throw failure;
			};

			(makeTestTaskMutationService(host)).resumeAfterUndo(tid);
			auto escaped = collectException(drainNextTicks());

			bool transitionNeeded = !startRefused && initialStatus != TaskStatus.active;
			assert(transitions == (transitionNeeded ? 1 : 0));
			assert(escaped is (transitionNeeded ? failure : null));
		}
}

unittest
{
	// Browser history mutations accept the canonical boundary field only.  Keep
	// this parser test here with the mutation entry points so a compatibility
	// alias cannot silently reintroduce the retired wire name.
	auto canonical = jsonParse!WsMessage(
		`{"type":"undo_task","tid":71,"anchor":"before:t"}`);
	assert(canonical.anchor == "before:t");

	bool rejectedLegacyField;
	try
		jsonParse!WsMessage(`{"type":"undo_task","tid":71,"after_` ~ "uuid" ~ `":"line:2"}`);
	catch (Exception)
		rejectedLegacyField = true;
	assert(rejectedLegacyField);
}

@("Claude undo preview returns a client error when scratch history replay fails")
unittest
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	enum tid = 71;
	enum sessionId = "session";
	enum malformed = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"hello"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"broken","message":{"role":"assistant","content":[{"type":"text","text":"reply"}]}}` ~ "\n";
	enum collision = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"hello"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"reply","message":{"id":"prompt","role":"assistant","content":[{"type":"text","text":"reply"}]}}` ~ "\n";
	enum missingLeaf = `{"type":"user","uuid":"prompt","message":{"content":"hello"}}` ~ "\n"
		~ `{"type":"last-prompt","leafUuid":"missing","rewound":true}` ~ "\n";
	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	scope(exit) remove(path);

	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), sessionId, path);
	auto task = TaskData(tid, "local", "/tmp");
	task.agentName = "claude";
	task.agentSessionId = sessionId;

	HistoryEventPipelineHost pipelineHost;
	pipelineHost.getTask = (int value) => value == tid ? &task : null;
	pipelineHost.resolveTaskHistory = (int) => TaskHistoryResolution.access(access);
	auto pipeline = new HistoryEventPipeline(pipelineHost);

	TaskMutationServiceHost host;
	host.getTask = pipelineHost.getTask;
	host.resolveTaskHistory = pipelineHost.resolveTaskHistory;
	host.readHistorySnapshot = &pipeline.readHistorySnapshot;
	auto service = makeTestTaskMutationService(host);

	foreach (i, history; [malformed, collision, missingLeaf])
	{
		write(path, history);
		string[] replies;
		service.handleUndoTaskMsg((Data data) { replies ~= cast(string) data.toGC(); },
			WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "prompt", dry_run: true,
				revert_conversation: true, correlation_id: "malformed-history"));
		assert(replies.length == 1);
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.tid == tid);
		assert(error.operation == "undo_preview" && error.correlation_id == "malformed-history");
		auto reason = [
			"Claude assistant message ID is required [line 2, field message.id]",
			"Claude persisted history boundary anchor must be unique [line 2, field message.id]",
			"Claude rewind marker names a leaf not recorded before it: missing [line 2, field leafUuid]",
		][i];
		assert(error.message == "Undo failed: " ~ reason);
		assert(readText(path) == history);
	}
}

@("Claude undo validates active history before rewinding files")
unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;
	import cydo.agent.contract : RewindResult;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.algorithm : endsWith, startsWith;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	class RewindAgent : ClaudeCodeAgent
	{
		string file;
		override Promise!RewindResult rewindFiles(string, string, ProcessLaunch)
		{
			write(file, "rewound");
			return resolve(RewindResult(true));
		}
	}

	class RewindSession : ClaudeCodeSession
	{
		int calls;
		this() { super("true"); }
		override Promise!FileRewind rewindFiles(string)
		{
			calls++;
			return resolve(FileRewind.init);
		}
	}

	auto scratch = TestDir("mu");
	auto dir = scratch.path;
	auto path = buildPath(dir, "history.jsonl");
	auto agent = new RewindAgent;
	agent.file = buildPath(dir, "working-file");
	write(agent.file, "original");
	enum prompt = `{"type":"user","uuid":"u","message":{"content":"first"}}` ~ "\n";
	enum assistant = `{"type":"assistant","uuid":"a","parentUuid":"u","message":{"id":"M","content":[{"type":"text","text":"reply"}]}}` ~ "\n";
	enum invalid = `{"type":"assistant","uuid":"bad","parentUuid":"dead","message":{}}` ~ "\n";
	enum child = `{"type":"user","uuid":"dead","parentUuid":"a","message":{"content":"second"}}` ~ "\n";
	enum rewind = `{"type":"last-prompt","leafUuid":"a","rewound":true,"cutUuid":"dead"}` ~ "\n";
	auto profile = NativeHistoryProfile(agent.driver, dir);
	auto access = HistoryAccess(agent, profile, "session", path);
	auto task = TaskData(1, "local", dir);
	TaskMutationServiceHost host;
	host.getTask = (int) => &task;
	task.agentName = "claude";
	task.agentSessionId = access.sessionId;
	host.resolveTaskHistory = (int) => TaskHistoryResolution.access(access);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: host.getTask));
	host.readHistorySnapshot = &pipeline.readHistorySnapshot;
	auto live = new RewindSession;
	scope(exit)
	{
		live.end(EndMode.finishTurn);
		socketManager.loop();
	}
	NativeSessionState state;
	host.nativeSessionState = (int) => state;
	host.historyOwner = (int) => HistoryOwner.none;
	host.sessionForTask = (int) => state == NativeSessionState.liveReady ? live : null;
	auto service = makeTestTaskMutationService(host);

	write(path, prompt ~ assistant ~ child ~ invalid ~ rewind);
	auto snapshot = pipeline.readHistorySnapshot(1, access);
	assert(snapshot.boundaries.length == 2 && snapshot.boundaries[0].boundary.anchor == "u"
		&& snapshot.boundaries[1].boundary.anchor == "M");

	enum malformedHistory = prompt ~ assistant ~ child ~ invalid;
	write(path, malformedHistory);
	string[] replies;
	auto request = WsMessage(type: WsRequestType.undo_task, tid: 1, anchor: "u", revert_conversation: true, revert_files: true);
	foreach (sourceState; [NativeSessionState.liveReady, NativeSessionState.dead])
	{
		state = sourceState;
		service.handleUndoTaskMsg((Data data) { replies ~= cast(string) data.toGC(); }, request);
		drainNextTicks();
	}
	assert(replies.length == 2);
	foreach (reply; replies)
	{
		auto message = jsonParse!ErrorMessage(reply).message;
		assert(message.startsWith("Undo failed: Claude assistant ")
			&& message.endsWith(" [line 4, field message.id]"), message);
	}
	assert(readText(agent.file) == "original" && readText(path) == malformedHistory);
	assert(live.calls == 0 && task.nativeUndoState == NativeUndoState.idle);
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.contract : UnavailableHistory, UnavailableHistoryKind;
	import cydo.agent.contract : ActionSupport, ResourceLiveState;
	import cydo.protocol : TaskResourceKind;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("mu");
	enum tid = 71;
	auto task = TaskData(tid, "local", scratch.path);
	task.agentName = "claude";
	task.agentSessionId = "session";
	static class PreviewAgent : ClaudeCodeAgent
	{
		bool fileRevert = true;

		override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
		{
			auto caps = super.capabilities(kind, state);
			caps.file_revert = fileRevert ? ActionState.available : ActionState.unsupported;
			return caps;
		}
	}
	auto agent = new PreviewAgent;
	auto historyPath = buildPath(scratch.path, "history.jsonl");
	enum history =
		`{"type":"user","uuid":"first","message":{"content":"hello"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"first-reply-record","message":{"id":"first-reply"}}` ~ "\n"
		~ `{"type":"user","uuid":"prompt","message":{"content":"follow-up"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"assistant-record","message":{"id":"assistant"}}` ~ "\n";
	write(historyPath, history);
	scope(exit) remove(historyPath);
	string[] replies;
	int sideEffects;
	int unavailableReports;
	enum Resolution { forged, stale, checkpoint, noCheckpoint, unavailable }
	bool appendedLater;
	enum appended = `{"type":"user","uuid":"later","message":{"content":"later prompt"}}` ~ "\n";
	Resolution resolution;

	TaskMutationServiceHost host;

	host.getTask = (int value) => value == tid ? &task : null;
	host.historySourceAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
	host.sessionForTask = (int) => null;
	host.historyOwner = (int) => HistoryOwner.none;
	host.nativeSessionState = (int) => NativeSessionState.dead;
	host.resolveTaskHistory = (int) {
		if (resolution == Resolution.unavailable)
			return TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.context, "claude", task.agentSessionId,
				"History file is missing"));
		return TaskHistoryResolution.access(HistoryAccess(
			agent, NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId,
			historyPath));
	};
	host.reportUnavailableHistory = (int value, const ref TaskHistoryResolution result) {
		assert(value == tid && result.kind == TaskHistoryResolutionKind.unavailable);
		assert(replies.length == 1, "Reply must precede the unavailable history report");
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.tid == tid
			&& error.message == "UUID not found in task history"
			&& error.operation == "undo_preview" && error.correlation_id == "unavailable-history");
		unavailableReports++;
	};
	host.invalidateJsonlLineage = (int) { sideEffects++; assert(false); };
	host.emitTaskReload = (int, TaskReloadReason, string) { sideEffects++; assert(false); };
	host.transitionTaskFrom = (int, TaskStatus[], TaskStatus, TaskNotificationChange) {
		sideEffects++; assert(false);
	};

	host.holdTaskDead = (int, Promise!void delegate(), EndMode) { sideEffects++; assert(false); return Promise!void.init; };
	host.readHistorySnapshot = (int, HistoryAccess) {
		switch (resolution)
		{
			case Resolution.checkpoint:
				auto content = readText(historyPath);
				auto boundaries = [
					HistorySnapshotBoundary(HistoryBoundary("prompt", HistoryBoundaryKind.user, "prompt"), false, 3, 3),
					HistorySnapshotBoundary(HistoryBoundary("assistant", HistoryBoundaryKind.agent_turn), false, 4, 4),
				];
				if (appendedLater)
					boundaries ~= HistorySnapshotBoundary(HistoryBoundary("later", HistoryBoundaryKind.user), false, 5, 5);
				return HistorySnapshot(content, null, boundaries);
			case Resolution.noCheckpoint:
				return HistorySnapshot(history, null, [HistorySnapshotBoundary(HistoryBoundary("assistant", HistoryBoundaryKind.agent_turn), false, 4, 4)]);
			default:
				return HistorySnapshot.init;
		}
	};

	auto service = makeTestTaskMutationService(host);
	void delegate(Data) reply = (Data data) { replies ~= cast(string) data.toGC(); };

	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid + 1,
		anchor: "prompt", dry_run: true, revert_conversation: true, correlation_id: "missing-task"));
	assert(replies.length == 1);
	auto missing = jsonParse!ErrorMessage(replies[0]);
	assert(missing.type == "error" && missing.tid == tid + 1 && missing.message == "Task not found"
		&& missing.operation == "undo_preview" && missing.correlation_id == "missing-task");
	assert(sideEffects == 0);
	replies = null;

	resolution = Resolution.unavailable;
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "prompt", dry_run: true, revert_conversation: true,
		correlation_id: "unavailable-history"));
	assert(unavailableReports == 1 && replies.length == 1);
	replies = null;

	foreach (dryRun; [true, false])
	{
		resolution = Resolution.forged;
		service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
			anchor: "line:999999", dry_run: dryRun,
			revert_conversation: true));
	}
	assert(replies.length == 2);
	assert(sideEffects == 0);

	// A syntactically plausible line anchor which was invalidated by rollback is
	// rejected by fresh resolution before either preview or execution can mutate.
	foreach (dryRun; [true, false])
	{
		resolution = Resolution.stale;
		service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
			anchor: "line:4", dry_run: dryRun, revert_conversation: true));
	}
	assert(replies.length == 4);
	assert(sideEffects == 0);

	replies = null;
	resolution = Resolution.checkpoint;
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "prompt", dry_run: true, revert_conversation: true, correlation_id: "preview-prompt"));
	assert(replies == [
		`{"type":"undo_preview","tid":71,"correlation_id":"preview-prompt","messages_removed":2,"count_unit":"history_entries","can_revert_files":true,"scope":"2 47c2ef2bf7e56af9467b3d3a868153eb8aded1a84bc91f9fd496de1d518acceb"}`
	]);
	assert(sideEffects == 0 && readText(historyPath) == history);

	auto previewScope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
	replies = null;
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "prompt", dry_run: true, revert_conversation: true));
	assert(replies.length == 1 && jsonParse!UndoPreviewMessage(replies[0]).scope_ == previewScope);

	foreach (expected; [null, previewScope])
	{
		appendedLater = expected !is null;
		auto current = appendedLater ? history ~ appended : history;
		write(historyPath, current);
		replies = null;
		service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
			anchor: "prompt", revert_conversation: true, expected_scope: expected));
		assert(replies.length == 1);
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.tid == tid
			&& error.message == "The conversation changed since Undo was opened. Open Undo again to review what will be removed.");
		assert(sideEffects == 0 && readText(historyPath) == current);
	}
	import std.algorithm : canFind;
	import std.array : replace;

	auto edited = history.replace("follow-up", "edited");
	write(historyPath, edited);
	appendedLater = false;
	replies = null;
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "prompt", revert_conversation: true, expected_scope: previewScope));
	assert(replies.length == 1 && jsonParse!ErrorMessage(replies[0]).message.canFind("changed since Undo was opened"));
	assert(sideEffects == 0 && readText(historyPath) == edited);
	replies = null;
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "prompt", dry_run: true, revert_conversation: true));
	auto editedPreview = jsonParse!UndoPreviewMessage(replies[0]);
	assert(editedPreview.messages_removed == 2 && editedPreview.scope_ != previewScope);
	write(historyPath, edited ~ `{"type":"summary","summary":"untallied"}` ~ "\n");
	replies = null;
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "prompt", dry_run: true, revert_conversation: true));
	assert(jsonParse!UndoPreviewMessage(replies[0]).scope_ == editedPreview.scope_);
	write(historyPath, history);

	replies = null;
	resolution = Resolution.noCheckpoint;
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "assistant", dry_run: true, revert_conversation: true, correlation_id: "preview-assistant"));
	assert(replies == [
		`{"type":"undo_preview","tid":71,"correlation_id":"preview-assistant","messages_removed":1,"count_unit":"history_entries","can_revert_files":false,"scope":"1 53dd89350c0384452ff39b09fe905b2c08729013bd2239f142f5afbcace71a7c"}`
	]);
	assert(sideEffects == 0 && readText(historyPath) == history);

	auto assistantScope = jsonParse!UndoPreviewMessage(replies[0]).scope_;

	// Either a missing checkpoint or a missing task capability prevents file rewind.
	foreach (hasCheckpoint; [false, true])
	{
		replies = null;
		resolution = hasCheckpoint ? Resolution.checkpoint : Resolution.noCheckpoint;
		agent.fileRevert = !hasCheckpoint;
		foreach (dryRun; [true, false])
		{
			service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
				anchor: hasCheckpoint ? "prompt" : "assistant", dry_run: dryRun,
				revert_conversation: true, revert_files: true,
				expected_scope: hasCheckpoint ? previewScope : assistantScope,
				correlation_id: dryRun ? "refused-preview" : "refused-confirmation"));
			drainNextTicks();
		}
		assert(replies.length == 2);
		foreach (i, refusal; replies)
		{
			auto error = jsonParse!ErrorMessage(refusal);
			assert(error.type == "error" && error.tid == tid);
			assert(error.message == "File revert is unavailable for this history boundary");
			assert(error.operation == (i == 0 ? "undo_preview" : "undo"));
			assert(error.correlation_id == (i == 0 ? "refused-preview" : "refused-confirmation"));
		}
	}
	replies = null;
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid,
		anchor: "prompt", dry_run: true, revert_conversation: true, correlation_id: "preview-no-capability"));
	assert(replies.length == 1);
	auto noCapability = jsonParse!UndoPreviewMessage(replies[0]);
	assert(noCapability.correlation_id == "preview-no-capability"
		&& noCapability.messages_removed == 2 && !noCapability.can_revert_files
		&& noCapability.scope_ == previewScope);
	assert(sideEffects == 0 && readText(historyPath) == history);
}

@("JSONL undo reloads with an anchor only after truncating history")
unittest
{
	import ae.utils.promise : reject, resolve;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.array : replace;
	import std.file : write;
	import std.path : buildPath;

	enum Scenario { stopped, fallback, stoppedNoRewind, fallbackNoRewind, stopFailed }
	foreach (scenario; [Scenario.stopped, Scenario.fallback, Scenario.stoppedNoRewind,
		Scenario.fallbackNoRewind, Scenario.stopFailed])
	{
		auto live = scenario == Scenario.fallback || scenario == Scenario.fallbackNoRewind
			|| scenario == Scenario.stopFailed;
		auto rewind = scenario == Scenario.stopped || scenario == Scenario.fallback
			|| scenario == Scenario.stopFailed;
		auto failed = scenario == Scenario.stopFailed;
		auto scratch = TestDir("mu");
		auto root = scratch.path;
		auto sourcePath = buildPath(root, "adopted-session.jsonl");
		auto destination = HistoryForkDestination("backup-session", buildPath(root, "backup-session.jsonl"));
		enum retained =
			`{"type":"user","uuid":"first","sessionId":"adopted-session","message":{"role":"user","content":"first turn"}}` ~ "\n";
		enum history = retained
			~ `{"type":"user","uuid":"prompt","sessionId":"adopted-session","message":{"role":"user","content":"hello"}}` ~ "\n"
			~ `{"type":"assistant","uuid":"reply-record","parentUuid":"prompt","sessionId":"adopted-session","message":{"id":"reply","role":"assistant","content":[{"type":"text","text":"hello back"}]}}` ~ "\n";
		write(sourcePath, history);

		auto persistence = Persistence(":memory:", Durability.fast);
		auto tid = persistence.createTask("", root);
		persistence.setAgentSessionId(tid, "adopted-session");
		persistence.setTitle(tid, "Adopted conversation");
		persistence.setStatus(tid, "importable");
		persistence.promoteImportableTask(tid, "local");
		auto task = TaskData(tid, "local", root);
		task.agentSessionId = "adopted-session";
		task.title = "Adopted conversation";
		task.status = live ? TaskStatus.active : TaskStatus.completed;
		task.installProcessQueue(new TaskProcessQueue((ProcessState goal) => resolve(goal),
			live ? ProcessState.Alive : ProcessState.Dead));
		assert(task.description is null);

		TaskData backup;
		TaskMutationServiceHost host;
		host.getTask = (int id) => id == tid ? &task : (id == backup.tid ? &backup : null);
		host.putTask = (int id, TaskData data) { move(data, backup); };
		host.persistence = () => &persistence;
		host.prepareHistoryForkDestination = (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) => destination;
		host.setTitle = (int id, string title) { persistence.setTitle(id, title); };
		host.setRelationType = (int id, string relation) { persistence.setRelationType(id, relation); };
		host.makeProcessQueueSF = (int) => (ProcessState state) => resolve(state);
		host.broadcastTaskCreated = (TaskCreatedMessage) {};

		Agent agent = new ClaudeCodeAgent();
		auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, root),
			task.agentSessionId, sourcePath);
		host.historySourceAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
		host.sessionForTask = (int) => null;
		host.historyOwner = (int) => live ? HistoryOwner.unbound : HistoryOwner.none;
		host.nativeSessionState = (int) => live ? NativeSessionState.liveBusy : NativeSessionState.dead;
		host.resolveTaskHistory = (int) => TaskHistoryResolution.access(access);
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: host.getTask));
		host.readHistorySnapshot = &pipeline.readHistorySnapshot;
		host.holdTaskDead = (int, Promise!void delegate() granted, EndMode) =>
			failed ? reject!void(new Exception("test stop failure")) : task.processQueue.requestDead(granted);
		host.wakeSession = (int, TaskWakeWrite write) => write(null);

		host.invalidateJsonlLineage = (int) {};
		host.transitionTaskFrom = (int, TaskStatus[], TaskStatus, TaskNotificationChange) {};

		string[] anchors;
		host.emitTaskReload = (int id, TaskReloadReason reason, string anchor) {
			assert(id == tid && reason == TaskReloadReason.undo);
			anchors ~= anchor;
		};
		string[] replies;
		auto service = makeTestTaskMutationService(host);
		auto ws = MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); });
		auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "prompt", revert_conversation: rewind);
		auto previewRequest = request;
		previewRequest.dry_run = true;
		service.handleUndoTaskMsg((Data data) => ws.send(data), previewRequest);
		assert(replies.length == 1);
		request.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
		replies = null;
		service.handleUndoTaskMsg((Data data) => ws.send(data), request);
		drainNextTicks();
		assert(anchors == [rewind && !failed ? "prompt" : null]);
		assert(replies.length == 1);
		if (failed)
			assert(jsonParse!ErrorMessage(replies[0]).message == "test stop failure");
		else
			assert(jsonParse!UndoResultMessage(replies[0]).type == "undo_result");

		if (!rewind || failed)
		{
			assert(persistence.loadTasks().length == 1);
			assert(readText(sourcePath) == history);
			continue;
		}

		auto rows = persistence.loadTasks();
		assert(rows.length == 2);
		assert(backup.tid > 0 && backup.tid != tid);
		foreach (row; rows)
		{
			if (row.tid == tid)
				continue;
			assert(row.tid == backup.tid && row.parentTid == tid);
			assert(row.agentSessionId == destination.sessionId);
			assert(row.title == "Adopted conversation (pre-undo)");
			assert(row.relationType == "undo-backup" && row.status == "completed");
			assert(row.description == "");
		}
		assert(readText(destination.path) == history.replace("adopted-session", "backup-session"));
		assert(readText(sourcePath) == retained);
	}
}

unittest
{
	import cydo.foundation.json : JSONFragment;
	import cydo.agent.drivers.codex.history : CodexHistoryMode;
	import cydo.domain.storage.persistence : LoadedHistory;
	import cydo.protocol : TaskEventEnvelope, UnconfirmedUserEventEnvelope;

	enum tid = 72;
	auto pending = UnconfirmedUserEventEnvelope(tid, JSONFragment(
		`{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg","text":"pending prompt","content":[{"type":"text","text":"pending prompt","event":{"type":"item/delta","item_id":"nested"}}],"pending":true,"history_boundary":{"anchor":"before:pending","kind":"user"}}`),
		"pending-nonce");
	auto canonical = TaskEventEnvelope(tid, 0, JSONFragment(
		`{"type":"item/started","item_type":"user_message","history_boundary":{"anchor":"before:t1","kind":"user"}}`));
	LoadedHistory loaded;
	loaded.history ~= Data(toJson(pending).representation);
	loaded.history ~= Data(toJson(canonical).representation);
	loaded.rawSource = [null, null];
	loaded.sourceLine = [0, 0];

	HistoryStore history;
	history.reset(Watermark.driverServed());
	history.completeDriverLoad(history.beginDriverLoad(), move(loaded), CodexHistoryMode.paginated,
		null, ["earlier", "t1", "compact"]);

	HistoryBoundary boundary;
	bool opensConversation;
	size_t matchedSeq;
	assert(TaskMutationService.resolveLoadedBoundary(history, "before:t1", boundary,
		opensConversation, matchedSeq));
	assert(boundary.anchor == "before:t1" && boundary.kind == HistoryBoundaryKind.user);
	assert(opensConversation);
	assert(matchedSeq == 1);
	assert(TaskMutationService.codexNativeTurnsFrom(history, 0) == ["t1"]);

	int count;
	bool bound;
	auto scopeBeforeFailure = TaskMutationService.codexUndoScope(history, matchedSeq, null, count, bound);
	assert(bound && count == 1);
	assert(scopeBeforeFailure == TaskMutationService.undoScope(1, ["t1", "compact"]));
	history.noteLiveNativeTurn("failed");
	history.noteLiveNativeTurn("failed");
	auto scopeAfterFailure = TaskMutationService.codexUndoScope(history, matchedSeq, null, count, bound);
	assert(bound && count == 1);
	assert(scopeAfterFailure == TaskMutationService.undoScope(1, ["t1", "compact", "failed"]));
}

@("Antigravity undo scope counts each user row and root reply once")
unittest
{
	import cydo.foundation.json : JSONFragment;
	import cydo.protocol : TaskEventEnvelope;

	HistoryStore history;
	history.reset(Watermark.none());
	void append(string row)
	{
		history.appendLive(Data(toJson(TaskEventEnvelope(1, 0, JSONFragment(row))).representation), null);
	}

	int count;
	bool bound;
	string previous;
	// Appends a row and checks whether it changes what Undo would remove.
	void expect(bool counted, string row)
	{
		const before = count;
		append(row);
		auto current = TaskMutationService.agyUndoScope(history, 0, null, count, bound);
		assert(bound);
		assert(count == before + counted, row);
		assert((current != previous) == counted, row);
		previous = current;
	}

	enum toolStarted = `{"type":"item/started","item_type":"tool_use","item_id":"tool"}`;
	enum intermediateStop = `{"type":"turn/stop"}`;
	enum toolResult = `{"type":"item/result","item_id":"tool"}`;
	// Rows after a native subagent launch and tool-only turns carry no ID.
	enum rootReply = `{"type":"turn/stop","ends_root_turn":true}`;
	enum user = `{"type":"item/started","item_type":"user_message"}`;

	// Native subagent launch: its root reply has no history boundary.
	expect(true, `{"type":"item/started","item_type":"user_message","uuid":"before:step-1",`
		~ `"history_boundary":{"anchor":"before:step-1","kind":"user"}}`);
	expect(false, toolStarted);
	expect(false, intermediateStop);
	expect(false, toolResult);
	expect(true, rootReply);
	// Two tool-only turns without IDs.
	foreach (turn; 0 .. 2)
	{
		expect(true, user);
		expect(false, toolStarted);
		expect(false, intermediateStop);
		expect(true, rootReply);
	}
	// A steer followed by cancellation.
	expect(true, user);
	expect(false, intermediateStop);
	expect(true, user);
	expect(true, rootReply);
	// A reply that does have a fork boundary is still one message.
	expect(true, user);
	expect(true, `{"type":"turn/stop","ends_root_turn":true,"uuid":"through:step-9",`
		~ `"history_boundary":{"anchor":"through:step-9","kind":"agent_turn"}}`);
}

// Codex fork and undo address the boundaries of the task's loaded history.
unittest
{
	import core.exception : AssertError;
	import std.algorithm : canFind, move, startsWith;
	import std.conv : to;
	import std.exception : assertThrown;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.process : thisProcessID;

	import cydo.foundation.json : JSONFragment, JSONPartial;
	import ae.utils.promise : resolve;

	import cydo.agent.contract : SessionConfig;
	import cydo.agent.drivers.codex : AppServerProcess, CodexForkSourceOwner,
		ThreadForkOutcome, makeUnattachedCodexSessionForTest;
	import cydo.agent.drivers.codex.history : CodexHistoryMode;
	import cydo.agent.session : ResourceSessionCallbacks, TaskWakeFailed;
	import cydo.domain.storage.persistence : LoadedHistory;
	import cydo.domain.task_types.catalog : TaskTypeCatalog;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : TaskEventEnvelope, TranslatedEvent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : DeferredExitTestAgent, TaskSessionRunner, TaskSessionRunnerHost;

	enum tid = 72;

	static class StubCodexSession : CodexSession
	{
		bool idle = true;
		bool closed;
		bool throwOnRevert;

		override @property bool alive() { return !closed; }
		override void end(EndMode mode)
		{
			closed = true;
			super.end(mode);
		}
		string[] reverts;
		Promise!void revert;

		this(AppServerProcess server, int tid, SessionConfig config, string systemKeyword)
		{
			super(server, tid, config, systemKeyword);
		}

		override @property bool threadIdle()
		{
			return idle;
		}

		override Promise!void revertThread(string beforeTurnId, void delegate() onDispatched = null)
		{
			if (throwOnRevert)
				throw new Exception("revert dispatch failed");
			reverts ~= beforeTurnId;
			if (onDispatched !is null)
				onDispatched();
			revert = new Promise!void;
			return revert;
		}
	}

	StubCodexSession makeSession()
	{
		void delegate(int) confirmedExit;
		return makeUnattachedCodexSessionForTest!StubCodexSession(tid, SessionConfig.init, confirmedExit);
	}

	static class StubCodexAgent : CodexAgent
	{
		CodexSession backupOwner;
		Promise!ThreadForkOutcome backup;

		override Promise!ThreadForkOutcome forkSession(CodexSession forkOwner, int childTid,
			string sourceThreadId, string turnId, HistoryBoundaryKind boundaryKind,
			ProcessLaunch childLaunch, SessionConfig childConfig)
		{
			assert(forkOwner is backupOwner && sourceThreadId == "thread");
			assert(turnId is null && boundaryKind == HistoryBoundaryKind.agent_turn);
			assert(backup is null);
			backup = new Promise!ThreadForkOutcome;
			return backup;
		}
	}

	auto agent = new StubCodexAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(agent.driver, "/unused-profile"), "thread");
	auto task = TaskData(tid, "local", "/tmp");
	task.agentName = "codex";
	task.agentSessionId = "thread";
	task.description = "Codex undo source";
	ubyte mode = CodexHistoryMode.paginated;
	void loadHistory(bool firstUserAnchored = true)
	{
		task.history.reset(Watermark.driverServed());
		LoadedHistory loaded;
		foreach (event; [
			firstUserAnchored
				? `{"type":"item/started","item_type":"user_message","history_boundary":{"anchor":"before:t1","kind":"user"}}`
				: `{"type":"item/started","item_type":"user_message"}`,
			`{"type":"turn/stop","history_boundary":{"anchor":"through:t1","kind":"agent_turn"}}`,
			`{"type":"item/started","item_type":"user_message","item_id":"u2","content":[{"type":"text","text":"second prompt"}],"history_boundary":{"anchor":"before:t2","kind":"user"}}`,
			`{"type":"item/started","item_type":"user_message"}`,
			`{"type":"turn/stop","history_boundary":{"anchor":"through:t2","kind":"agent_turn"}}`,
		])
		{
			loaded.history ~= Data(toJson(TaskEventEnvelope(tid, 0,
				JSONFragment(event))).representation);
			loaded.rawSource ~= null;
			loaded.sourceLine ~= 0;
		}
		task.history.completeDriverLoad(task.history.beginDriverLoad(), move(loaded), mode);
	}
	loadHistory();
	assert(assertHistoryScanCandidatesMatchParse(task.history).boundaries == 4);
	TaskMutationService.assertLoadedBoundaryLookupMatchesParse(task.history);

	HistoryBoundary boundary;
	bool opensConversation;
	size_t matchedSeq;
	assert(TaskMutationService.resolveLoadedBoundary(task.history, "before:t1", boundary,
		opensConversation, matchedSeq));
	assert(boundary.kind == HistoryBoundaryKind.user && opensConversation);
	assert(TaskMutationService.codexNativeTurnsFrom(task.history, matchedSeq) == ["t1", "t2"]);
	task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0, JSONFragment(
		`{"type":"turn/stop","history_boundary":{"anchor":"through:t3","kind":"agent_turn"}}`))).representation), null);
	assert(assertHistoryScanCandidatesMatchParse(task.history).boundaries == 5);
	TaskMutationService.assertLoadedBoundaryLookupMatchesParse(task.history);
	assert(TaskMutationService.codexNativeTurnsFrom(task.history, matchedSeq) == ["t1", "t2", "t3"]);
	assert(TaskMutationService.resolveLoadedBoundary(task.history, "before:t2", boundary,
		opensConversation, matchedSeq));
	assert(!opensConversation);
	assert(TaskMutationService.resolveLoadedBoundary(task.history, "through:t2", boundary,
		opensConversation, matchedSeq));
	assert(boundary.kind == HistoryBoundaryKind.agent_turn);
	foreach (forged; ["", "before:t3", "through:t", "line:2"])
		assert(!TaskMutationService.resolveLoadedBoundary(task.history, forged, boundary,
			opensConversation, matchedSeq));

	loadHistory(false);
	assert(TaskMutationService.resolveLoadedBoundary(task.history, "before:t2", boundary,
		opensConversation, matchedSeq));
	assert(!opensConversation);
	loadHistory();

	auto session = makeSession();
	bool alive = true;
	string[] replies;
	string[] effects;
	TaskMutationServiceHost host;

	host.getTask = (int value) => value == tid ? &task : null;
	bool sourceAvailable = true;
	string expectedDiagnostic = "Undo failed";
	host.historySourceAgent = (const TaskData* task) =>
		testTaskAgent(task.agentName, sourceAvailable ? agent : null);
	host.appendTaskDiagnostic = (int id, string subject, string message, TaskDiagnosticSeverity severity) {
		assert(id == tid && subject == expectedDiagnostic && !sourceAvailable);
		assert(message == "Unknown configured agent: " ~ task.agentName);
	};
	host.sessionForTask = (int) => alive ? session : null;
	host.writableSession = host.sessionForTask;
	host.historyOwner = (int) => alive ? HistoryOwner.bound : HistoryOwner.none;
	host.resolveTaskHistory = (int) => TaskHistoryResolution.access(access);
	host.whenHistoryLoaded = (int, void delegate() ready, void delegate(string) fail) {
		assert(task.history.isLoaded);
		try ready();
		catch (Exception e) fail(e.msg);
	};
	host.servedHistoryMode = (int) => mode;
	bool observeSettlement, throwAfterReset;
	ulong generationBeforeUndo;
	host.historyOperationsChanged = (int) {
		if (!observeSettlement)
			return;
		effects ~= "history operations";
		if (throwAfterReset && task.history.generation > generationBeforeUndo)
		{
			throwAfterReset = false;
			throw new Exception("history publication failed");
		}
	};
	host.nativeSessionState = (int) => !alive ? NativeSessionState.dead
		: session.idle ? NativeSessionState.liveReady : NativeSessionState.liveBusy;
	string expectedUndoAnchor;
	host.emitTaskReload = (int, TaskReloadReason reason, string anchor) {
		assert(reason == TaskReloadReason.undo);
		assert(anchor == expectedUndoAnchor);
		if (observeSettlement)
			assert(task.history.generation > generationBeforeUndo
				&& !task.history.isLoaded && task.history.isDriverServed);
		effects ~= "reload";
	};
	bool expectResume, rejectStop;
	Promise!ProcessState stopped;
	Promise!void stopFailure;
	host.requestTaskDead = (int id, void delegate() granted, EndMode mode) {
		assert(mode == EndMode.cancelTurn);
		if (task.undoStopInProgress)
			effects ~= "cancel";
		return rejectStop ? stopFailure : task.processQueue.requestDead(granted);
	};
	host.wakeSession = (int id, TaskWakeWrite write) =>
		task.processQueue.requestAlive(() => write(session));
	host.transitionTaskFrom = (int, TaskStatus[], TaskStatus, TaskNotificationChange) {};

	auto privateSession = makeSession();
	auto owner = new CodexForkSourceOwner(privateSession, access.sessionId);
	auto operation = new CodexForkSourceOperation(ProcessLaunch.init);
	operation.attachOwner(owner);
	host.captureNativeHistorySource = (int, const ref HistoryAccess, HistoryOperationLaunchContext, GitMetadataSource) =>
		NativeHistorySource.init;
	bool openFails, backupDestinationFails;
	host.admitTaskAction = (int value, TaskAction action) {
		assert(value == tid);
		auto decision = TaskActionDecision(action, launchTid: tid, sourceProfile: access.profile,
			inPlace: action == TaskAction.undo && alive && session.threadIdle);
		decision.destination.history.profile = access.profile;
		if (backupDestinationFails)
			decision.refusal = TaskRefusal(TaskRefusal.Kind.destination, "backup destination unavailable");
		return decision;
	};
	host.openCodexForkSourceOperation = (int value, const ref HistoryAccess source,
		NativeHistorySource context) {
		assert(!alive && value == tid && source.sessionId == access.sessionId);
		if (openFails)
			throw new Exception("operation open failed");
		return operation;
	};
	auto service = makeTestTaskMutationService(host);
	void delegate(Data) reply = (Data data) { replies ~= cast(string) data.toGC(); };
	WsMessage undo(string anchor, bool dryRun = false, string scope_ = null) => WsMessage(type: WsRequestType.undo_task,
		tid: tid, anchor: anchor, dry_run: dryRun, revert_conversation: true, expected_scope: scope_,
		correlation_id: dryRun ? "preview-codex" : "undo-codex");
	import cydo.foundation.testing : drainNextTicks;

	// A forged anchor, an anchor Codex does not undo at, and a legacy thread
	// are refused before anything happens.
	foreach (refused; ["before:t3", "line:2", "through:t2"])
	{
		service.handleUndoTaskMsg(reply, undo(refused));
		service.handleUndoTaskMsg(reply, undo(refused, true));
	}
	mode = CodexHistoryMode.legacy;
	service.handleUndoTaskMsg(reply, undo("before:t2"));
	drainNextTicks();
	mode = CodexHistoryMode.paginated;
	assert(replies.length == 7);
	foreach (i, refusal; replies)
	{
		auto error = jsonParse!ErrorMessage(refusal);
		assert(error.message == "UUID not found in task history");
		assert(error.operation == (i % 2 == 1 ? "undo_preview" : "undo"));
		assert(error.correlation_id == (i % 2 == 1 ? "preview-codex" : "undo-codex"));
	}
	assert(effects.length == 0 && session.reverts.length == 0 && task.history.isLoaded
		&& task.historyOperations == 0);
	// The preview counts the turns the undo removes.
	replies = null;
	service.handleUndoTaskMsg(reply, undo("before:t1", true));
	assert(replies == [
		`{"type":"undo_preview","tid":72,"correlation_id":"preview-codex","messages_removed":2,"count_unit":"codex_turns","can_revert_files":false,"scope":"2 101ad54f23e31be931e5d084f47b964f514a58d44ee3298f7c09202b8320117b"}`
	]);
	assert(effects.length == 0 && session.reverts.length == 0);

	UndoPreviewMessage previewAt(string anchor)
	{
		replies = null;
		service.handleUndoTaskMsg(reply, undo(anchor, true));
		assert(replies.length == 1 && task.historyOperations == 0);
		return jsonParse!UndoPreviewMessage(replies[0]);
	}

	auto firstScope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
	assert(previewAt("before:t1").scope_ == firstScope);
	auto originalPreview = previewAt("before:t2");

	void assertScopeRefused(string expected)
	{
		replies = null;
		service.handleUndoTaskMsg(reply, undo("before:t2", false, expected));
		drainNextTicks();
		assert(replies.length == 1);
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.tid == tid
			&& error.message == "The conversation changed since Undo was opened. Open Undo again to review what will be removed.");
		assert(effects.length == 0 && session.reverts.length == 0
			&& task.nativeUndoState == NativeUndoState.idle);
	}

	// A count match alone does not identify the native turn.
	assert(originalPreview.messages_removed == 1);
	assertScopeRefused("1 465c49ce69b998fd4f6d15bd24f74a9e9fc651f4902cbafb055252008e2d66f7");

	// Both stopped-operation startup and child materialization can fail
	// while a confirmed undo holds the backup claim.
	enum StoppedBackup { openFailure, destinationFailure, refusal }
	foreach (failure; [StoppedBackup.openFailure, StoppedBackup.destinationFailure, StoppedBackup.refusal])
	{
		replies = null;
		alive = false;
		task.status = TaskStatus.completed;
		const generation = task.history.generation;
		openFails = failure == StoppedBackup.openFailure;
		backupDestinationFails = failure == StoppedBackup.destinationFailure;
		auto backupHost = host;
		backupHost.historyOperationsChanged = (int) {
			if (task.nativeUndoState == NativeUndoState.backingUp && failure == StoppedBackup.refusal)
				sourceAvailable = false;
		};
		expectedDiagnostic = "Undo failed: pre-undo backup";
		auto request = undo("before:t2", false, originalPreview.scope_);
		request.correlation_id = "confirm-codex";
		makeTestTaskMutationService(backupHost).handleUndoTaskMsg(reply, request);
		drainNextTicks();
		backupDestinationFails = false;
		assert(task.nativeUndoState == NativeUndoState.idle && !task.undoStopInProgress
			&& task.applyCodexUndoStopStatus is null && task.status == TaskStatus.completed);
		assert(effects.length == 0 && task.history.isLoaded && task.history.generation == generation);
		assert(replies.length == 1, toJson(replies));
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.tid == tid && error.operation == "undo"
			&& error.correlation_id == request.correlation_id);
		string reason;
		final switch (failure)
		{
		case StoppedBackup.openFailure: reason = "Undo failed: pre-undo backup: operation open failed"; break;
		case StoppedBackup.destinationFailure: reason = "backup destination unavailable"; break;
		case StoppedBackup.refusal: reason = "Undo failed: pre-undo backup: Unknown configured agent: codex"; break;
		}
		assert(error.message == reason, replies[0]);
		sourceAvailable = true;
		assert(session.reverts.length == 0 && privateSession.reverts.length == 0);
	}

	alive = true;

	enum Kind { live, stopped, busy }
	enum unavailable = "Unknown configured agent: codex";

	// Lose the source agent after confirmation, before materializing the backup
	// with the still-writable busy owner.
	auto liveBackupHost = host;
	liveBackupHost.historyOperationsChanged = (int) {
		if (task.nativeUndoState == NativeUndoState.backingUp)
			sourceAvailable = false;
	};
	session.idle = false;
	task.status = TaskStatus.active;
	expectedDiagnostic = "Undo failed: pre-undo backup";
	const liveBackupGeneration = task.history.generation;
	replies = null;
	makeTestTaskMutationService(liveBackupHost).handleUndoTaskMsg(reply,
		undo("before:t2", false, originalPreview.scope_));
	drainNextTicks();
	assert(replies.length == 1 && jsonParse!ErrorMessage(replies[0]).message
		== "Undo failed: pre-undo backup: " ~ unavailable);
	assert(effects.length == 0 && session.reverts.length == 0);
	assert(task.history.isLoaded && task.history.generation == liveBackupGeneration);
	assert(task.nativeUndoState == NativeUndoState.idle && !task.undoStopInProgress
		&& task.applyCodexUndoStopStatus is null && task.status == TaskStatus.active);
	expectedDiagnostic = "Undo failed";
	enum Outcome { verified, rejected, exited, closed, dispatchFailure,
		openFailure, routeFailure, stopFailure, openRefusal, dispatchRefusal,
		publicationThrows, killedThenVerified }

	@JSONPartial struct ReplyType { string type; }
	void replyInOrder(Data data)
	{
		if (expectResume)
			assert(task.processQueue.alivePending);
		reply(data);
		effects ~= "reply:" ~ jsonParse!ReplyType(replies[$-1]).type;
	}

	foreach (row; [
		Kind.live: [Outcome.verified, Outcome.rejected, Outcome.exited, Outcome.closed,
			Outcome.dispatchFailure],
		Kind.stopped: [Outcome.verified, Outcome.rejected, Outcome.openFailure,
			Outcome.routeFailure, Outcome.openRefusal, Outcome.dispatchRefusal],
		Kind.busy: [Outcome.verified, Outcome.rejected, Outcome.routeFailure,
			Outcome.stopFailure, Outcome.openRefusal, Outcome.dispatchRefusal,
			Outcome.publicationThrows, Outcome.killedThenVerified],
	].byKeyValue)
	foreach (outcome; row.value)
	{
		auto kind = row.key;
		bool live = kind == Kind.live;
		bool busy = kind == Kind.busy;
		bool killed = outcome == Outcome.killedThenVerified;
		bool verified = outcome == Outcome.verified || killed;
		bool publicationThrows = outcome == Outcome.publicationThrows;
		bool reset = verified || outcome == Outcome.rejected
			|| outcome == Outcome.exited || outcome == Outcome.closed || publicationThrows;
		bool successfulReply = verified && !publicationThrows;
		bool stopExited = busy && outcome != Outcome.stopFailure;
		sourceAvailable = true;
		expectedUndoAnchor = verified || publicationThrows ? "anchor" : null;
		auto scenario = toJson(kind) ~ " " ~ toJson(outcome);
		loadHistory();
		generationBeforeUndo = task.history.generation;
		task.status = kind == Kind.stopped ? TaskStatus.completed : TaskStatus.active;
		alive = kind != Kind.stopped;
		session = makeSession();
		privateSession = makeSession();
		owner = new CodexForkSourceOwner(privateSession, access.sessionId);
		operation = new CodexForkSourceOperation(ProcessLaunch.init);
		operation.attachOwner(owner);
		openFails = outcome == Outcome.openFailure;
		expectResume = busy && verified && !killed;
		task.sessionKilled = false;
		task.wasKilledByUser = false;
		rejectStop = outcome == Outcome.stopFailure;
		replies = null;
		effects = null;

		stopped = new Promise!ProcessState;
		stopFailure = new Promise!void;
		task.installProcessQueue(new TaskProcessQueue((ProcessState goal) {
			if (goal == ProcessState.Alive)
			{
				assert(expectResume, "failed undo requested a resume");
				return resolve(ProcessState.Alive);
			}
			if (busy)
				return stopped;
			if (alive)
				session.end(EndMode.finishTurn);
			return resolve(ProcessState.Dead);
		}, alive ? ProcessState.Alive : ProcessState.Dead));

		auto socket = MutationReplySocket(&replyInOrder);
		auto transaction = live ? service.new CodexRevert(socket, tid, "anchor", session)
			: service.new CodexRevert(socket, tid, "anchor");
		if (!live)
			transaction.backedUp();
		observeSettlement = true;
		throwAfterReset = publicationThrows;
		if (live)
		{
			session.throwOnRevert = outcome == Outcome.dispatchFailure;
			transaction.dispatch(session, "t2");
			if (outcome == Outcome.exited)
			{
				alive = false;
				session.closed = true;
			}
			else if (outcome == Outcome.closed)
				session.end(EndMode.finishTurn);
		}
		else if (busy)
		{
			transaction.stop(() => service.revertStoppedCodexThread(transaction, access, "t2", NativeHistorySource.init));
			drainNextTicks();
			assert(task.undoStopInProgress && effects == ["history operations", "cancel"]);
			if (outcome == Outcome.stopFailure)
				stopFailure.reject(new Exception("busy stop failed"));
			else
			{
				alive = false;
				task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0,
					JSONFragment(`{"type":"process/exit","code":0}`))).representation), null);
				effects ~= "exit";
				if (killed)
				{
					task.sessionKilled = true;
					task.wasKilledByUser = true;
					task.status = TaskStatus.failed;
				}
				else
					task.applyCodexUndoStopStatus = () {
					task.status = TaskStatus.failed;
					effects ~= "status";
				};
				sourceAvailable = outcome != Outcome.openRefusal;
				stopped.fulfill(ProcessState.Dead);
			}
		}
		else
		{
			sourceAvailable = outcome != Outcome.openRefusal;
			service.revertStoppedCodexThread(transaction, access, "t2", NativeHistorySource.init);
		}

		drainNextTicks();
		if (!live && outcome != Outcome.openFailure && outcome != Outcome.stopFailure
			&& outcome != Outcome.openRefusal)
		{
			sourceAvailable = outcome != Outcome.dispatchRefusal;
			if (outcome == Outcome.routeFailure)
				operation.closeStdin();
			else
			{
				__traits(getMember, privateSession, "threadId") = access.sessionId;
				__traits(getMember, privateSession, "routeReadyHandler_")();
			}
			drainNextTicks();
		}

		auto reverted = live ? session : privateSession;
		if (auto response = reverted.revert)
		{
			assert(reverted.reverts == ["t2"]);
			if (verified || publicationThrows)
			{
				response.fulfill();
			}
			else
				response.reject(new Exception(outcome == Outcome.rejected && busy
					? "Codex app-server exited during a thread request" : "revert rejected"));
			drainNextTicks();
		}

		string[] expected;
		if (busy)
			expected ~= ["history operations", "cancel"];
		if (stopExited)
			expected ~= "exit";
		if (reset)
			expected ~= "reload";
		if (stopExited && !successfulReply && !publicationThrows)
			expected ~= "status";
		expected ~= "history operations";
		if (publicationThrows)
			expected ~= "status";
		expected ~= successfulReply ? "reply:undo_result" : "reply:error";
		assert(effects == expected, scenario ~ ": " ~ toJson(effects));
		assert(replies.length == 1);
		if (successfulReply)
			assert(replies[0] == toJson(UndoResultMessage("undo_result", tid, "", null)).representation);
		else
		{
			string reason;
			final switch (outcome)
			{
			case Outcome.verified, Outcome.killedThenVerified: assert(0);
			case Outcome.rejected, Outcome.exited, Outcome.closed:
				reason = outcome == Outcome.rejected && busy
					? "Codex app-server exited during a thread request" : "revert rejected";
				break;
			case Outcome.dispatchFailure: reason = "revert dispatch failed"; break;
			case Outcome.openFailure: reason = "operation open failed"; break;
			case Outcome.routeFailure: reason = "Codex fork source owner closed before its route was ready"; break;
			case Outcome.stopFailure: reason = "busy stop failed"; break;
			case Outcome.openRefusal, Outcome.dispatchRefusal: reason = unavailable; break;
			case Outcome.publicationThrows: reason = "history publication failed"; break;
			}
			assert(jsonParse!ErrorMessage(replies[0]).message == "Undo failed: " ~ reason, replies[0]);
		}
		assert(task.history.isLoaded == !reset && task.history.isDriverServed);
		if (reset)
			assert(task.history.generation > generationBeforeUndo);
		else
		{
			assert(task.history.generation == generationBeforeUndo);
			assert(task.history.length == (stopExited ? 6 : 5));
			if (stopExited)
				assert(task.history.lastEventContents().canFind(`"type":"process/exit"`));
		}
		if (!reset)
			assert(reverted.reverts.length == 0);
		assert(task.nativeUndoState == NativeUndoState.idle && !task.undoStopInProgress
			&& task.historyOperations == 0);
		assert(task.applyCodexUndoStopStatus is null);
		assert(task.status == (kind == Kind.stopped ? TaskStatus.completed
			: killed || (stopExited && !verified) ? TaskStatus.failed : TaskStatus.active));
		if (busy)
			assert(!task.processQueue.alivePending);
		task.sessionKilled = false;
		task.wasKilledByUser = false;
		if (live)
			assert(session.closed == !verified);
		else if (outcome != Outcome.openFailure && outcome != Outcome.stopFailure
			&& outcome != Outcome.openRefusal)
			assert(privateSession.closed);
		assertThrown!AssertError(transaction.settle(null));
		observeSettlement = false;
	}

	sourceAvailable = true;

	// Complete the backup after a config reload, then let the private revert
	// route become ready. Both undo paths must reopen with the admitted launch.
	enum NativeProbeExit { live, stopped, settles }
	foreach (scenario; [NativeProbeExit.live, NativeProbeExit.stopped, NativeProbeExit.settles])
	{
		const busy = scenario == NativeProbeExit.live;
		const settles = scenario == NativeProbeExit.settles;
		loadHistory();
		alive = busy || settles;
		task.status = alive ? TaskStatus.active : TaskStatus.completed;
		session = makeSession();
		session.idle = false;
		expectResume = busy;
		replies = null;
		effects = null;

		auto stopGate = new Promise!ProcessState;
		task.installProcessQueue(new TaskProcessQueue((ProcessState goal) {
			if (goal == ProcessState.Dead)
				return stopGate;
			assert(busy);
			return resolve(ProcessState.Alive);
		}, alive ? ProcessState.Alive : ProcessState.Dead));

		auto backupSession = busy ? session : makeSession();
		privateSession = makeSession();
		agent.backupOwner = backupSession;
		agent.backup = null;

		void makeRouteReady(StubCodexSession routed)
		{
			__traits(getMember, routed, "threadId") = access.sessionId;
			__traits(getMember, routed, "routeReadyHandler_")();
			drainNextTicks();
		}

		HistorySourceLaunch admitted;
		admitted.history.agent = agent;
		admitted.history.profile = access.profile;
		admitted.history.sandbox.isolate_filesystem = true;
		admitted.sessionConfig.permissions.policy = "ask";
		admitted.workDir = "/admitted-workdir";
		admitted.executable = "/admitted-codex";
		auto current = admitted;
		HistorySourceLaunch[] opened;

		auto persistence = Persistence(":memory:", Durability.fast);
		auto persistedSource = persistence.createTask(task.workspace, task.projectPath,
			task.agentName);
		persistence.db.stmt!"UPDATE tasks SET tid = ? WHERE tid = ?".exec(tid, persistedSource);
		TaskData child;
		auto reloadHost = host;
		reloadHost.getTask = (int value) => value == tid ? &task
			: value == child.tid ? &child : null;
		reloadHost.putTask = (int value, TaskData data) { move(data, child); };
		reloadHost.persistence = () => &persistence;
		reloadHost.deleteTask = (int id) { persistence.deleteTask(id); };
		reloadHost.setTitle = &persistence.setTitle;
		reloadHost.setRelationType = &persistence.setRelationType;
		reloadHost.setAgentSessionId = &persistence.setAgentSessionId;
		reloadHost.taskTypeForProject = (string projectPath, string taskType) => null;
		reloadHost.makeProcessQueueSF = (int) => (ProcessState goal) => resolve(goal);
		reloadHost.broadcastTaskCreated = (TaskCreatedMessage message) {};
		current.sessionConfig.model = "admitted-model";
		current.history.sandbox.env["CAPTURED_MOUNT_POLICY"] = "admitted";
		int childCaptures, sourceCaptures;
		auto probe = new Promise!LaunchGitProbes;
		reloadHost.probeLaunchGitMetadata = (int id) {
			assert(id == tid);
			return probe;
		};
		reloadHost.admitTaskAction = (int value, TaskAction action) {
			assert(value == tid && current.history.profile == access.profile);
			return TaskActionDecision(action, launchTid: tid, sourceProfile: access.profile,
				destination: HistoryOperationLaunchContext(admitted.history));
		};
		reloadHost.captureHistoryOperationLaunch = (int sourceTid, const ref HistoryAccess,
			ref HistoryOperationLaunchContext destination, bool childLaunch, GitMetadataSource) {
			assert(sourceTid == tid && childLaunch);
			++childCaptures;
			destination.launch.source = current;
			destination.launch.source.history.sandbox.env = current.history.sandbox.env.dup;
		};
		reloadHost.prepareHistoryOperationLaunch = (int childTid,
			HistoryOperationLaunchContext destination) {
			assert(childTid == child.tid);
			auto plan = destination.launch.source;
			assert(plan.history.profile == access.profile);
			assert(plan.sessionConfig.model == "admitted-model");
			assert(plan.history.sandbox.env["CAPTURED_MOUNT_POLICY"] == "admitted");
			TaskSessionLaunch launch;
			launch.processLaunch.nativeHistoryProfile = plan.history.profile;
			return launch;
		};
		reloadHost.emitTaskReload = (int reloadedTid, TaskReloadReason reason, string anchor) {
			if (reloadedTid == child.tid)
			{
				assert(reason == TaskReloadReason.history_lineage && anchor is null);
				return;
			}
			assert(reloadedTid == tid && reason == TaskReloadReason.undo && anchor == "before:t2");
			effects ~= "reload";
		};
		reloadHost.captureNativeHistorySource = (int value, const ref HistoryAccess source,
			HistoryOperationLaunchContext destination, GitMetadataSource) {
			assert(value == tid);
			++sourceCaptures;
			return NativeHistorySource(Nullable!HistorySourceLaunch(current));
		};
		reloadHost.openCodexForkSourceOperation = (int value, const ref HistoryAccess source,
			NativeHistorySource captured) {
			auto launch = captured.live.get;
			assert(!alive && value == tid && source.sessionId == access.sessionId);
			auto routed = !busy && opened.length == 0 ? backupSession : privateSession;
			opened ~= launch;
			auto privateOperation = new CodexForkSourceOperation(ProcessLaunch.init);
			privateOperation.attachOwner(new CodexForkSourceOwner(routed, source.sessionId));
			return privateOperation;
		};

		auto reloadService = makeTestTaskMutationService(reloadHost);
		reloadService.handleUndoTaskMsg(reply, undo("before:t2", true));
		assert(replies.length == 1);
		auto scope_ = jsonParse!UndoPreviewMessage(replies[0]).scope_;
		assert(scope_.length > 0);
		replies = null;
		reloadService.handleUndoTaskMsg(reply, undo("before:t2", false, scope_));
		drainNextTicks();
		assert(childCaptures == 0 && sourceCaptures == 0 && agent.backup is null);
		assert(replies.length == 0 && task.historyOperations == 1 && child.tid == 0);
		if (scenario == NativeProbeExit.stopped)
		{
			string[] competing;
			auto competingReply = (Data data) { competing ~= cast(string) data.toGC(); };
			reloadService.handleUndoTaskMsg(competingReply, undo("before:t2", false, scope_));
			assert(competing.length == 1, toJson(competing));
			assert(jsonParse!ErrorMessage(competing[0]).message == "Fork or undo is in progress");
			reloadService.handleUndoTaskMsg(competingReply, undo("before:t2", true));
			assert(competing.length == 2, toJson(competing));
			auto preview = jsonParse!UndoPreviewMessage(competing[1]);
			assert(preview.type == "undo_preview" && preview.scope_ == scope_);
			assert(task.historyOperations == 1 && child.tid == 0 && replies.length == 0);
		}
		if (settles)
		{
			alive = false;
			task.status = TaskStatus.completed;
			task.processQueue.requestDead(() {}).ignoreResult();
			stopGate.fulfill(ProcessState.Dead);
			drainNextTicks();
			assert(replies.length == 0 && agent.backup is null);
		}
		probe.fulfill(LaunchGitProbes.init);
		drainNextTicks();
		assert(childCaptures == 1 && sourceCaptures == 1, toJson(replies));
		current.sessionConfig.model = "reloaded-model";
		current.history.sandbox.env["CAPTURED_MOUNT_POLICY"] = "reloaded";
		current.history.profile.root = "/reloaded-profile";
		current.history.sandbox.isolate_filesystem = false;
		current.sessionConfig.permissions.policy = "deny";
		current.workDir = "/reloaded-workdir";
		current.executable = "/reloaded-codex";
		if (!busy)
			makeRouteReady(backupSession);
		assert(agent.backup !is null && replies.length == 0, toJson(replies));
		assert(opened.length == (busy ? 0 : 1));
		assert(privateSession.reverts.length == 0 && effects.length == 0);
		agent.backup.fulfill(ThreadForkOutcome(true, "backup-thread"));
		drainNextTicks();
		if (busy)
		{
			assert(effects == ["cancel"] && opened.length == 0);
			alive = false;
			stopGate.fulfill(ProcessState.Dead);
			drainNextTicks();
		}

		assert(child.agentSessionId == "backup-thread");
		assert(opened.length == (busy ? 1 : 2));
		foreach (launch; opened)
		{
			assert(launch.history.agent is admitted.history.agent);
			assert(launch.history.profile == admitted.history.profile);
			assert(launch.history.sandbox.isolate_filesystem == admitted.history.sandbox.isolate_filesystem);
			assert(launch.sessionConfig.permissions == admitted.sessionConfig.permissions);
			assert(launch.workDir == admitted.workDir && launch.executable == admitted.executable);
		}
		makeRouteReady(privateSession);
		assert(privateSession.reverts == ["t2"] && replies.length == 0);
		privateSession.revert.fulfill();
		drainNextTicks();
		assert(replies.length == 1 && jsonParse!ReplyType(replies[0]).type == "undo_result");
		assert(task.historyOperations == 0);
	}

	// A competing wake cannot spawn a normal task session while the busy
	// undo's private thread owner is reverting the source.
	static class RevertAgent : CodexAgent
	{
		StubCodexSession[] sessions;
		void delegate(int) confirmedExit;
		CodexSession forkOwner;
		string forkTurn;
		HistoryBoundaryKind forkBoundary;
		int forkCalls;
		string launchTerm;
		Promise!ThreadForkOutcome heldFork;

		override Promise!ThreadForkOutcome forkSession(CodexSession owner, int childTid,
			string threadId, string turnId, HistoryBoundaryKind boundaryKind,
			ProcessLaunch launch, SessionConfig config)
		{
			assert(threadId == "thread");
			forkOwner = owner;
			forkTurn = turnId;
			forkBoundary = boundaryKind;
			++forkCalls;
			return heldFork is null ? resolve(ThreadForkOutcome(true, "forked-thread")) : heldFork;
		}

		override AgentSession createSession(int tid, string, ProcessLaunch launch, SessionConfig config)
		{
			launchTerm = launch.sandbox.env.get("TERM", null);
			auto live = makeUnattachedCodexSessionForTest!StubCodexSession(tid, config, confirmedExit);
			sessions ~= live;
			return live;
		}
	}

	auto scratch = TestDir("mu");
	auto root = scratch.path;
	auto yaml = buildPath(root, "task-types.yaml");
	write(yaml, "task_types:\n  runner:\n    model_class: large\n");
	task.projectPath = root;
	task.taskType = "runner";
	task.status = TaskStatus.active;
	loadHistory();
	auto revertAgent = new RevertAgent;
	auto claude = new DeferredExitTestAgent;
	import cydo.workflow.history.native_history : prepareHistoryIndexForTest;
	prepareHistoryIndexForTest(claude, NativeHistoryProfile(claude.driver, root));
	Agent configuredAgent = revertAgent;
	access = HistoryAccess.driverServed(revertAgent,
		NativeHistoryProfile(revertAgent.driver, root), task.agentSessionId);
	void applyStopStatus(int, TaskStatus[], TaskStatus status, TaskNotificationChange)
	{
		task.status = status;
	}
	import cydo.protocol : TaskEventEnvelope;
	import cydo.domain.tasks.model : parseRawTaskEnvelope;
	int exitEvents;
	auto runner = new MutationTestRunner(root, TaskSessionRunnerHost(
		getTask: host.getTask,
		pauseUnavailableReason: () => "No systemd",
		persistTaskPaused: (int, bool) {},
		agentForTask: (int) => configuredAgent,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, configuredAgent),
		taskTypeCatalog: new TaskTypeCatalog(buildPath(root, "config"), root, yaml, (string name) => (name == "codex") ? [name] : null),
		shuttingDown: () => false,
		catalogChanged: (int) {},
		touchAndPersistLastActive: (int) {},
		broadcastTask: (int id, TranslatedEvent event) {
			assert(id == tid);
			task.history.appendLive(Data(toJson(TaskEventEnvelope(id, event.ts.stdTime,
				JSONFragment(event.translated))).representation), event.raw);
			if (jsonParse!HistoryBoundaryEvent(event.translated).type == "process/exit")
			{
				++exitEvents;
				effects ~= "exit";
			}
		},
		appendTaskDiagnostic: (int tid, string subject, string body, TaskDiagnosticSeverity severity) {},
		openToolCalls: (int) {},
		closeToolCalls: (int) {},
		broadcastHistoryOperations: (int) {},
		hasPendingChildQuestion: (int) => false,
		startJsonlWatch: (int) {},
		stopJsonlWatch: (int) {},
		ensureHistoryLoadedForExit: (int) => Nullable!TaskHistoryResolution.init,
		finalReconcileJsonlIfPresent: (int, Nullable!TaskHistoryResolution) {},
		failSessionQuestionsOnExit: (int, bool) {},
		failPendingPermissionPromptOnExit: (int) {},
		resetHistoryWatermarkAfterExit: (int) {},
		persistFailureText: (int tid, string failureText) {},
		persistResultText: (int, string) {},
		transitionTaskFrom: &applyStopStatus,
		applyTaskTransition: &applyStopStatus,
		recordChildTerminal: (int) => false,
		hasLiveBatchOwner: (int) => false,
	));
	runner.testLaunchProfile = access.profile;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));
	runner.resumeTask(tid).ignoreResult();
	drainNextTicks();
	assert(revertAgent.sessions.length == 1);
	host.beginHistoryOperation = &runner.beginHistoryOperation;
	host.sessionForTask = &runner.sessionForTask;
	host.writableSession = &runner.writableSession;
	host.requestTaskDead = (int id, void delegate() granted, EndMode mode) => runner.requestDead(id, granted, mode);
	host.waitForTaskExit = &runner.waitForTaskExit;
	host.wakeSession = (int id, TaskWakeWrite write) => runner.wakeSession(id, write);
	StubCodexSession reverting;
	host.requireLiveHistoryLaunch = &runner.requireLiveHistoryLaunch;
	host.captureNativeHistorySource = (int, const ref HistoryAccess, HistoryOperationLaunchContext, GitMetadataSource) =>
		NativeHistorySource.init;
	host.openCodexForkSourceOperation = (int id, const ref HistoryAccess source,
		NativeHistorySource context) {
		assert(runner.sessionForTask(id) is null);
		reverting = makeSession();
		auto privateOperation = new CodexForkSourceOperation(ProcessLaunch.init);
		runner.registerForkSourceOperation(id, privateOperation);
		privateOperation.attachOwner(new CodexForkSourceOwner(reverting, source.sessionId));
		return privateOperation;
	};
	service = makeTestTaskMutationService(host);

	replies = null;
	__traits(getMember, revertAgent.sessions[0], "startupOutstanding_") = true;
	effects = null;
	auto busyUndo = service.new CodexRevert(MutationReplySocket(reply), tid, "anchor");
	busyUndo.backedUp();
	busyUndo.stop(() => service.revertStoppedCodexThread(busyUndo, access, "t2", NativeHistorySource.init));
	drainNextTicks();
	assert(reverting is null && replies.length == 0);
	revertAgent.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(reverting !is null);
	__traits(getMember, reverting, "threadId") = access.sessionId;
	__traits(getMember, reverting, "routeReadyHandler_")();
	drainNextTicks();
	assert(reverting.reverts == ["t2"]);

	Exception refused;
	runner.wakeSession(tid, (AgentSession target) {
		assert(false, "wake granted while Codex was reverting");
		return resolve();
	}).except((Exception e) { refused = e; }).ignoreResult();
	drainNextTicks();
	assert(cast(TaskWakeFailed) refused && refused.msg.canFind("fork source operation"));
	assert(revertAgent.sessions.length == 1 && replies.length == 0);

	expectedUndoAnchor = "anchor";
	assert(exitEvents == 1 && effects[$ - 1] == "exit");
	const stoppedGeneration = task.history.generation;
	reverting.revert.fulfill();
	drainNextTicks();
	assert(replies.length == 1 && replies[0] == toJson(UndoResultMessage("undo_result", tid, "", null)).representation);
	assert(revertAgent.sessions.length == 2);
	assert(effects == ["exit", "reload"]);
	assert(task.history.generation > stoppedGeneration && !task.history.isLoaded && task.history.isDriverServed);
	assert(task.nativeUndoState == NativeUndoState.idle && !task.undoStopInProgress
		&& task.applyCodexUndoStopStatus is null && task.status == TaskStatus.active);

	bool granted;
	runner.wakeSession(tid, (AgentSession target) {
		assert(target is revertAgent.sessions[1]);
		granted = true;
		return resolve();
	}).ignoreResult();
	drainNextTicks();
	assert(granted);

	// A read-only fork neither owns the old exit nor cancels a pending send.
	auto forkDatabase = Persistence(":memory:", Durability.fast);
	auto persistedSourceTid = forkDatabase.createTask(task.workspace, task.projectPath, task.agentName);
	forkDatabase.db.stmt!"UPDATE tasks SET tid = ? WHERE tid = ?".exec(tid, persistedSourceTid);
	task.description = "source conversation";
	task.title = "Source";
	TaskTable forkChildren;
	host.getTask = (int id) => id == tid ? &task : id in forkChildren;
	host.putTask = (int id, TaskData child) { forkChildren[id] = move(child); };
	host.persistence = () => &forkDatabase;
	host.deleteTask = (int id) {
		forkDatabase.deleteTask(id);
		forkChildren.remove(id);
	};
	host.taskCreationRefusal = (const TaskData*) => null;

	import cydo.agent.resolver : resolveTaskAgentName;
	import cydo.runtime.config : AgentConfig, AgentPoolConfig, CydoConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;
	CydoConfig forkConfig;
	forkConfig.agents[task.agentName] = AgentConfig.init;
	host.historySourceAgent = (const TaskData* source) {
		auto name = resolveTaskAgentName(forkConfig, source.tid, source.agentName, true);
		return TaskAgent(name, name.configured is null ? null : revertAgent);
	};
	string[] forkDiagnostics;
	host.appendTaskDiagnostic = (int id, string subject, string body, TaskDiagnosticSeverity severity) {
		assert(id == tid && subject == "Fork failed");
		forkDiagnostics ~= body;
	};
	host.nativeSessionState = (int) => runner.writableSession(tid) is null
		? NativeSessionState.dead : NativeSessionState.liveReady;
	host.taskTypeForProject = (string project, string type) => cast(const(TaskTypeDef)*) null;
	host.prepareHistoryOperationLaunch = (int, HistoryOperationLaunchContext) {
		TaskSessionLaunch launch;
		launch.processLaunch.nativeHistoryProfile = access.profile;
		return launch;
	};
	host.setRelationType = (int, string) {};
	host.setTitle = (int, string) {};
	host.setAgentSessionId = (int, string) {};
	host.makeProcessQueueSF = &runner.makeProcessQueueSF;
	// Invalidation targets the pending child while its initial generation is current.
	ulong[int] childGenerations;
	bool[int] reloadedChildren, createdChildren, focusedChildren;
	host.broadcastTaskCreated = (TaskCreatedMessage created) {
		assert(created.tid in reloadedChildren);
		createdChildren[created.tid] = true;
	};
	host.broadcastFocusHint = (int from, int childTid) {
		assert(from == tid && childTid in createdChildren);
		focusedChildren[childTid] = true;
	};
	auto emitOwnerReload = host.emitTaskReload;
	host.emitTaskReload = (int id, TaskReloadReason reason, string anchor) {
		if (id == tid)
			emitOwnerReload(id, reason, anchor);
		else
			assert(id in focusedChildren, "A fork child must be created and focused before any reload");
	};
	auto prepareChild = host.prepareHistoryOperationLaunch;
	host.prepareHistoryOperationLaunch = (int id, HistoryOperationLaunchContext context) {
		auto child = &forkChildren[id];
		assert(child.history.isLoaded && !child.history.isDriverServed);
		childGenerations[id] = child.history.generation;
		return prepareChild(id, context);
	};
	host.invalidateTaskReload = (int id) {
		assert(forkChildren[id].catalogPending);
		assert(forkChildren[id].history.generation == childGenerations[id]);
		assert(id !in reloadedChildren);
		reloadedChildren[id] = true;
	};
	service = makeTestTaskMutationService(host);

	// Both fork launch captures wait for Git when the source is cold.
	enum ForkProbe { liveSuccess, liveFailure, coldSuccess }
	foreach (scenario; [ForkProbe.liveSuccess, ForkProbe.liveFailure, ForkProbe.coldSuccess])
	{
		const cold = scenario == ForkProbe.coldSuccess;
		const success = scenario != ForkProbe.liveFailure;
		loadHistory();
		auto rows = forkDatabase.loadTasks().length;
		auto live = runner.writableSession(tid);
		assert(live !is null);
		replies = null;
		revertAgent.heldFork = new Promise!ThreadForkOutcome;
		auto gatedHost = host;
		auto probe = new Promise!LaunchGitProbes;
		int childCaptures, sourceCaptures;
		StubCodexSession privateSource;
		if (cold)
		{
			gatedHost.sessionForTask = (int) => null;
			gatedHost.writableSession = gatedHost.sessionForTask;
			gatedHost.nativeSessionState = (int) => NativeSessionState.dead;
			gatedHost.openCodexForkSourceOperation = (int, const ref HistoryAccess source, NativeHistorySource) {
				privateSource = makeSession();
				auto op = new CodexForkSourceOperation(ProcessLaunch.init);
				op.activate(() {}, () {});
				op.attachOwner(new CodexForkSourceOwner(privateSource, source.sessionId));
				return op;
			};
		}
		gatedHost.captureNativeHistorySource = (int id, const ref HistoryAccess,
			HistoryOperationLaunchContext, GitMetadataSource) {
			assert(id == tid && cold);
			++sourceCaptures;
			return NativeHistorySource.init;
		};
		gatedHost.probeLaunchGitMetadata = (int id) {
			assert(id == tid);
			return probe;
		};
		gatedHost.captureHistoryOperationLaunch = (int id, const ref HistoryAccess,
			ref HistoryOperationLaunchContext, bool child, GitMetadataSource) {
			assert(id == tid && child);
			++childCaptures;
		};
		const forks = revertAgent.forkCalls;
		makeTestTaskMutationService(gatedHost).forkCodexTask(MutationReplySocket(reply), tid, "before:t2", access);
		drainNextTicks();
		assert(childCaptures == 0 && sourceCaptures == 0 && revertAgent.forkCalls == forks && replies.length == 0);
		assert(task.historyOperations == 1 && forkDatabase.loadTasks().length == rows);
		probe.fulfill(LaunchGitProbes.init);
		drainNextTicks();
		assert(childCaptures == 1 && sourceCaptures == (cold ? 1 : 0));
		if (cold)
		{
			assert(privateSource !is null && revertAgent.forkCalls == forks);
			__traits(getMember, privateSource, "threadId") = access.sessionId;
			privateSource.notifyRouteReady();
			drainNextTicks();
		}
		assert(revertAgent.forkCalls == forks + 1);
		assert(revertAgent.forkOwner is (cold ? privateSource : live) && replies.length == 0);
		assert(runner.pauseTask(tid) == "Fork or undo is in progress" && !task.paused,
			"Pause must refuse during a live Codex fork RPC");
		if (success)
			revertAgent.heldFork.fulfill(ThreadForkOutcome(true, "forked-thread"));
		else
			revertAgent.heldFork.reject(new Exception("held fork refused"));
		drainNextTicks();
		revertAgent.heldFork = null;
		assert(task.historyOperations == 0 && runner.pauseUnavailable(&task, "No systemd") == "No systemd");
		assert(replies.length == (success ? 0 : 1));
		if (!success)
			assert(jsonParse!ErrorMessage(replies[0]).message == "Fork failed: held fork refused", replies[0]);
		assert(forkDatabase.loadTasks().length == rows + (success ? 1 : 0));
	}

	// Fork and undo hold the lease across a history wait on a dormant source.
	foreach (undoing; [false, true])
	{
		loadHistory();
		auto dormant = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: host.getTask, catalogChanged: (int) {},
			pauseUnavailableReason: () => cast(string) null, persistTaskPaused: (int, bool) {}));
		auto heldHost = host;
		heldHost.beginHistoryOperation = &dormant.beginHistoryOperation;
		heldHost.sessionForTask = &dormant.sessionForTask;
		heldHost.writableSession = heldHost.sessionForTask;
		heldHost.nativeSessionState = (int) => NativeSessionState.dead;
		heldHost.deleteTask = (int childId) {
			forkDatabase.deleteTask(childId);
			forkChildren.remove(childId);
		};
		StubCodexSession sourceSession;
		heldHost.openCodexForkSourceOperation = (int, const ref HistoryAccess source, NativeHistorySource) {
			assert(!task.paused, "A history callback must not open a paused fork source");
			sourceSession = makeSession();
			auto op = new CodexForkSourceOperation(ProcessLaunch.init);
			op.activate(() {}, () {});
			op.attachOwner(new CodexForkSourceOwner(sourceSession, source.sessionId));
			return op;
		};
		auto previewService = makeTestTaskMutationService(heldHost);
		replies = null;
		auto request = undo("before:t2", true);
		previewService.undoNativeHistory(MutationReplySocket.forUndo(reply, request), tid, UndoRequest(request), access,
			AgentDriver.codex in TaskMutationService.nativeHistoryMutations);
		assert(replies.length == 1 && task.historyOperations == 0);
		auto scope_ = jsonParse!UndoPreviewMessage(replies[0]).scope_;
		void delegate() completeHistory;
		heldHost.whenHistoryLoaded = (int, void delegate() ready, void delegate(string)) { completeHistory = ready; };
		auto heldService = makeTestTaskMutationService(heldHost);
		replies = null;
		if (undoing)
			heldService.undoNativeHistory(MutationReplySocket(reply), tid, UndoRequest(undo("before:t2", false, scope_)), access,
				AgentDriver.codex in TaskMutationService.nativeHistoryMutations);
		else
			heldService.forkCodexTask(MutationReplySocket(reply), tid, "before:t2", access);
		drainNextTicks();
		assert(completeHistory !is null && sourceSession is null);
		assert(dormant.pauseTask(tid) == "Fork or undo is in progress" && !task.paused,
			"Pause must refuse while a Codex mutation waits for history");
		revertAgent.heldFork = new Promise!ThreadForkOutcome;
		completeHistory();
		assert(sourceSession !is null);
		__traits(getMember, sourceSession, "threadId") = access.sessionId;
		sourceSession.notifyRouteReady();
		drainNextTicks();
		assert(revertAgent.forkOwner is sourceSession && task.historyOperations == 1);
		revertAgent.heldFork.reject(new Exception("fork source test reply"));
		drainNextTicks();
		revertAgent.heldFork = null;
		assert(replies.length == 1 && task.historyOperations == 0);
		assert(task.nativeUndoState == NativeUndoState.idle);
	}

	// The driver completes the fork after the child has an initial history.
	// Lose workspace eligibility while each source handoff is pending.
	enum ForkHandoff { history, exit, privateRoute }
	foreach (handoff; [ForkHandoff.history, ForkHandoff.exit, ForkHandoff.privateRoute])
	{
		loadHistory();
		auto gatedHost = host;
		bool eligible = true;
		enum refusal = "Outside configured workspace";
		gatedHost.taskCreationRefusal = (const TaskData*) => eligible ? null : refusal;
		gatedHost.writableSession = (int) => null;
		gatedHost.nativeSessionState = (int) => NativeSessionState.dead;
		gatedHost.sessionForTask = (int) => handoff == ForkHandoff.exit ? session : null;

		void delegate() completeHistory, completeExit;
		if (handoff == ForkHandoff.history)
			gatedHost.whenHistoryLoaded = (int, void delegate() ready, void delegate(string)) { completeHistory = ready; };
		auto exitGate = new Promise!void;
		gatedHost.waitForTaskExit = (int, void delegate() granted) {
			completeExit = granted;
			return exitGate;
		};
		int validations, opened, closed;
		gatedHost.admitTaskAction = (int value, TaskAction action) {
			assert(value == tid);
			++validations;
			auto decision = TaskActionDecision(action, launchTid: tid, sourceProfile: access.profile);
			decision.destination.history.profile = access.profile;
			return decision;
		};
		StubCodexSession privateSource;
		gatedHost.openCodexForkSourceOperation = (int, const ref HistoryAccess source, NativeHistorySource) {
			++opened;
			privateSource = makeSession();
			auto operation = new CodexForkSourceOperation(ProcessLaunch.init);
			operation.activate(() { ++closed; }, () {});
			operation.attachOwner(new CodexForkSourceOwner(privateSource, source.sessionId));
			return operation;
		};

		auto rows = forkDatabase.loadTasks();
		auto forks = revertAgent.forkCalls;
		replies = null;
		auto gatedService = makeTestTaskMutationService(gatedHost);
		gatedService.forkCodexTask(MutationReplySocket(reply), tid, "before:t2", access);
		drainNextTicks();
		assert(replies.length == 0);
		eligible = false;
		final switch (handoff)
		{
		case ForkHandoff.history:
			assert(completeHistory !is null);
			completeHistory();
			break;
		case ForkHandoff.exit:
			assert(completeExit !is null);
			completeExit();
			exitGate.fulfill();
			break;
		case ForkHandoff.privateRoute:
			assert(privateSource !is null);
			break;
		}
		drainNextTicks();
		assert(privateSource !is null && opened == 1 && replies.length == 0);
		__traits(getMember, privateSource, "threadId") = access.sessionId;
		privateSource.notifyRouteReady();
		drainNextTicks();
		assert(replies.length == 1, toJson(replies));
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.tid == tid && error.message == "Fork failed: " ~ refusal, replies[0]);
		assert(validations == 1 && closed == 1 && task.historyOperations == 0);
		assert(forkDatabase.loadTasks() == rows && revertAgent.forkCalls == forks);
	}

	auto queuedHost = host;
	Nullable!(TaskRefusal.Kind) queuedRefusal;
	queuedHost.reportTaskRefusal = (MutationReplySocket reply, int id, const ref TaskActionDecision decision) {
		assert(decision.action == TaskAction.fork);
		auto refusal = decision.refusal.get;
		queuedRefusal = refusal.kind;
		reply.sendError(id, refusal.reason);
	};
	auto queuedService = makeTestTaskMutationService(queuedHost);
	enum Replacement { stopped, matching, unrelatedEnv, profileChanged, driverChanged }
	foreach (replacement; [Replacement.matching, Replacement.unrelatedEnv,
		Replacement.profileChanged, Replacement.driverChanged, Replacement.stopped])
	{
		const withWake = replacement != Replacement.stopped;
		loadHistory();
		task.status = TaskStatus.active;
		auto original = revertAgent.sessions[$-1];
		auto exitOriginal = revertAgent.confirmedExit;
		// Hold End open while the simulated startup RPC remains outstanding.
		__traits(getMember, original, "startupOutstanding_") = true;
		AgentSession wroteTo;
		if (withWake)
		{
			runner.endTask(tid);
			runner.wakeSession(tid, (AgentSession target) {
				wroteTo = target;
				// A browser submission reactivates the task on acceptance.
				task.status = TaskStatus.active;
				return resolve();
			}).ignoreResult();
		}
		else
		{
			__traits(getMember, original, "server").shutdown();
			assert(original.inputClosed && !task.exitRequested);
		}
		auto forks = revertAgent.forkCalls;
		replies = null;
		queuedRefusal.nullify();
		queuedService.forkCodexTask(MutationReplySocket(reply), tid, "before:t2", access);
		drainNextTicks();
		assert(replies.length == 0 && revertAgent.forkCalls == forks);
		auto rows = forkDatabase.loadTasks();
		// Apply the new launch configuration after fork admission and before the wake.
		auto reloadAgent = new RevertAgent;
		if (replacement == Replacement.unrelatedEnv)
		{
			configuredAgent = reloadAgent;
			runner.testLaunchEnv = ["TERM": "xterm"];
		}
		if (replacement == Replacement.profileChanged)
			runner.testLaunchProfile.root = root ~ "-other-profile";
		if (replacement == Replacement.driverChanged)
		{
			configuredAgent = claude;
			runner.testLaunchProfile = NativeHistoryProfile(AgentDriver.claude, root);
		}
		exitOriginal(0);
		drainNextTicksAndDueTimers();
		if (replacement == Replacement.driverChanged)
		{
			assert(claude.sessions.length == 1 && wroteTo is claude.sessions[0]);
			assert(replies.length == 1 && queuedRefusal.get == TaskRefusal.Kind.destination, toJson(replies));
			auto error = jsonParse!ErrorMessage(replies[0]);
			assert(error.type == "error" && error.tid == tid
				&& error.message.startsWith("Fork failed: "), replies[0]);
			assert(forkDatabase.loadTasks() == rows && revertAgent.forkCalls == forks);
			configuredAgent = revertAgent;
			runner.testLaunchProfile = access.profile;
			claude.sessions[0].exit(0);
			drainNextTicksAndDueTimers();
			runner.resumeTask(tid).ignoreResult();
			drainNextTicks();
			auto restarted = revertAgent.sessions[$-1];
			__traits(getMember, restarted, "nativeSessionStartedHandler_")(access.sessionId);
			__traits(getMember, restarted, "threadId") = access.sessionId;
			restarted.notifyRouteReady();
			drainNextTicks();
			continue;
		}
		auto wakeAgent = cast(RevertAgent) configuredAgent;
		auto forkOwner = withWake ? wakeAgent.sessions[$-1] : reverting;
		if (withWake)
		{
			assert(forkOwner !is original && wroteTo is forkOwner);
			assert(runner.pauseTask(tid) == "Fork or undo is in progress" && !task.paused,
				"Pause must refuse between the ordering wake and route readiness");
		}
		else
			assert(original !is forkOwner && task.status == TaskStatus.failed
				&& task.failureText == "Process exited unexpectedly" && !task.exitRequested);
		if (withWake)
		{
			{
				auto updatedLaunch = task.copyLaunch();
				updatedLaunch.nativeHistoryProfile = runner.testLaunchProfile;
				task.installLaunch(updatedLaunch);
			}
			__traits(getMember, forkOwner, "nativeSessionStartedHandler_")(access.sessionId);
		}
		assert(replies.length == 0 && revertAgent.forkCalls == forks);
		__traits(getMember, forkOwner, "threadId") = access.sessionId;
		forkOwner.notifyRouteReady();
		drainNextTicks();
		if (replacement == Replacement.profileChanged)
		{
			assert(replies.length == 1 && queuedRefusal.get == TaskRefusal.Kind.destination, toJson(replies));
			auto error = jsonParse!ErrorMessage(replies[0]);
			assert(error.tid == tid && error.message ==
				"Fork failed: Live history access does not match its live binding", replies[0]);
			assert(forkDatabase.loadTasks() == rows && revertAgent.forkCalls == forks);
			runner.testLaunchProfile = access.profile;
			continue;
		}
		assert(replies.length == 0 && revertAgent.forkCalls == forks + 1,
			replies.length > 0 ? replies[$-1] : "The selected fork never reached the driver");
		assert(revertAgent.forkOwner is forkOwner && revertAgent.forkTurn == "t2"
			&& revertAgent.forkBoundary == HistoryBoundaryKind.user && task.historyOperations == 0);
		if (replacement == Replacement.unrelatedEnv)
		{
			assert(wakeAgent !is revertAgent && wakeAgent.launchTerm == "xterm");
			configuredAgent = revertAgent;
			runner.testLaunchEnv = null;
			runner.endTask(tid);
			drainNextTicks();
			reloadAgent.confirmedExit(0);
			drainNextTicksAndDueTimers();
			runner.resumeTask(tid).ignoreResult();
			drainNextTicks();
			auto restarted = revertAgent.sessions[$-1];
			__traits(getMember, restarted, "nativeSessionStartedHandler_")(access.sessionId);
			__traits(getMember, restarted, "threadId") = access.sessionId;
			restarted.notifyRouteReady();
			drainNextTicks();
		}
		assert(reloadedChildren.length == forkChildren.length);
		foreach (childTid, ref child; forkChildren)
		{
			assert(childTid in reloadedChildren);
			assert(child.history.isDriverServed && child.history.generation != childGenerations[childTid]);
		}
	}

	runner.resumeTask(tid).ignoreResult();
	drainNextTicks();
	// The live driver still owns readable Codex history across the reload.
	loadHistory();
	task.status = TaskStatus.active;
	auto liveForkSource = runner.writableSession(tid);
	assert(cast(CodexSession) liveForkSource !is null);

	// A staged child's cleanup failure must leave the ordinary fork reply intact.
	{
		enum reason = "asynchronous fork failure";
		auto cleanupHost = host;
		int cleanupCalls;
		cleanupHost.deleteTask = (int id) {
			assert(id != tid && id in forkChildren);
			++cleanupCalls;
			throw new Exception("cannot delete staged child");
		};
		auto cleanupService = makeTestTaskMutationService(cleanupHost);
		auto forks = revertAgent.forkCalls;
		replies = null;
		revertAgent.heldFork = new Promise!ThreadForkOutcome;
		cleanupService.forkCodexTask(MutationReplySocket(reply), tid, "before:t2", access);
		drainNextTicks();
		assert(revertAgent.forkCalls == forks + 1 && replies.length == 0);
		revertAgent.heldFork.reject(new Exception(reason));
		drainNextTicks();
		revertAgent.heldFork = null;

		assert(cleanupCalls == 1);
		assert(replies.length == 1, toJson(replies));
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.tid == tid
			&& error.message == "Fork failed: " ~ reason, replies[0]);
	}

	auto originalAgentName = task.agentName;
	enum customAgentName = "fork-codex";
	task.agentName = customAgentName;
	forkConfig.agents[customAgentName] = AgentConfig.init;
	const childrenBeforeReload = forkDatabase.loadTasks().length;
	const forksBeforeReload = revertAgent.forkCalls;
	forkConfig.agents.remove(customAgentName);
	foreach (replaceWithPool; [false, true])
	{
		if (replaceWithPool)
			forkConfig.agents.pools[customAgentName] = AgentPoolConfig(null,
				PoolSpec([originalAgentName], PoolStrategy.round_robin));
		replies = null;
		forkDiagnostics = null;
		service.forkCodexTask(MutationReplySocket(reply), tid, "before:t2", access);
		drainNextTicks();
		const expected = replaceWithPool ? "Restore the original agent" : "Unknown configured agent: " ~ customAgentName;
		assert(replies.length == 1 && jsonParse!ErrorMessage(replies[0]).message.canFind(expected));
		assert(forkDiagnostics.length == 1 && forkDiagnostics[0].canFind(expected));
		assert(forkDatabase.loadTasks().length == childrenBeforeReload && revertAgent.forkCalls == forksBeforeReload);
		assert(task.status == TaskStatus.active && runner.writableSession(tid) is liveForkSource
			&& task.historyOperations == 0);
	}
	task.agentName = originalAgentName;

	// End owns the idle route before its state transition starts. A failed
	// backup must finish the stopped parent even when child cleanup throws.
	auto openPrivateOperation = host.openCodexForkSourceOperation;
	auto reloadChild = host.emitTaskReload;
	enum BackupFailure { open, fork, cleanup, refusal, handoff }
	foreach (failure; [BackupFailure.open, BackupFailure.fork, BackupFailure.cleanup,
		BackupFailure.refusal, BackupFailure.handoff])
	{
		runner.resumeTask(tid).ignoreResult();
		drainNextTicks();
		loadHistory();
		auto ending = revertAgent.sessions[$-1];
		task.status = TaskStatus.active;
		assert(ending.threadIdle);
		// Leave time for undo admission while End waits for the owner to exit.
		__traits(getMember, ending, "startupOutstanding_") = true;
		runner.endTask(tid);
		assert(!ending.closed && runner.writableSession(tid) is null);
		const initialGeneration = task.history.generation;
		const editSeq = task.history.length;
		runner.host_.broadcastTask(tid, TranslatedEvent(
			`{"type":"item/started","item_type":"tool_use","item_id":"unfinished-edit","name":"fileChange","input":{"changes":[{"path":"docs/new.md","kind":{"type":"add"},"diff":"# New markdown\n"}]}}`, null));
		auto endingPreview = previewAt("before:t2");

		auto reloads = 0;
		auto opens = 0;
		size_t[] stoppedMarks;
		auto appliedStops = 0;
		auto forksBeforeUndo = revertAgent.forkCalls;
		sourceAvailable = true;
		host.historySourceAgent = (const TaskData* source) =>
			testTaskAgent(source.agentName, sourceAvailable ? revertAgent : null);
		host.appendTaskDiagnostic = (int id, string subject, string message, TaskDiagnosticSeverity severity) {
			assert(id == tid && subject == "Undo failed: pre-undo backup" && message == unavailable);
		};
		auto cleanupCalls = 0;
		const exitsBeforeUndo = exitEvents;
		void recordStoppedMark(int id)
		{
			if (id != tid || task.status != TaskStatus.completed)
				return;
			assert(!task.ending && exitEvents == exitsBeforeUndo + 1);
			stoppedMarks ~= task.historyOperations;
		}
		runner.host_.applyTaskTransition = (int id, TaskStatus[] from,
			TaskStatus status, TaskNotificationChange notification) {
			assert(id == tid && status == TaskStatus.completed);
			++appliedStops;
			applyStopStatus(id, from, status, notification);
		};
		runner.host_.catalogChanged = &recordStoppedMark;
		host.historyOperationsChanged = (int id) {
			if (failure == BackupFailure.handoff && task.nativeUndoState == NativeUndoState.inFlight)
				throw new Exception("backup handoff failed");
		};
		host.emitTaskReload = (int id, TaskReloadReason reason, string anchor) {
			if (id != tid)
				return reloadChild(id, reason, anchor);
			assert(reason == TaskReloadReason.undo && anchor is null);
			++reloads;
		};
		host.deleteTask = (int id) {
			assert(id != tid && id in forkChildren);
			++cleanupCalls;
			if (failure == BackupFailure.cleanup)
				throw new Exception("cannot delete staged child");
			forkDatabase.deleteTask(id);
			forkChildren.remove(id);
		};
		const nativeFork = failure == BackupFailure.fork || failure == BackupFailure.cleanup
			|| failure == BackupFailure.handoff;
		host.openCodexForkSourceOperation = (int id, const ref HistoryAccess source, NativeHistorySource captured) {
			assert(runner.sessionForTask(id) is null);
			++opens;
			if (nativeFork)
				return openPrivateOperation(id, source, captured);
			throw new Exception("backup operation unavailable");
		};
		service = makeTestTaskMutationService(host);
		replies = null;
		service.handleUndoTaskMsg(reply, undo("before:t2", false, endingPreview.scope_));
		drainNextTicks();
		assert(ending.reverts.length == 0 && replies.length == 0);
		assert(task.nativeUndoState == NativeUndoState.backingUp && task.undoStopInProgress);
		assert(task.processQueue.deadIntentFor(task.sessionIncarnation).mode == EndMode.cancelTurn);
		assert(ending.inputClosed && runner.sessionForTask(tid) is ending);
		sourceAvailable = failure != BackupFailure.refusal;
		revertAgent.confirmedExit(0);
		drainNextTicksAndDueTimers();

		if (nativeFork)
		{
			auto forks = revertAgent.forkCalls;
			revertAgent.heldFork = new Promise!ThreadForkOutcome;
			__traits(getMember, reverting, "threadId") = access.sessionId;
			reverting.notifyRouteReady();
			drainNextTicks();
			assert(revertAgent.forkCalls == forks + 1);
			assert(replies.length == 0 && reloads == 0 && cleanupCalls == 0);
			assert(task.nativeUndoState == NativeUndoState.backingUp);
			if (failure == BackupFailure.handoff)
				revertAgent.heldFork.fulfill(ThreadForkOutcome(true, "backup-thread"));
			else
				revertAgent.heldFork.reject(new Exception("asynchronous fork failure"));
			drainNextTicks();
			assert(cleanupCalls == (failure == BackupFailure.handoff ? 0 : 1));
			assert(reverting.reverts.length == 0);
			revertAgent.heldFork = null;
		}
		assert(replies.length == 1, toJson(replies));
		auto error = jsonParse!ErrorMessage(replies[0]);
		string reason;
		final switch (failure)
		{
		case BackupFailure.open: reason = "pre-undo backup: backup operation unavailable"; break;
		case BackupFailure.fork:
			reason = "pre-undo backup: asynchronous fork failure";
			break;
		case BackupFailure.cleanup:
			reason = "pre-undo backup: asynchronous fork failure; child cleanup failed: cannot delete staged child";
			break;
		case BackupFailure.refusal: reason = "pre-undo backup: " ~ unavailable; break;
		case BackupFailure.handoff: reason = "backup handoff failed"; break;
		}
		assert(error.tid == tid && error.message == "Undo failed: " ~ reason, replies[0]);
		assert(opens == (failure == BackupFailure.refusal ? 0 : 1));
		assert(revertAgent.forkCalls == forksBeforeUndo + (nativeFork ? 1 : 0));
		assert(ending.reverts.length == 0);
		assert(reloads == 0, "Undo backup failure does not reset history");
		assert(exitEvents == exitsBeforeUndo + 1, "Undo stop must publish one session exit");
		assert(task.history.isLoaded && task.history.generation == initialGeneration);
		assert(task.history.length == editSeq + 2);
		auto edit = jsonParse!HistoryBoundaryEvent(parseRawTaskEnvelope(
			cast(string) task.history[editSeq].toGC()).event);
		assert(edit.type == "item/started" && edit.item_id == "unfinished-edit");
		assert(jsonParse!HistoryBoundaryEvent(parseRawTaskEnvelope(
			task.history.lastEventContents()).event).type == "process/exit");
		assert(task.status == TaskStatus.completed);
		assert(appliedStops == 1, "Undo backup failure must apply the stopped status exactly once");
		assert(stoppedMarks.length && stoppedMarks[0] == 1,
			"The completed stop must mark the catalog while the history lease is held");
		assert(task.historyOperations == 0, "The failed undo releases the history lease");
		runner.host_.applyTaskTransition = &applyStopStatus;
		runner.host_.catalogChanged = (int) {};
		assert(task.nativeUndoState == NativeUndoState.idle && !task.undoStopInProgress);
		assert(task.applyCodexUndoStopStatus is null);
	}
}

unittest
{
	import cydo.agent.drivers.codex : deliverCodexUserEchoForTest, makeCodexSubmissionSessionForTest;
	import cydo.agent.session : AgentSubmissionReceipt, SubmissionHistoryCancelled;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : ContentBlock, TranslatedEvent;

	TaskData task = TaskData(1, "local", "/tmp");
	task.status = TaskStatus.active;
	auto stop = new Promise!ProcessState;
	task.installProcessQueue(new TaskProcessQueue(
		(ProcessState goal) => stop, ProcessState.Alive));

	void delegate(int) replyThenExit;
	auto session = makeCodexSubmissionSessionForTest(1, replyThenExit);
	int published;
	session.onOutput = (TranslatedEvent) { ++published; };
	Exception rejection;
	session.sendMessage([ContentBlock("text", "pending before undo")]).then(
		(AgentSubmissionReceipt) { assert(false, "invalidated receipt succeeded"); },
		(Exception e) { rejection = e; }).ignoreResult();

	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int) => &task,
		sessionForTask: (int) => session,
		historyOperationsChanged: (int) {},
		requestTaskDead: (int id, void delegate() granted, EndMode mode) => task.processQueue.requestDead(granted),

	));
	auto transaction = service.new CodexRevert(MutationReplySocket.init, 1, null);
	transaction.backedUp();
	transaction.stop(delegate void() { assert(false, "stop unexpectedly completed"); });
	drainNextTicksAndDueTimers();
	assert(task.undoStopInProgress && cast(SubmissionHistoryCancelled) rejection);
	deliverCodexUserEchoForTest(session, "pending before undo");
	replyThenExit(0);
	drainNextTicksAndDueTimers();
	assert(published == 0);
}

version (unittest) import cydo.workflow.sessions.task_runner : TaskSessionRunner, TaskSessionRunnerHost;

version (unittest) package(cydo) final class MutationTestRunner : TaskSessionRunner
{
	import cydo.runtime.launch.types : NativeHistoryProfile;

	private string sharedTmpPath_;
	NativeHistoryProfile testLaunchProfile;
	string[string] testLaunchEnv;

	this(string fixtureRoot, TaskSessionRunnerHost host)
	{
		import std.file : mkdir;
		import std.path : buildPath;
		import cydo.runtime.config : CydoConfig;
		import cydo.runtime.launch.types : AgentScopeHost;

		auto config = new CydoConfig;
		host.currentConfig = () => config;
		host.currentAgentScopeHost = () => Nullable!AgentScopeHost.init;
		if (host.broadcastHistoryOperations is null)
			host.broadcastHistoryOperations = (int) {};
		super(withTestAdmissionDefaults(host));
		sharedTmpPath_ = buildPath(fixtureRoot, "shared-tmp");
		mkdir(sharedTmpPath_);
	}

	override TaskSessionLaunch prepareTaskSessionLaunch(int, TaskAgent, const(TaskTypeDef)*, GitMetadataSource gitMetadata)
	{
		TaskSessionLaunch launch;
		launch.processLaunch.sandbox.sharedTmpPath = sharedTmpPath_;
		launch.processLaunch.nativeHistoryProfile = testLaunchProfile;
		launch.processLaunch.sandbox.env = testLaunchEnv;
		return launch;
	}
}

@("JSONL undo of unbound history waits for the Dead transition")
unittest
{
	import std.file : write;
	import std.path : buildPath;

	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.workflow.sessions.task_runner : YieldGateTestSession;

	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum retained = `{"type":"user","uuid":"first","message":{"content":"keep me"}}` ~ "\n";
	enum removed = `{"type":"user","uuid":"undo","message":{"content":"undo me"}}` ~ "\n";
	write(path, retained ~ removed);

	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask("local", scratch.path, "claude");
	auto task = TaskData(tid, "local", scratch.path);
	task.agentName = "claude";
	task.agentSessionId = "session";
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path),
		task.agentSessionId, path);
	auto session = new YieldGateTestSession;
	auto dead = new Promise!ProcessState;
	ProcessState[] goals;
	task.installProcessQueue(new TaskProcessQueue((ProcessState goal) {
		goals ~= goal;
		assert(goal == ProcessState.Dead);
		return dead;
	}, ProcessState.Alive));

	TaskData backup;
	TaskData* getTask(int id) { return id == tid ? &task : id == backup.tid ? &backup : null; }
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: &getTask));
	int stopRequests;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		getTask: &getTask,
		putTask: (int, TaskData data) { move(data, backup); },
		persistence: () => &persistence,

		historyOwner: (int) => HistoryOwner.unbound,
		sessionForTask: (int) => session,
		nativeSessionState: (int) => NativeSessionState.liveBusy,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		readHistorySnapshot: &pipeline.readHistorySnapshot,
		requireLiveHistoryLaunch: delegate ProcessLaunch(int, const ref HistoryAccess) {
			assert(false, "An unbound owner has no live history launch");
		},
		holdTaskDead: (int id, Promise!void delegate() granted, EndMode mode) {
			assert(id == tid && mode == EndMode.cancelTurn && task.undoStopInProgress);
			++stopRequests;
			return task.processQueue.requestDead(granted);
		},
		invalidateJsonlLineage: (int) {},


		prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) =>
			HistoryForkDestination("backup", buildPath(scratch.path, "backup.jsonl")),
		setRelationType: &persistence.setRelationType,
		setTitle: &persistence.setTitle,
		makeProcessQueueSF: (int) => delegate(ProcessState goal) => resolve(goal),
		broadcastTaskCreated: (TaskCreatedMessage) {},
		emitTaskReload: (int, TaskReloadReason, string) {},
		wakeSession: (int, TaskWakeWrite) => resolve(),
	));

	string[] replies;
	void reply(Data data) { replies ~= cast(string) data.toGC(); }
	auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "undo",
		dry_run: true, revert_conversation: true);
	service.handleUndoTaskMsg(&reply, request);
	assert(replies.length == 1);
	request.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
	request.dry_run = false;
	replies = null;
	service.handleUndoTaskMsg(&reply, request);
	drainNextTicks();
	assert(stopRequests == 1 && goals == [ProcessState.Dead]);
	assert(task.undoStopInProgress && task.processQueue.deadPending);
	assert(readText(path) == retained ~ removed && replies.length == 0);

	dead.fulfill(ProcessState.Dead);
	drainNextTicks();
	assert(!task.undoStopInProgress && !task.processQueue.deadPending);
	assert(readText(path) == retained);
	assert(replies.length == 1);
	auto result = jsonParse!UndoResultMessage(replies[0]);
	assert(result.type == "undo_result" && result.tid == tid);
}

@("Message editing refuses an unbound history owner and leaves the transcript intact")
unittest
{
	import std.file : write;
	import std.path : buildPath;

	import ae.net.asockets : DisconnectType;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum original = `{"type":"user","uuid":"user-id","message":{"content":"original"}}` ~ "\n";
	write(path, original);

	enum tid = 1;
	auto task = TaskData(tid, "local", scratch.path);
	task.agentSessionId = "existing-session";
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path),
		task.agentSessionId, path);
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int id) => id == tid ? &task : null,
		historyOwner: (int) => HistoryOwner.unbound,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		invalidateJsonlLineage: (int) {},
		emitTaskReload: (int, TaskReloadReason, string) {},
	));
	auto socket = new TestClient;
	scope(exit) socket.disconnect("test complete", DisconnectType.requested);
	service.handleEditMessage(&socket.sendForTest, WsMessage(type: WsRequestType.edit_message, tid: tid,
		anchor: "user-id", content: JSONFragment(toJson("replacement"))));
	assert(readText(path) == original);
	assert(socket.sent.length == 1);
	auto reply = jsonParse!ErrorMessage(socket.sent[0]);
	assert(reply.type == "error" && reply.tid == tid
		&& reply.message == "Stop the session before editing messages");
}

@("Pi mutation handlers reject even a supplied history boundary")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("pi-mutation");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum original = import("pi/aborted-tool.jsonl");
	write(path, original);
	enum tid = 1;
	auto task = TaskData(tid, "local", scratch.path);
	task.agentSessionId = "session";
	auto agent = new PiAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path),
		task.agentSessionId, path);
	auto snapshot = HistorySnapshot(original, null,
		[HistorySnapshotBoundary(HistoryBoundary("prompt", HistoryBoundaryKind.user, "checkpoint"),
			false, 2, 2)]);
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int id) => id == tid ? &task : null,
		taskCreationRefusal: (const TaskData*) => cast(string) null,
		historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		historyOwner: (int) => HistoryOwner.none,
		nativeSessionState: (int) => NativeSessionState.dead,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		readHistorySnapshot: (int, HistoryAccess) => snapshot,
	));

	auto socket = new TestClient;
	scope (exit) socket.disconnect("test complete", DisconnectType.requested);
	MutationReply reply = (Data data) { socket.sent ~= cast(string) data.toGC(); };
	service.handleForkTaskMsg(reply, WsMessage(type: WsRequestType.fork_task, tid: tid, anchor: "prompt"));
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "prompt",
		dry_run: true, revert_conversation: true));
	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "prompt",
		revert_conversation: true, revert_files: true));
	drainNextTicks();
	service.handleEditMessage(&socket.sendForTest, WsMessage(type: WsRequestType.edit_message, tid: tid, anchor: "prompt"));
	service.handleEditRawEvent(&socket.sendForTest, WsMessage(type: WsRequestType.edit_raw_event, tid: tid, seq: 0));
	assert(socket.sent.length == 5);
	foreach (raw; socket.sent)
		assert(jsonParse!ErrorMessage(raw).type == "error");
	assert(readText(path) == original);
}

@("Claude undo preview ignores an unterminated rewind marker")
unittest
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	enum tid = 71;
	enum sessionId = "session";
	enum history = `{"type":"user","uuid":"first","message":{"content":"hello"}}` ~ "\n"
		~ `{"type":"user","uuid":"prompt","message":{"content":"undo me"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"reply","message":{"id":"M","content":[{"type":"text","text":"reply"}]}}` ~ "\n"
		~ `{"type":"last-prompt","leafUuid":"missing","rewound":true}`;
	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, history);
	scope(exit) remove(path);

	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), sessionId, path);
	auto task = TaskData(tid, "local", scratch.path);
	task.agentName = "claude";
	task.agentSessionId = sessionId;

	HistoryEventPipelineHost pipelineHost;
	pipelineHost.getTask = (int value) => value == tid ? &task : null;
	pipelineHost.resolveTaskHistory = (int) => TaskHistoryResolution.access(access);
	auto pipeline = new HistoryEventPipeline(pipelineHost);

	TaskMutationServiceHost host;
	host.getTask = pipelineHost.getTask;
	host.resolveTaskHistory = pipelineHost.resolveTaskHistory;
	host.readHistorySnapshot = &pipeline.readHistorySnapshot;

	host.nativeSessionState = (int) => NativeSessionState.dead;
	host.sessionForTask = (int) => null;
	auto service = makeTestTaskMutationService(host);
	string[] replies;
	service.handleUndoTaskMsg((Data data) { replies ~= cast(string) data.toGC(); },
		WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "prompt", dry_run: true,
			revert_conversation: true, correlation_id: "preview"));
	assert(replies.length == 1);
	auto preview = jsonParse!UndoPreviewMessage(replies[0]);
	assert(preview.type == "undo_preview" && preview.correlation_id == "preview"
		&& preview.messages_removed == 2);
}

@("Claude undo reports file skips and refuses conversation rewind after file failure")
unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : reject;
	import cydo.agent.contract : FileRewind, RewindResult;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : FileRevertSkips;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.algorithm : canFind;
	import std.file : write;
	import std.path : buildPath;

	enum anchor = "second";
	enum output = "Files rewound to state at message " ~ anchor;
	enum failure = "No files were restored: backup missing";

	class RewindAgent : ClaudeCodeAgent
	{
		override Promise!RewindResult rewindFiles(string, string target, ProcessLaunch)
		{
			assert(target == anchor);
			return resolve(RewindResult(true, output, Nullable!FileRevertSkips(FileRevertSkips(1))));
		}
	}

	class RewindSession : ClaudeCodeSession
	{
		FileRewind result;
		FileRevertPreview preview;
		bool failFiles;
		this() { super("cat"); }

		override Promise!(Nullable!FileRevertPreview) previewFileRewind(string target)
		{
			assert(target == anchor);
			return resolve(Nullable!FileRevertPreview(preview));
		}

		override Promise!FileRewind rewindFiles(string target)
		{
			assert(target == anchor);
			return failFiles ? reject!(FileRewind, Exception)(new Exception(failure)) : resolve(result);
		}

		override Promise!void rewindConversation(string, string, void delegate(string))
		{
			assert(false, "Conversation rewind must not be sent after a file rewind failure");
		}
	}

	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum original = `{"type":"user","uuid":"first","message":{"content":"keep me"}}` ~ "\n"
		~ `{"type":"user","uuid":"second","parentUuid":"first","message":{"content":"undo me"}}` ~ "\n";
	write(path, original);

	enum tid = 1;
	auto task = TaskData(tid, "local", scratch.path);
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Dead));
	task.agentName = "claude";
	task.agentSessionId = "session";
	auto agent = new RewindAgent;
	auto session = new RewindSession;
	scope (exit)
	{
		session.end(EndMode.finishTurn);
		socketManager.loop();
	}
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto access = HistoryAccess(agent, profile, task.agentSessionId, path);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task));
	bool live = true;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int) => &task,
		historySourceAgent: (const TaskData* source) => testTaskAgent(source.agentName, agent),
		historyOwner: (int) => HistoryOwner.none,
		nativeSessionState: (int) => live ? NativeSessionState.liveReady : NativeSessionState.dead,
		sessionForTask: (int) => live ? session : null,
		writableSession: (int) => live ? session : null,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		readHistorySnapshot: &pipeline.readHistorySnapshot,
		holdTaskDead: (int, Promise!void delegate() granted, EndMode) => task.processQueue.requestDead(granted),
		prepareHistoryOperationLaunch: (int, HistoryOperationLaunchContext) {
			TaskSessionLaunch launch;
			launch.processLaunch.nativeHistoryProfile = profile;
			return launch;
		},

		emitTaskReload: (int, TaskReloadReason, string) {},
	));

	string run(WsMessage request)
	{
		string[] replies;
		service.handleUndoTaskMsg((Data data) { replies ~= cast(string) data.toGC(); }, request);
		drainNextTicks();
		assert(replies.length == 1, toJson(replies));
		return replies[0];
	}

	auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: anchor,
		dry_run: true, revert_files: true);
	session.preview.files_changed = (string[]).init;
	auto raw = run(request);
	auto preview = jsonParse!UndoPreviewMessage(raw);
	assert(preview.type == "undo_preview" && !preview.can_revert_files && preview.file_changes.isNull, raw);
	assert(!raw.canFind(`"file_changes"`), raw);

	session.preview.failed_backup_files = 1;
	raw = run(request);
	preview = jsonParse!UndoPreviewMessage(raw);
	assert(preview.type == "undo_preview" && !preview.can_revert_files, raw);
	assert(preview.file_changes.get.failed_backup_files == 1, raw);
	request.expected_scope = preview.scope_;
	request.dry_run = false;

	session.result = FileRewind(output);
	raw = run(request);
	auto result = jsonParse!UndoResultMessage(raw);
	assert(result.type == "undo_result" && result.output == output && !raw.canFind(`"files_skipped"`), raw);

	session.result.skipped = FileRevertSkips(2, Nullable!uint(1));
	raw = run(request);
	result = jsonParse!UndoResultMessage(raw);
	assert(result.type == "undo_result" && result.output == output, raw);
	assert(result.files_skipped.get.total == 2 && result.files_skipped.get.failed_backup.get == 1, raw);

	session.failFiles = true;
	request.revert_conversation = true;
	raw = run(request);
	auto error = jsonParse!ErrorMessage(raw);
	assert(error.type == "error" && error.message == "File revert failed: " ~ failure, raw);
	assert(readText(path) == original);

	live = false;
	request.revert_conversation = false;
	raw = run(request);
	result = jsonParse!UndoResultMessage(raw);
	assert(result.type == "undo_result" && result.output == output, raw);
	assert(result.files_skipped.get.total == 1 && !raw.canFind(`"failed_backup"`), raw);
}

@("Claude fallback undo rejects contiguity violations in the post-stop file")
unittest
{
	import ae.utils.promise : resolve;
	import cydo.agent.contract : RewindResult;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.algorithm : canFind;
	import std.file : exists, remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	class RewindAgent : ClaudeCodeAgent
	{
		int calls;
		override Promise!RewindResult rewindFiles(string, string, ProcessLaunch)
		{
			calls++;
			return resolve(RewindResult(false, "unexpected file rewind"));
		}
	}
	enum tid = 57;
	enum first = `{"type":"user","uuid":"first","message":{"content":"hello"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"a1","message":{"id":"M","content":[{"type":"text","text":"first"}]}}` ~ "\n";
	enum current = first ~ `{"type":"user","uuid":"undo","message":{"content":"undo me"}}` ~ "\n";
	enum suffix = `{"type":"assistant","uuid":"a2","message":{"id":"M","content":[{"type":"text","text":"second"}]}}` ~ "\n";
	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	scope(exit) remove(path);

	write(path, current);
	auto agent = new RewindAgent;
	auto profile = NativeHistoryProfile(agent.driver, tempDir());
	auto access = HistoryAccess(agent, profile, "session", path);
	auto task = TaskData(tid, "local", tempDir());
	task.agentName = "claude";
	auto gitConfig = buildPath(scratch.path, "cydo-gitconfig-contiguity");
	write(gitConfig, "[user]\n\tname = Test\n");
	ProcessLaunch launch;
	launch.nativeHistoryProfile = profile;
	auto lease = launch.ownArtifacts();
	launch.artifacts.adopt(gitConfig);
	task.installLaunch(lease);
	task.installProcessQueue(new TaskProcessQueue((ProcessState goal) {
		write(path, current ~ suffix);
		task.releaseLaunch();
		assert(exists(gitConfig));
		return resolve(goal);
	}, ProcessState.Alive));
	TaskMutationServiceHost host;
	host.getTask = (int) => &task;
	host.historySourceAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
	host.sessionForTask = (int) => null;
	host.invalidateJsonlLineage = (int) {};
	host.holdTaskDead = (int, Promise!void delegate() granted, EndMode) => task.processQueue.requestDead(granted);
	host.emitTaskReload = (int, TaskReloadReason, string) {};
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: host.getTask));
	host.readHistorySnapshot = &pipeline.readHistorySnapshot;
	string[] replies;
	auto ws = MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); });
	auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "undo",
		revert_conversation: true, revert_files: true);
	auto boundary = HistoryBoundary("undo", HistoryBoundaryKind.user, "undo");
	(makeTestTaskMutationService(host)).fallbackUndoAfterStop(ws, tid, UndoRequest(request), boundary,
		access, launch);
	drainNextTicks();
	assert(!exists(gitConfig));
	assert(agent.calls == 0 && readText(path) == current ~ suffix);
	assert(replies.length == 1 && replies[0].canFind(
		"Claude API message records must be contiguous among boundaries [line 4, field message.id]"));
}

@("Claude fallback undo rejects a target that changed while stopping")
unittest
{
	import ae.utils.promise : resolve;
	import cydo.agent.contract : RewindResult;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	class RewindAgent : ClaudeCodeAgent
	{
		int calls;
		override Promise!RewindResult rewindFiles(string, string, ProcessLaunch)
		{
			calls++;
			return resolve(RewindResult(false, "unexpected file rewind"));
		}
	}

	enum tid = 57;
	enum first = `{"type":"user","uuid":"first","message":{"content":"hello"}}` ~ "\n";
	enum target = `{"type":"user","uuid":"undo","message":{"content":"undo me"}}` ~ "\n";
	enum current = first ~ target;
	enum assistant = `{"type":"assistant","uuid":"reply","message":{"id":"undo","content":[{"type":"text","text":"reply"}]}}` ~ "\n";
	enum changedFirst = `{"type":"user","uuid":"first","message":{"content":"changed hello"}}` ~ "\n";
	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	scope(exit) remove(path);

	// A conversation-only request isolates the kind check from checkpoint comparison.
	foreach (revertFiles; [false, true])
	{
		write(path, current);
		auto changed = changedFirst ~ (revertFiles ? target : assistant);
		auto agent = new RewindAgent;
		auto profile = NativeHistoryProfile(agent.driver, scratch.path);
		auto access = HistoryAccess(agent, profile, "session", path);
		auto task = TaskData(tid, "local", scratch.path);
		task.agentName = "claude";
		task.installProcessQueue(new TaskProcessQueue((ProcessState goal) {
			write(path, changed);
			return resolve(goal);
		}, ProcessState.Alive));
		TaskMutationServiceHost host;
		host.getTask = (int) => &task;
		host.historySourceAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
		host.sessionForTask = (int) => null;
		host.invalidateJsonlLineage = (int) {};
		host.holdTaskDead = (int, Promise!void delegate() granted, EndMode) => task.processQueue.requestDead(granted);
		host.emitTaskReload = (int, TaskReloadReason, string) {};
		host.prepareHistoryForkDestination = delegate HistoryForkDestination(int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) {
			assert(false, "Undo attempted to back up history after the target changed");
		};
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: host.getTask));
		host.readHistorySnapshot = &pipeline.readHistorySnapshot;
		string[] replies;
		auto ws = MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); });
		auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "undo",
			revert_conversation: true, revert_files: revertFiles);
		auto boundary = HistoryBoundary("undo", HistoryBoundaryKind.user,
			revertFiles ? "previous-checkpoint" : "undo");
		ProcessLaunch launch;
		launch.nativeHistoryProfile = profile;
		auto lease = launch.ownArtifacts();
		scope (exit) lease.release();
		(makeTestTaskMutationService(host)).fallbackUndoAfterStop(ws, tid, UndoRequest(request), boundary,
			access, launch);
		drainNextTicks();
		assert(replies.length == 1, toJson(replies));
		assert(jsonParse!ErrorMessage(replies[0]).message
			== "The undo target changed while preparing undo [field "
				~ (revertFiles ? "checkpoint_uuid" : "message.id") ~ "]", replies[0]);
		assert(readText(path) == changed, "Undo changed the transcript after the target changed");
		assert(agent.calls == 0, "Undo rewound files after the checkpoint changed");
	}
}

@("Claude fallback undo uses the validated source even if the file is replaced")
unittest
{
	import ae.utils.promise : resolve;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("mu");
	auto dir = scratch.path;
	auto path = buildPath(dir, "current.jsonl");
	auto destination = HistoryForkDestination("backup", buildPath(dir, "backup.jsonl"));
	enum target = `{"type":"user","uuid":"undo","message":{"content":"undo me"}}` ~ "\n";
	enum currentPrefix = `{"type":"user","uuid":"first","message":{"content":"current"}}` ~ "\n";
	enum current = currentPrefix ~ target;
	enum replacement = `{"type":"user","uuid":"first","message":{"content":"replacement"}}` ~ "\n" ~ target;
	write(path, current);

	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask("", dir);
	TaskTable tasks;
	auto source = TaskData(tid, "local", dir);
	source.agentName = "claude";
	source.installProcessQueue(new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Alive));
	tasks[tid] = move(source);
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, dir), "session", path);

	auto getTask = (int id) => id in tasks;
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: getTask));
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		getTask: getTask,
		putTask: (int id, TaskData task) { tasks[id] = move(task); },
		persistence: () => &persistence,
		sessionForTask: (int) => null,
		invalidateJsonlLineage: (int) {},
		holdTaskDead: (int id, Promise!void delegate() granted, EndMode) => getTask(id).processQueue.requestDead(granted),
		emitTaskReload: (int, TaskReloadReason, string) {},
		readHistorySnapshot: &pipeline.readHistorySnapshot,
		prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) {
			assert(readText(path) == currentPrefix ~ target);
			write(path, replacement);
			return destination;
		},
		setRelationType: (int id, string relation) { persistence.setRelationType(id, relation); },
		setTitle: (int id, string title) { persistence.setTitle(id, title); },
		makeProcessQueueSF: delegate (int) { return delegate (ProcessState state) { return resolve(state); }; },
		broadcastTaskCreated: (TaskCreatedMessage) {},
	));
	string[] replies;
	auto ws = MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); });
	auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "undo", revert_conversation: true);
	service.fallbackUndoAfterStop(ws, tid, UndoRequest(request), HistoryBoundary("undo", HistoryBoundaryKind.user),
		access, ProcessLaunch.init);
	drainNextTicks();
	assert(replies.length == 1 && jsonParse!UndoResultMessage(replies[0]).type == "undo_result");
	assert(readText(path) == currentPrefix && readText(destination.path) == currentPrefix ~ target);
}

@("Fallback undo backs up turns the owner completed before the stop")
unittest
{
	import ae.utils.promise : resolve;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.file : append, write;
	import std.path : buildPath;

	enum kept = `{"type":"user","uuid":"first","message":{"content":"first"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"a1","parentUuid":"first","message":{"id":"m1","content":[{"type":"text","text":"first reply"}]}}` ~ "\n";
	enum undone = `{"type":"user","uuid":"undo","parentUuid":"a1","message":{"content":"undo me"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"a2","parentUuid":"undo","message":{"id":"m2","content":[{"type":"text","text":"second reply"}]}}` ~ "\n";
	enum later = `{"type":"user","uuid":"later","parentUuid":"a2","message":{"content":"later"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"a3","parentUuid":"later","message":{"id":"m3","content":[{"type":"text","text":"third reply"}]}}` ~ "\n";

	foreach (bound; [false, true])
	{
		auto scratch = TestDir("mu");
		auto dir = scratch.path;
		auto path = buildPath(dir, "current.jsonl");
		auto destination = HistoryForkDestination("backup", buildPath(dir, "backup.jsonl"));
		write(path, kept ~ undone);

		auto persistence = Persistence(":memory:", Durability.fast);
		auto tid = persistence.createTask("", dir);
		TaskTable tasks;
		auto source = TaskData(tid, "local", dir);
		source.agentName = "claude";
		source.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			assert(state == ProcessState.Dead);
			append(path, later);
			return resolve(state);
		}, ProcessState.Alive));
		tasks[tid] = move(source);
		auto agent = new ClaudeCodeAgent;
		auto profile = NativeHistoryProfile(agent.driver, dir);
		auto access = HistoryAccess(agent, profile, "session", path);

		auto getTask = (int id) => id in tasks;
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: getTask));
		auto service = makeTestTaskMutationService(TaskMutationServiceHost(
			historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
			getTask: getTask,
			putTask: (int id, TaskData task) { tasks[id] = move(task); },
			persistence: () => &persistence,
			sessionForTask: (int) => null,
			invalidateJsonlLineage: (int) {},
			holdTaskDead: (int id, Promise!void delegate() granted, EndMode) => getTask(id).processQueue.requestDead(granted),
			emitTaskReload: (int, TaskReloadReason, string) {},
			readHistorySnapshot: &pipeline.readHistorySnapshot,
			prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) => destination,
			setRelationType: (int id, string relation) { persistence.setRelationType(id, relation); },
			setTitle: (int id, string title) { persistence.setTitle(id, title); },
			makeProcessQueueSF: delegate (int) { return delegate (ProcessState state) { return resolve(state); }; },
			broadcastTaskCreated: (TaskCreatedMessage) {},
		));
		string[] replies;
		auto ws = MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); });
		auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "undo", revert_conversation: true);
		ProcessLaunch launch;
		if (bound)
			launch.nativeHistoryProfile = profile;
		service.fallbackUndoAfterStop(ws, tid, UndoRequest(request), HistoryBoundary("undo", HistoryBoundaryKind.user),
			access, launch);
		drainNextTicks();
		assert(replies.length == 1, toJson(replies));
		auto reply = jsonParse!UndoResultMessage(replies[0]);
		assert(reply.type == "undo_result" && reply.tid == tid, replies[0]);
		assert(readText(path) == kept);
		assert(readText(destination.path) == kept ~ undone ~ later);
	}
}

@("Claude history cuts use the replay span when an inactive record shares the anchor")
unittest
{
	import ae.utils.promise : resolve;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.exception : collectException;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	enum rootPrompt = `{"type":"user","uuid":"root","message":{"content":"first"}}` ~ "\n";
	enum first = `{"type":"assistant","uuid":"first","parentUuid":"root","message":{"id":"M","content":[{"type":"text","text":"first"}]}}` ~ "\n";
	enum second = `{"type":"assistant","uuid":"second","parentUuid":"first","message":{"id":"M","content":[{"type":"text","text":"second"}]}}` ~ "\n";
	enum dead = `{"type":"assistant","uuid":"abandoned","parentUuid":"discard","message":{"id":"M","content":[{"type":"text","text":"abandoned"}]}}` ~ "\n";
	enum earlyAbandoned = `{"type":"user","uuid":"discard","parentUuid":"root","message":{"content":"abandoned"}}` ~ "\n"
		~ dead ~ `{"type":"last-prompt","leafUuid":"root","rewound":true,"cutUuid":"discard"}` ~ "\n";
	enum lateAbandoned = `{"type":"user","uuid":"discard","parentUuid":"second","message":{"content":"abandoned"}}` ~ "\n"
		~ dead ~ `{"type":"last-prompt","leafUuid":"second","rewound":true,"cutUuid":"discard"}` ~ "\n";

	foreach (inactiveFirst; [true, false])
	{
		auto scratch = TestDir("mu");
		auto dir = scratch.path;
		auto path = buildPath(dir, "source.jsonl");
		auto kept = rootPrompt ~ (inactiveFirst ? earlyAbandoned : "");
		auto forked = kept ~ first ~ second;
		auto content = forked ~ (inactiveFirst ? "" : lateAbandoned);
		enum partial = `{"type":"assistant"`;
		write(path, content);

		auto persistence = Persistence(":memory:", Durability.fast);
		auto tid = persistence.createTask("", dir);
		auto task = TaskData(tid, "local", dir);
		task.agentName = "claude";
		task.agentSessionId = "source";
		task.installProcessQueue(new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Alive));
		TaskData backup;
		auto agent = new ClaudeCodeAgent;
		auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, dir), "source", path);
		auto getTask = (int id) => id == tid ? &task : &backup;
		auto resolveHistory = (int) => TaskHistoryResolution.access(access);
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: getTask));
		auto invalid = collectException!ClaudeHistoryError(pipeline.validateHistorySnapshot(tid, access,
			rootPrompt ~ `{"type":"user","uuid":` ~ "\n"));
		assert(invalid !is null && invalid.sessionPath == path && invalid.physicalLine.get == 2);
		auto snapshot = pipeline.readHistorySnapshot(tid, access);
		HistorySnapshotBoundary entry;
		assert(snapshot.find("M", entry) && !entry.opensConversation);
		assert(entry.firstLine == (inactiveFirst ? 5 : 2) && entry.lastLine == entry.firstLine + 1);
		assert((inactiveFirst ? 3 : 5) in snapshot.ineligible);

		auto child = HistoryForkDestination("child", buildPath(dir, "child.jsonl"));
		assert(forkTask(persistence, tid, access, snapshot.content, entry.lastLine, dir,
			"local", "child", child, &agent.rewriteSessionId, &agent.historyLinesDependentOn).tid > 0);
		assert(readText(child.path) == forked);

		auto destination = HistoryForkDestination("backup", buildPath(dir, "backup.jsonl"));
		auto service = makeTestTaskMutationService(TaskMutationServiceHost(
			historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
			getTask: getTask,
			putTask: (int id, TaskData data) { move(data, backup); },
			persistence: () => &persistence,
			resolveTaskHistory: resolveHistory,

			nativeSessionState: (int) => NativeSessionState.dead,
			readHistorySnapshot: &pipeline.readHistorySnapshot,
			sessionForTask: (int) => null,
			invalidateJsonlLineage: (int) {},
			holdTaskDead: (int, Promise!void delegate() granted, EndMode) => task.processQueue.requestDead(granted),
			emitTaskReload: (int, TaskReloadReason, string) {},
			prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) {
				assert(readText(path) == content ~ partial);
				return destination;
			},
			setRelationType: &persistence.setRelationType,
			setTitle: &persistence.setTitle,
			makeProcessQueueSF: delegate (int) { return delegate (ProcessState state) { return resolve(state); }; },
			broadcastTaskCreated: (TaskCreatedMessage) {},
		));
		string[] replies;
		void reply(Data data) { replies ~= cast(string) data.toGC(); }
		auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "M", dry_run: true,
			revert_conversation: true);
		service.handleUndoTaskMsg(&reply, request);
		assert(replies.length == 1 && jsonParse!UndoPreviewMessage(replies[0]).messages_removed == 2);

		task.agentSessionId = null;
		// A partial suffix selects truncation while the validated rows still
		// determine the cut and the full backup.
		write(path, content ~ partial);
		replies = null;
		request.dry_run = false;
		service.fallbackUndoAfterStop(MutationReplySocket(&reply), tid, UndoRequest(request), entry.boundary,
			access, ProcessLaunch.init);
		drainNextTicks();
		assert(replies.length == 1 && jsonParse!UndoResultMessage(replies[0]).type == "undo_result");
		assert(readText(path) == kept && readText(destination.path) == content);
	}
}

@("Claude append undo skips a legacy resume copy of a rewound reply")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.file : write;
	import std.path : buildPath;
	import std.string : replace;

	enum activeUuid = "10000000-0000-4000-8000-000000000001";
	enum root = `{"type":"user","uuid":"root","message":{"content":"first"}}` ~ "\n";
	enum abandoned = `{"type":"user","uuid":"discard","parentUuid":"root","message":{"content":"abandoned"}}` ~ "\n";
	enum original = `{"type":"assistant","uuid":"original","parentUuid":"discard","timestamp":"2026-11-26T13:12:11.299Z","requestId":"req_old","message":{"id":"msg_shared","content":[{"type":"text","text":"old"}]}}` ~ "\n";
	enum marker = `{"type":"last-prompt","leafUuid":"root","rewound":true,"cutUuid":"discard"}` ~ "\n";
	auto copy = original.replace(`"uuid":"original"`, `"uuid":"copy"`);
	enum prompt = `{"type":"user","uuid":"next","parentUuid":"root","message":{"content":"next prompt"}}` ~ "\n";
	enum reply = `{"type":"assistant","uuid":"` ~ activeUuid
		~ `","parentUuid":"next","message":{"id":"msg_shared","content":[{"type":"text","text":"new"}]}}` ~ "\n";

	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "source.jsonl");
	write(path, root ~ abandoned ~ original ~ marker ~ copy ~ prompt ~ reply);

	auto task = TaskData(1, "local", scratch.path);
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), "source", path);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task));
	auto snapshot = pipeline.readHistorySnapshot(task.tid, access);
	assert(3 in snapshot.ineligible && 5 in snapshot.ineligible);

	auto plan = TaskMutationService.planJsonlUndo(snapshot, "msg_shared", agent, NativeSessionState.dead, false, false);
	assert(!plan.refusal.length && plan.entry.firstLine == 7);
	assert(plan.appendUndo.append, "The active reply supports append-only undo");
	assert(plan.appendUndo.cutUuid == activeUuid && plan.appendUndo.leafUuid == "next");
}

@("Claude append undo can follow an active row through replay-hidden resume parents")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_tracker : legacyResumeRows, legacyResumeContinuation;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.array : join, replace;
	import std.file : write;
	import std.path : buildPath;

	enum first = "20000000-0000-4000-8000-000000000001";
	enum later = "20000000-0000-4000-8000-000000000002";
	enum finalReply = "20000000-0000-4000-8000-000000000003";
	auto content = (legacyResumeRows ~ legacyResumeContinuation).join("\n") ~ "\n";
	content = content.replace(`"inspect"`, `"` ~ first ~ `"`)
		.replace(`"followup"`, `"` ~ later ~ `"`)
		.replace(`"followup-reply"`, `"` ~ finalReply ~ `"`);

	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "legacy.jsonl");
	write(path, content);
	auto task = TaskData(1, "local", scratch.path);
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), "legacy", path);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task));
	auto snapshot = pipeline.readHistorySnapshot(task.tid, access);
	assert(6 in snapshot.ineligible && 7 in snapshot.ineligible && 8 in snapshot.ineligible);

	foreach (i, anchor; [first, later, "msg-followup"])
	{
		auto plan = TaskMutationService.planJsonlUndo(snapshot, anchor, agent, NativeSessionState.dead, false, false);
		assert(plan.entry.firstLine == [1, 5, 9][i]);
		auto expectedUuid = i == 2 ? finalReply : anchor;
		assert(!plan.refusal.length && plan.appendUndo.append, "Expected append-only undo for " ~ anchor);
		assert(plan.appendUndo.cutUuid == expectedUuid);
	}
}

@("JSONL undo backs up complete rows beyond the last eligible boundary")
unittest
{
	import ae.utils.promise : resolve;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.array : replace;
	import std.file : write;
	import std.path : buildPath;

	enum prompt = `{"type":"user","uuid":"shared","sessionId":"source-session","message":{"content":"first"}}` ~ "\n";
	enum reply = `{"type":"assistant","uuid":"reply","parentUuid":"shared","sessionId":"source-session","message":{"id":"M","content":[{"type":"text","text":"reply"}]}}` ~ "\n";
	enum ambiguous = `{"type":"user","uuid":"shared","parentUuid":"reply","sessionId":"source-session","message":{"content":"second"}}` ~ "\n";
	enum boundaryless = `{"type":"file-history-snapshot","uuid":"trailing","sessionId":"source-session"}` ~ "\n";

	foreach (trailing; [ambiguous, boundaryless])
	{
		auto scratch = TestDir("mu");
		auto path = buildPath(scratch.path, "history.jsonl");
		auto destination = HistoryForkDestination("backup-session", buildPath(scratch.path, "backup.jsonl"));
		auto complete = prompt ~ reply ~ trailing;
		write(path, complete ~ `{"type":`);

		auto persistence = Persistence(":memory:", Durability.fast);
		auto tid = persistence.createTask("", scratch.path);
		TaskTable tasks;
		auto source = TaskData(tid, "local", scratch.path);
		source.agentName = "claude";
		source.installProcessQueue(new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Dead));
		tasks[tid] = move(source);
		auto agent = new ClaudeCodeAgent;
		auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), "source-session", path);
		auto getTask = (int id) => id in tasks;
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: getTask));
		auto service = makeTestTaskMutationService(TaskMutationServiceHost(
			getTask: getTask,
			historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
			putTask: (int id, TaskData task) { tasks[id] = move(task); },
			persistence: () => &persistence,
			sessionForTask: (int) => null,
			invalidateJsonlLineage: (int) {},
			holdTaskDead: (int id, Promise!void delegate() granted, EndMode) => getTask(id).processQueue.requestDead(granted),
			emitTaskReload: (int, TaskReloadReason, string) {},
			readHistorySnapshot: &pipeline.readHistorySnapshot,
			prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) => destination,
			setRelationType: &persistence.setRelationType,
			setTitle: &persistence.setTitle,
			makeProcessQueueSF: delegate (int) { return delegate (ProcessState state) { return resolve(state); }; },
			broadcastTaskCreated: (TaskCreatedMessage) {},
		));
		string[] replies;
		auto socket = MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); });
		auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "M", revert_conversation: true);
		service.fallbackUndoAfterStop(socket, tid, UndoRequest(request), HistoryBoundary("M", HistoryBoundaryKind.agent_turn),
			access, ProcessLaunch.init);
		drainNextTicks();
		assert(replies.length == 1 && jsonParse!UndoResultMessage(replies[0]).type == "undo_result");
		assert(readText(path) == prompt);
		assert(readText(destination.path) == complete.replace("source-session", "backup-session"));
	}
}

@("A verified native rewind reconciles after a reload removes its agent")
unittest
{
	import cydo.agent.resolver : resolveTaskAgentName;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.domain.tasks.model : PendingSubmission;
	import cydo.runtime.config : AgentConfig, CydoConfig;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import std.algorithm : canFind;
	import std.file : write;
	import std.path : buildPath;

	class RewindSession : ClaudeCodeSession
	{
		Promise!void reply;
		void delegate(string) commitMarker;

		this() { super("true"); }

		override Promise!void rewindConversation(string target, string lastSeen,
			void delegate(string markerRow) atMarker)
		{
			assert(target == "second" && lastSeen == "second");
			assert(reply is null);
			commitMarker = atMarker;
			return reply = new Promise!void;
		}
	}

	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum original =
		`{"type":"user","uuid":"first","message":{"content":"first"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"reply","parentUuid":"first","message":{"id":"m","content":[{"type":"text","text":"reply"}]}}` ~ "\n"
		~ `{"type":"user","uuid":"second","parentUuid":"reply","message":{"content":"second"}}` ~ "\n";
	enum marker = `{"type":"last-prompt","leafUuid":"reply","rewound":true,"cutUuid":"second"}`;
	enum rewind = marker ~ "\n";
	write(path, original);
	auto agent = new ClaudeCodeAgent;
	auto session = new RewindSession;
	scope (exit)
	{
		session.end(EndMode.finishTurn);
		socketManager.loop();
	}
	TaskData task = TaskData(1, "local", scratch.path);
	task.agentName = "rewind-claude";
	task.agentSessionId = "session";
	task.history.reset(Watermark.atBytes(original.length));
	task.pendingSubmissions ~= [PendingSubmission("keep", "first"), PendingSubmission("trim", "second")];
	auto originalLineage = task.history.lineage;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path),
		task.agentSessionId, path);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task));
	CydoConfig config;
	string[] diagnostics, replies;
	NativeUndoState[] publishedUndoStates;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int) => &task,
		historySourceAgent: (const TaskData* source) {
			auto name = resolveTaskAgentName(config, source.tid, source.agentName, true);
			return TaskAgent(name, name.configured is null ? null : agent);
		},
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),

		readHistorySnapshot: &pipeline.readHistorySnapshot,
		validateHistorySnapshot: &pipeline.validateHistorySnapshot,
		nativeSessionState: (int) => NativeSessionState.liveReady,
		sessionForTask: (int) => null,
		writableSession: (int) => session,

		appendTaskDiagnostic: (int, string subject, string body, TaskDiagnosticSeverity severity) {
			diagnostics ~= subject ~ ": " ~ body;
		},
		prepareHistoryForkDestination: delegate HistoryForkDestination(int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) {
			assert(false, "Native rewind must not create a backup");
		},
		invalidateJsonlLineage: (int) {},
		resetSubmissionLineage: (int, Watermark watermark, TaskReloadReason reason, string anchor) {
			assert(reason == TaskReloadReason.undo && anchor == "second");
			task.history.reset(watermark);
		},
		attachClaudeRewindPrefix: (int, string prefix) { assert(prefix == original ~ rewind); },
		historyOperationsChanged: (int) { publishedUndoStates ~= task.nativeUndoState; },
	));
	auto request = WsMessage(type: WsRequestType.undo_task, tid: 1, anchor: "second", revert_conversation: true);
	void receive(Data data) { replies ~= cast(string) data.toGC(); }
	config.agents[task.agentName] = AgentConfig.init;
	auto previewRequest = request;
	previewRequest.dry_run = true;
	service.handleUndoTaskMsg(&receive, previewRequest);
	assert(replies.length == 1);
	request.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
	replies = null;
	config.agents.remove(task.agentName);
	service.handleUndoTaskMsg(&receive, request);
	assert(session.reply is null && task.nativeUndoState == NativeUndoState.idle);
	assert(replies.length == 1 && jsonParse!ErrorMessage(replies[0]).message.canFind("Unknown configured agent"));
	assert(task.history.lineage == originalLineage && task.pendingSubmissions.length == 2);
	assert(diagnostics.length == 1 && diagnostics[0].canFind("Undo failed"));

	replies = null;
	diagnostics = null;
	config.agents[task.agentName] = AgentConfig.init;
	service.handleUndoTaskMsg(&receive, request);
	drainNextTicks();
	assert(session.reply !is null && task.nativeUndoState == NativeUndoState.inFlight);
	assert(replies.length == 0);

	config.agents.remove(task.agentName);
	write(path, original ~ rewind);
	session.commitMarker(marker);
	session.reply.fulfill();
	drainNextTicks();
	assert(replies.length == 1 && jsonParse!UndoResultMessage(replies[0]).type == "undo_result");
	assert(diagnostics.length == 0);
	assert(task.nativeUndoState == NativeUndoState.idle);
	assert(publishedUndoStates == [NativeUndoState.inFlight, NativeUndoState.idle]);
	assert(task.pendingSubmissions[] == [PendingSubmission("keep", "first")]);
	assert(task.history.lineage > originalLineage);
	assert(task.history.watermark == Watermark.atBytes((original ~ rewind).length));
}

@("Claude fallback appends after complete post-stop bytes and truncates when the tail is partial")
unittest
{
	import ae.utils.promise : resolve;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.string : lastIndexOf;
	import std.uuid : randomUUID;

	enum capture = import("claude-virtual/rewind-repeat.jsonl");
	enum sessionId = "c52ee7be-ca44-4591-927e-25814c861168";
	enum cut = "dbe1a8b4-f5de-4c24-ad08-78364db5cf3b";
	auto disk = capture[0 .. claudeRewindMarkers(capture)[0].offset];
	// The retained snapshot already knows the cut. It lacks the final row
	// that reached disk while stopping the process.
	auto preStop = disk[0 .. disk[0 .. $ - 1].lastIndexOf('\n') + 1];
	foreach (tail; ["", `{"type":"assistant","uuid":`, `{"type":"assistant","uuid":"` ~ "\xE2"])
	{
		auto scratch = TestDir("a");
		auto dir = scratch.path;
		auto projects = buildPath(dir, "projects");
		mkdir(projects);
		auto path = buildPath(projects, sessionId ~ ".jsonl");
		write(path, disk ~ tail);

		auto persistence = Persistence(":memory:", Durability.fast);
		auto tid = persistence.createTask();
		auto task = TaskData(tid, "local", dir);
		task.agentSessionId = sessionId;
		task.status = TaskStatus.active;
		task.description = "Busy Claude task";
		task.installProcessQueue(new TaskProcessQueue((ProcessState goal) => resolve(goal), ProcessState.Dead));
		TaskData backup;
		auto agent = new ClaudeCodeAgent;
		auto service = makeTestTaskMutationService(TaskMutationServiceHost(
			getTask: (int id) => id == tid ? &task : id == backup.tid ? &backup : null,
			historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
			putTask: (int id, TaskData child) { move(child, backup); },
			persistence: () => &persistence,
			prepareHistoryForkDestination: (int, const ref HistoryAccess, const ref HistoryOperationLaunchContext) =>
				HistoryForkDestination("backup", buildPath(projects, "backup.jsonl")),
			setRelationType: (int, string) {},
			setTitle: (int, string) {},
			makeProcessQueueSF: (int) => delegate(ProcessState goal) { return resolve(goal); },
			broadcastTaskCreated: (TaskCreatedMessage) {},
			wakeSession: (int, TaskWakeWrite) => resolve(),
		));
		auto access = HistoryAccess(agent, NativeHistoryProfile(AgentDriver.claude, dir), sessionId, path);
		HistorySnapshot snapshot;
		snapshot.content = disk;
		snapshot.hasPartialTail = tail.length != 0;
		int firstRemovedLine;
		foreach (row; snapshot.content.jsonlRows)
			if (agent.forkIdMatchesLine(row, ++firstRemovedLine, cut))
				break;
		snapshot.boundaries = [HistorySnapshotBoundary(HistoryBoundary(cut, HistoryBoundaryKind.user),
			false, firstRemovedLine, firstRemovedLine)];
		auto plan = TaskMutationService.planJsonlUndo(snapshot, cut, agent, NativeSessionState.dead, false, false);
		assert(!plan.refusal.length);
		bool succeeded;
		service.performUndoExecution(MutationReplySocket((Data) {}), tid,
			UndoRequest(WsMessage(tid: tid, revert_conversation: true)), plan, access, ProcessLaunch.init, snapshot,
			HistoryOperationLaunchContext.init,
			onFailure: (string reason) { assert(false, reason); },
			onSuccess: () { succeeded = true; }).ignoreResult();
		drainNextTicks();

		assert(succeeded);
		auto after = readText(path);
		auto markers = claudeRewindMarkers(after);
		if (tail.length)
		{
			assert(backup.parentTid == tid && backup.relationType == "undo-backup");
			auto backupPath = buildPath(projects, backup.agentSessionId ~ ".jsonl");
			assert(readText(backupPath) == agent.rewriteSessionId(disk, sessionId, backup.agentSessionId));
			assert(after.length < preStop.length && markers.length == 0);
		}
		else
		{
			assert(backup.tid == 0);
			assert(after.length > disk.length && after[0 .. disk.length] == disk);
			assert(markers.length == 1 && markers[0].offset == disk.length && markers[0].cutUuid == cut);
		}
	}
}

@("Stopped first-user undo refuses a legacy anchor without mutating its transcript")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	enum tid = 76;
	enum transcript = `{"type":"user","message":{"content":"legacy prompt"}}` ~ "\n";
	auto scratch = TestDir("a");
	auto file = buildPath(scratch.path, "cydo-legacy-opening.jsonl");
	write(file, transcript);
	auto agent = new ClaudeCodeAgent;
	auto task = TaskData(tid, "local", scratch.path);
	task.agentSessionId = "legacy";
	auto access = HistoryAccess(agent, NativeHistoryProfile(AgentDriver.claude, scratch.path), task.agentSessionId, file);
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int) => &task,
		historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		nativeSessionState: (int) => NativeSessionState.dead,
		historyOwner: (int) => HistoryOwner.none,
		readHistorySnapshot: (int, HistoryAccess) {
			HistorySnapshot snapshot;
			snapshot.content = transcript;
			snapshot.boundaries = [HistorySnapshotBoundary(HistoryBoundary("line:1", HistoryBoundaryKind.user), true, 1, 1)];
			return snapshot;
		},
	));
	foreach (preview; [true, false])
	foreach (revertFiles; [false, true])
	{
		string[] replies;
		service.handleUndoTaskMsg((Data data) { replies ~= cast(string) data.toGC(); },
			WsMessage(tid: tid, anchor: "line:1", correlation_id: "legacy-undo",
				dry_run: preview, revert_conversation: true, revert_files: revertFiles));
		drainNextTicks();
		assert(replies.length == 1);
		auto refused = jsonParse!ErrorMessage(replies[0]);
		assert(refused.type == "error" && refused.tid == tid);
		auto expected = revertFiles ? "File revert is unavailable for this history boundary"
			: "Undoing this first message requires a running, idle Claude session";
		assert(refused.message == expected, replies[0]);
		assert(refused.correlation_id == "legacy-undo");
		assert(readText(file) == transcript);
		assert(task.historyOperations == 0);
	}
}

@("First-user Claude fallback rejects a partial transcript tail written during stop")
unittest
{
	checkClaudeUndoAfterStop(true, ClaudeStopTail.partial);
}

@("Later-user Claude fallback chooses its cut from the post-stop transcript")
unittest
{
	foreach (tail; [ClaudeStopTail.complete, ClaudeStopTail.partial])
		checkClaudeUndoAfterStop(false, tail);
}

@("Claude fallback uses the same cut at admission and after an unchanged stop snapshot")
unittest
{
	foreach (owner; [HistoryOwner.none, HistoryOwner.bound])
		checkClaudeUndoAfterStop(false, ClaudeStopTail.unchanged, owner);
}

@("JSONL file undo probes inside Dead and releases the queued wake after replying")
unittest
{
	foreach (owner; [HistoryOwner.none, HistoryOwner.unbound])
		checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, owner);
}

@("A held JSONL undo probe refuses edits until the compaction cut is applied")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.compacted, HistoryOwner.none);
}

@("Stopped JSONL undo backs up rows written while waiting for the Dead grant")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.compacted, HistoryOwner.none, null, true);
}

@("Claude fallback file undo keeps the stopped owner's Git config through rewind")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, HistoryOwner.bound, holdRewind: true);
}

@("Claude fallback undo releases its history lease when file rewind fails")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, HistoryOwner.bound, "rewind failed");
}

@("A held JSONL rewind refuses edits until the compaction cut is applied")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.compacted, HistoryOwner.none, holdRewind: true);
}

@("A JSONL fork during a held rewind copies the pre-undo prefix")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.compacted, HistoryOwner.none,
		holdRewind: true, forkDuringRewind: true);
}

@("JSONL file undo replies with updated history before waking after a held rewind")
unittest
{
	foreach (owner; [HistoryOwner.none, HistoryOwner.unbound])
		checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, owner, holdRewind: true);
}

@("Failed JSONL rewind preserves history and releases the wake, sandbox and history lease")
unittest
{
	foreach (owner; [HistoryOwner.none, HistoryOwner.unbound])
		checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, owner, "rewind failed", holdRewind: true);
}

@("A rejected JSONL rewind reporting no checkpoint leaves history intact")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, HistoryOwner.none,
		"File rewind terminated (status -9): No file checkpoint found", holdRewind: true, rejectRewind: true);
}

@("Kill during a held JSONL undo probe cancels the queued user wake")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, HistoryOwner.none, killAt: ClaudeUndoKill.probe);
}

@("Kill settling a disk exit during a held JSONL undo suppresses auto-resume")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, HistoryOwner.none, killAt: ClaudeUndoKill.diskExit);
}

@("Rejected Git probe during a sessionless JSONL undo replies before the Alive transition")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, HistoryOwner.none, rejectProbe: true);
}

@("Rejected Git probe during fallback JSONL undo replies before the Alive transition")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, HistoryOwner.unbound, rejectProbe: true);
}

@("Kill during a held JSONL rewind lets undo finish and suppresses auto-resume")
unittest
{
	foreach (owner; [HistoryOwner.none, HistoryOwner.unbound])
		checkClaudeUndoAfterStop(false, ClaudeStopTail.complete, owner,
			holdRewind: true, killAt: ClaudeUndoKill.rewind);
}

@("Kill during fallback stop suppresses auto-resume for conversation-only undo")
unittest
{
	checkClaudeUndoAfterStop(false, ClaudeStopTail.unchanged, HistoryOwner.bound, killAt: ClaudeUndoKill.stop);
}

version (unittest) private enum ClaudeStopTail { unchanged, complete, partial, compacted }

version (unittest) private enum ClaudeUndoKill { never, stop, probe, rewind, diskExit }

version (unittest) private void checkClaudeUndoAfterStop(bool opening, ClaudeStopTail stopTail,
	HistoryOwner owner = HistoryOwner.bound, string rewindFailure = null, bool holdDead = false,
	bool holdRewind = false, bool rejectRewind = false, ClaudeUndoKill killAt = ClaudeUndoKill.never,
	bool forkDuringRewind = false, bool rejectProbe = false)
{
	import ae.utils.promise : resolve;
	import cydo.agent.contract : RewindResult;
	import cydo.domain.storage.persistence : LoadedHistory;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskEventEnvelope;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.workflow.sessions.task_runner : YieldGateTestSession;
	import std.file : append, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude_branches : claudeRewindMarkers;
	import std.file : exists;

	string[] order;
	class RewindAgent : ClaudeCodeAgent
	{
		int calls;
		string failure;
		Promise!RewindResult pending;
		string liveGitConfig;
		override Promise!RewindResult rewindFiles(string, string, ProcessLaunch launch)
		{
			if (liveGitConfig.length)
			{
				assert(launch.recipe.gitOverlay == liveGitConfig);
				assert(exists(liveGitConfig));
			}
			order ~= "rewind";
			++calls;
			return pending is null ? resolve(RewindResult(failure is null, failure)) : pending;
		}
	}

	enum anchor = "10000000-0000-4000-8000-000000000001";
	enum earlierId = "10000000-0000-4000-8000-000000000002";
	enum earlier = `{"type":"user","uuid":"` ~ earlierId
		~ `","parentUuid":null,"message":{"role":"user","content":"earlier"}}` ~ "\n";
	enum partial = `{"type":"assistant","uuid":`;
	enum complete = partial ~ `"10000000-0000-4000-8000-000000000003","parentUuid":"` ~ anchor
		~ `","message":{"id":"msg_tail","role":"assistant","content":[{"type":"text","text":"late answer"}]}}` ~ "\n";
	const waitForOwner = owner != HistoryOwner.none;
	const probeInsideDead = owner != HistoryOwner.bound && stopTail != ClaudeStopTail.unchanged;
	enum compactId = "10000000-0000-4000-8000-000000000004";
	enum compact = `{"type":"system","subtype":"compact_boundary","uuid":"` ~ compactId
		~ `","parentUuid":null,"logicalParentUuid":"` ~ earlierId ~ `"}` ~ "\n";
	auto kept = opening ? "" : earlier;
	if (stopTail == ClaudeStopTail.compacted)
		kept ~= compact;
	auto transcript = kept ~ `{"type":"user","uuid":"` ~ anchor
		~ `","parentUuid":` ~ (opening ? "null" : toJson(stopTail == ClaudeStopTail.compacted ? compactId : earlierId))
		~ `,"message":{"role":"user","content":"prompt"}}` ~ "\n";
	auto tail = stopTail == ClaudeStopTail.partial ? partial
		: stopTail == ClaudeStopTail.complete || holdDead ? complete : "";
	const revertFiles = stopTail != ClaudeStopTail.unchanged;
	auto scratch = TestDir("mu");
	auto path = buildPath(scratch.path, "history.jsonl");
	auto ownedFile = buildPath(scratch.path, "rewind-owned");
	auto forkPath = buildPath(scratch.path, "fork.jsonl");
	auto backupPath = buildPath(scratch.path, "backup.jsonl");
	write(path, transcript);

	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask("local", scratch.path, "claude");
	auto task = TaskData(tid, "local", scratch.path);
	task.agentName = "claude";
	task.agentSessionId = "session";
	auto session = new YieldGateTestSession;
	auto agent = new RewindAgent;
	agent.failure = rewindFailure;
	if (holdRewind)
		agent.pending = new Promise!RewindResult;
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto access = HistoryAccess(agent, profile, task.agentSessionId, path);
	auto configuredProfile = profile;
	ProcessLaunch launch;
	launch.nativeHistoryProfile = profile;
	if (owner == HistoryOwner.bound && revertFiles)
	{
		auto liveLaunch = launch;
		agent.liveGitConfig = buildPath(scratch.path, "cydo-gitconfig-live-rewind");
		write(agent.liveGitConfig, "[user]\n\tname = Test\n");
		liveLaunch.recipe.gitOverlay = agent.liveGitConfig;
		auto lease = liveLaunch.ownArtifacts();
		liveLaunch.artifacts.adopt(agent.liveGitConfig);
		task.installLaunch(lease);
	}
	else if (owner == HistoryOwner.bound)
		task.installLaunch(launch);
	auto dead = new Promise!ProcessState;
	string historyAtWake, historyAtReply;
	string[] replies;
	enum probeFailure = "Git metadata probe rejected";
	int autoResumes;
	int diskExitCompletions;
	task.status = killAt == ClaudeUndoKill.rewind ? TaskStatus.failed : TaskStatus.active;
	bool ownerStopped;
	TaskSessionRunner runner;
	task.installProcessQueue(new TaskProcessQueue((ProcessState goal) {
		if (killAt != ClaudeUndoKill.never && (goal == ProcessState.Alive || !waitForOwner || ownerStopped))
			return runner.makeProcessQueueSF(tid)(goal);
		if (goal == ProcessState.Alive)
		{
			if (rejectProbe)
			{
				assert(replies.length == 1, toJson(owner) ~ " started the Alive transition with replies " ~ toJson(replies));
				auto reply = jsonParse!ErrorMessage(replies[0]);
				auto message = waitForOwner ? probeFailure : "Undo failed: " ~ probeFailure;
				assert(reply.type == "error" && reply.tid == tid && reply.message == message, replies[0]);
			}
			historyAtWake = readText(path);
			order ~= "wake";
			return resolve(goal);
		}
		order ~= "stop";
		return dead;
	}, waitForOwner ? ProcessState.Alive : ProcessState.Dead));

	TaskData backup, fork;
	TaskData* getTask(int id)
	{
		if (id == tid)
			return &task;
		if (id == backup.tid)
			return &backup;
		return id == fork.tid ? &fork : null;
	}
	runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &getTask,
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		closeToolCalls: (int) {},
		catalogChanged: (int) {},
		persistResultText: (int, string) {},
		transitionTaskFrom: (int id, TaskStatus[] from, TaskStatus to, TaskNotificationChange) {
			assert(id == tid && to == TaskStatus.failed);
			task.status = to;
		},
		recordChildTerminal: (int) => false,
		hasLiveBatchOwner: (int id) => id == tid && killAt == ClaudeUndoKill.diskExit,
		finalizeCompletedSubTask: (int id) {
			assert(id == tid && killAt == ClaudeUndoKill.diskExit);
			++diskExitCompletions;
			task.status = TaskStatus.completed;
			return true;
		},
		shuttingDown: () => false,
	));
	if (killAt == ClaudeUndoKill.stop)
		runner.mapTestSession(tid, session, agent, profile);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: &getTask));
	auto probe = new Promise!LaunchGitProbes;
	int probes;
	bool observeGrant;
	void delegate() unlock;
	if (holdDead)
	{
		task.processQueue.holdLockForTest(ProcessState.Dead)
			.then((void delegate() release) { unlock = release; }).ignoreResult();
		drainNextTicks();
		assert(unlock !is null);
	}
	bool makingFork;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		probeLaunchGitMetadata: (int id) {
			assert(id == tid);
			++probes;
			order ~= "probe";
			return probe;
		},
		getTask: &getTask,
		putTask: (int, TaskData data) {
			if (data.relationType == "fork")
				move(data, fork);
			else
				move(data, backup);
		},
		persistence: () => &persistence,
		admitTaskAction: (int value, TaskAction action) {
			HistoryOperationLaunchContext captured;
			captured.history.agent = agent;
			captured.history.profile = action == TaskAction.fork ? profile : configuredProfile;
			return TaskActionDecision(action, agentName: testTaskAgent(task.agentName, agent).name,
				launchTid: value, sourceProfile: profile,
				destination: captured, fileRevert: true);
		},
		historySourceAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		historyOwner: (int) => ownerStopped ? HistoryOwner.none : owner,
		sessionForTask: (int) => waitForOwner && !ownerStopped ? session : null,
		nativeSessionState: (int) => NativeSessionState.dead,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		readHistorySnapshot: (int id, HistoryAccess source) {
			if (observeGrant)
				order ~= "snapshot";
			return pipeline.readHistorySnapshot(id, source);
		},
		requireLiveHistoryLaunch: (int, const ref HistoryAccess) => task.copyLaunch(),
		captureHistoryOperationLaunch: (int id, const ref HistoryAccess,
			ref HistoryOperationLaunchContext captured, bool child, GitMetadataSource) {
			assert(id == tid && !child && captured.history.profile == profile);
			order ~= "capture";
		},
		prepareHistoryOperationLaunch: (int id, HistoryOperationLaunchContext captured) {
			assert(probeInsideDead && id == tid && captured.history.profile == profile);
			auto lease = launch.ownArtifacts();
			if (holdRewind)
			{
				write(ownedFile, "fresh rewind launch");
				launch.artifacts.adopt(ownedFile);
			}
			return TaskSessionLaunch(launch, SessionConfig.init, lease: lease);
		},
		holdTaskDead: (int, Promise!void delegate() granted, EndMode) {
			return task.processQueue.requestDead(() {
				order ~= "grant";
				observeGrant = true;
				return granted();
			});
		},
		invalidateJsonlLineage: (int) {},
		ensureHistoryLoaded: (int) {},

		prepareHistoryForkDestination: (int, const ref HistoryAccess source, const ref HistoryOperationLaunchContext captured) {
			assert(source.path == path && source.profile == profile);
			assert(captured.history.profile == profile);
			if (makingFork)
				return HistoryForkDestination("fork", forkPath);
			return HistoryForkDestination("backup", backupPath);
		},
		setRelationType: &persistence.setRelationType,
		setTitle: &persistence.setTitle,
		makeProcessQueueSF: (int) => delegate(ProcessState goal) => resolve(goal),
		broadcastTaskCreated: (TaskCreatedMessage) {},
		emitTaskReload: (int, TaskReloadReason, string) {},
		broadcastFocusHint: (int, int) {},
		wakeSession: (int, TaskWakeWrite) {
			++autoResumes;
			return task.processQueue.requestAlive(() {
				assert(order[$ - 1] == "wake" && replies.length == 1);
				assert(historyAtWake == historyAtReply);
				order ~= "auto-resume";
				return resolve();
			});
		},
	));

	void captureReply(Data data)
	{
		if (observeGrant)
			order ~= "reply";
		replies ~= cast(string) data.toGC();
		historyAtReply = readText(path);
	}
	auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: anchor,
		dry_run: true, revert_conversation: true, revert_files: revertFiles);
	auto previewRequest = request;
	service.handleUndoTaskMsg(&captureReply, request);
	assert(replies.length == 1 && probes == 0);
	request.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
	request.dry_run = false;
	replies = null;
	if (waitForOwner && stopTail == ClaudeStopTail.unchanged)
	{
		auto stale = request;
		stale.expected_scope = "stale scope";
		service.handleUndoTaskMsg(&captureReply, stale);
		assert(replies.length == 1);
		assert(jsonParse!ErrorMessage(replies[0]).message == TaskMutationService.undoScopeChanged);
		assert(task.historyOperations == 0 && !task.processQueue.deadPending);
		assert(readText(path) == transcript);
		replies = null;
	}
	service.handleUndoTaskMsg(&captureReply, request);
	drainNextTicks();
	if (holdDead)
	{
		assert(order.length == 0 && task.processQueue.deadPending && replies.length == 0);
		append(path, tail);
		unlock();
		drainNextTicks();
	}
	if (waitForOwner)
	{
		assert(task.processQueue.deadPending && replies.length == 0,
			"Undo of the complete transcript must be admitted and wait for the owner: " ~ toJson(replies));
		if (stopTail == ClaudeStopTail.unchanged)
		{
			string[] competingReplies;
			void captureCompetingReply(Data data) { competingReplies ~= cast(string) data.toGC(); }
			service.handleUndoTaskMsg(&captureCompetingReply, request);
			assert(competingReplies.length == 1);
			assert(jsonParse!ErrorMessage(competingReplies[0]).message == "Fork or undo is in progress");
			service.handleUndoTaskMsg(&captureCompetingReply, previewRequest);
			assert(competingReplies.length == 2);
			auto preview = jsonParse!UndoPreviewMessage(competingReplies[1]);
			assert(preview.type == "undo_preview" && preview.scope_ == request.expected_scope);
			assert(task.historyOperations == 1 && replies.length == 0);
			assert(readText(path) == transcript && agent.calls == 0 && !exists(backupPath));
		}
		if (tail.length)
			append(path, tail);
		configuredProfile.root = buildPath(scratch.path, "new-profile");
		if (killAt == ClaudeUndoKill.stop)
		{
			assert(runner.killTask(tid, true) is null && task.wasKilledByUser);
			// Complete the killed owner's exit in the controllable stop fixture.
			runner.unmapTestSession(tid);
			task.status = TaskStatus.failed;
		}
		ownerStopped = true;
		if (owner == HistoryOwner.bound)
			task.releaseLaunch();
		if (agent.liveGitConfig.length)
			assert(exists(agent.liveGitConfig));
		dead.fulfill(ProcessState.Dead);
		drainNextTicks();
	}

	void refuseEdits(string before)
	{
		auto edit = WsMessage(tid: tid, anchor: earlierId, content: JSONFragment(toJson("edited")));
		string[] edits;
		auto editReply = (Data data) { edits ~= cast(string) data.toGC(); };
		service.handleEditMessage(editReply, edit);
		assert(edits.length == 1 && jsonParse!ErrorMessage(edits[0]).message == "Fork or undo is in progress");
		assert(readText(path) == before);
		task.history.reset(Watermark.atBytes(before.length));
		task.history.load((ulong) {
			LoadedHistory loaded;
			loaded.history ~= Data(toJson(TaskEventEnvelope(tid, 0,
				JSONFragment(`{"type":"item/started","item_type":"user_message"}`))).representation);
			loaded.rawSource = [earlier];
			loaded.sourceLine = [1];
			return loaded;
		});
		auto raw = WsMessage(tid: tid, seq: 0,
			content: JSONFragment(toJson(`{"type":"user","uuid":"` ~ earlierId
				~ `","parentUuid":null,"message":{"role":"user","content":"raw edit"}}`)));
		service.handleEditRawEvent(editReply, raw);
		assert(edits.length == 2 && jsonParse!ErrorMessage(edits[1]).message == "Fork or undo is in progress");
		assert(readText(path) == before);
	}

	bool sent;
	Exception wakeRejection;
	void queueUserWake()
	{
		task.processQueue.requestAlive(() {
			assert(replies.length == 1 && historyAtWake == historyAtReply);
			sent = true;
			return resolve();
		}, (Exception error) { wakeRejection = error; },
			reopenGeneration: Nullable!ulong(task.treeKillGeneration)).ignoreResult();
		drainNextTicks();
		assert(task.processQueue.alivePending && !sent && wakeRejection is null);
	}

	string[] expected;
	if (probeInsideDead)
	{
		expected = waitForOwner ? ["stop", "grant", "probe"] : ["grant", "probe"];
		assert(order == expected, toJson(order));
		assert(probes == 1 && replies.length == 0 && task.historyOperations == 1);
		const before = readText(path);
		assert(before == transcript ~ (waitForOwner || holdDead ? tail : ""));
		assert(agent.calls == 0 && !exists(backupPath));

		if (stopTail == ClaudeStopTail.complete && !holdRewind && killAt != ClaudeUndoKill.diskExit)
		{
			queueUserWake();
			assert(order == expected);
		}
		if (stopTail == ClaudeStopTail.compacted && !holdDead && !holdRewind)
			refuseEdits(before);
		if (killAt == ClaudeUndoKill.probe)
		{
			assert(runner.killTask(tid, true) is null && task.processQueue.deadPending);
			assert(order == expected && readText(path) == before);
		}
		if (killAt == ClaudeUndoKill.diskExit)
		{
			assert(!task.processQueue.deadPending && !task.processQueue.alivePending);
			runner.seedCleanPendingDiskExitForTest(tid, scratch.path);
			assert(runner.killPlan(tid, true).action == TaskSessionRunner.KillAction.settleDiskExit);
			assert(runner.killTask(tid, true) is null);
			drainNextTicks();
			assert(task.processQueue.deadPending, "Kill must queue a separate Dead request behind undo");
			assert(!runner.hasPendingDiskExit(tid) && diskExitCompletions == 1);
			assert(task.status == TaskStatus.completed && replies.length == 0 && readText(path) == before);
		}
		if (rejectProbe)
		{
			const lineage = task.history.lineage;
			probe.reject(new Exception(probeFailure));
			drainNextTicks();
			assert(replies.length == 1, toJson(replies));
			assert(sent && wakeRejection is null && autoResumes == 0);
			assert(!task.processQueue.deadPending && !task.processQueue.alivePending && task.historyOperations == 0);
			// Fallback cleanup reloads the history after the owner stops.
			if (!waitForOwner)
				assert(task.history.lineage == lineage);
			assert(readText(path) == before && historyAtWake == before);
			assert(agent.calls == 0 && !exists(backupPath));
			return;
		}
		probe.fulfill(LaunchGitProbes.init);
		drainNextTicks();
		expected ~= ["capture", "snapshot", "rewind"];
	}
	else
		assert(probes == 0);

	if (holdRewind)
	{
		const before = transcript ~ (waitForOwner ? tail : "");
		if (owner == HistoryOwner.bound)
			expected = ["stop", "grant", "snapshot", "rewind"];
		auto rewindArtifact = owner == HistoryOwner.bound ? agent.liveGitConfig : ownedFile;
		assert(order == expected && agent.calls == 1 && exists(rewindArtifact), toJson(order));
		assert(task.historyOperations == 1 && replies.length == 0 && readText(path) == before);
		if (probeInsideDead && stopTail == ClaudeStopTail.complete)
			queueUserWake();
		if (forkDuringRewind)
		{
			string[] forkReplies;
			makingFork = true;
			service.handleForkTaskMsg((Data data) { forkReplies ~= cast(string) data.toGC(); },
				WsMessage(type: WsRequestType.fork_task, tid: tid, anchor: anchor));
			makingFork = false;
			expected ~= "snapshot";
			assert(forkReplies.length == 0, toJson(forkReplies));
			assert(fork.parentTid == tid && fork.relationType == "fork");
			assert(readText(forkPath) == before && readText(path) == before);
		}
		else if (stopTail == ClaudeStopTail.compacted)
			refuseEdits(before);
		if (killAt == ClaudeUndoKill.rewind)
			assert(runner.killTask(tid, true) is null && task.processQueue.deadPending);
		assert(order == expected && replies.length == 0 && readText(path) == before);
		if (rejectRewind)
			agent.pending.reject(new Exception(rewindFailure));
		else
			agent.pending.fulfill(RewindResult(rewindFailure is null, rewindFailure));
		drainNextTicks();
		assert(!exists(rewindArtifact));
	}
	if (probeInsideDead)
	{
		expected ~= "reply";
		if (killAt == ClaudeUndoKill.never)
		{
			assert(sent == (stopTail == ClaudeStopTail.complete) && wakeRejection is null);
			if (sent || rewindFailure is null)
				expected ~= "wake";
			if (rewindFailure is null)
				expected ~= "auto-resume";
		}
		else if (killAt == ClaudeUndoKill.diskExit)
			assert(!sent && wakeRejection is null && diskExitCompletions == 1 && task.status == TaskStatus.completed);
		else
			assert(!sent && wakeRejection !is null);
		assert(order == expected, toJson(order));
	}
	assert(autoResumes == cast(int)(killAt == ClaudeUndoKill.never && rewindFailure is null && !opening));
	if (killAt != ClaudeUndoKill.never)
	{
		assert(runner.sessionForTask(tid) is null);
		assert(!task.processQueue.deadPending && !task.processQueue.alivePending);
	}
	if (killAt == ClaudeUndoKill.stop)
		assert(task.status == TaskStatus.failed);

	assert(replies.length == 1, toJson(replies));
	assert(task.historyOperations == 0);
	if (agent.liveGitConfig.length)
		assert(!exists(agent.liveGitConfig));
	auto after = readText(path);
	if (rewindFailure !is null)
	{
		auto prefix = rejectRewind ? "Undo failed: " : "File revert failed: ";
		assert(jsonParse!ErrorMessage(replies[0]).message == prefix ~ rewindFailure, replies[0]);
		assert(after == transcript ~ (waitForOwner ? tail : "") && agent.calls == 1 && !exists(backupPath));
		return;
	}
	if (opening)
	{
		auto reply = jsonParse!ErrorMessage(replies[0]);
		assert(reply.type == "error" && reply.tid == tid);
		assert(after == transcript ~ tail && agent.calls == 0 && !exists(backupPath));
		return;
	}

	auto reply = jsonParse!UndoResultMessage(replies[0]);
	assert(reply.type == "undo_result" && reply.tid == tid && agent.calls == (revertFiles ? 1 : 0), replies[0]);
	auto markers = claudeRewindMarkers(after);
	if (stopTail == ClaudeStopTail.partial || stopTail == ClaudeStopTail.compacted)
	{
		assert(after == kept && markers.length == 0);
		if (forkDuringRewind)
			assert(readText(forkPath) == transcript);
		assert(backup.parentTid == tid && backup.relationType == "undo-backup");
		assert(readText(backupPath) == transcript ~ (holdDead ? tail : ""));
		if (stopTail == ClaudeStopTail.compacted && !holdDead && !forkDuringRewind)
		{
			import std.algorithm : endsWith;
			import std.json : parseJSON;
			import std.string : indexOf;
			replies = null;
			service.handleEditMessage(&captureReply, WsMessage(tid: tid, anchor: earlierId,
				content: JSONFragment(toJson("edited"))));
			assert(replies.length == 0, toJson(replies));
			auto edited = readText(path);
			assert(edited.endsWith(compact));
			assert(parseJSON(edited[0 .. edited.indexOf('\n')])["message"]["content"].str == "edited");
		}
	}
	else
	{
		auto completeTranscript = waitForOwner ? transcript ~ tail : transcript;
		assert(markers.length == 1 && markers[0].cutUuid == anchor);
		assert(markers[0].offset == completeTranscript.length && after[0 .. markers[0].offset] == completeTranscript);
		assert(!exists(backupPath));
	}
}

@("JSONL undo planning selects a cut for the snapshot and session state")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;

	enum first = "10000000-0000-4000-8000-000000000001";
	enum later = "10000000-0000-4000-8000-000000000002";
	enum content = `{"type":"user","uuid":"` ~ first
		~ `","parentUuid":null,"message":{"role":"user","content":"first"}}` ~ "\n"
		~ `{"type":"user","uuid":"` ~ later
		~ `","parentUuid":"` ~ first ~ `","message":{"role":"user","content":"later"}}` ~ "\n";
	enum Cut { refuse, append, truncate, native }

	HistorySnapshot snapshot;
	snapshot.content = content;
	snapshot.boundaries = [
		HistorySnapshotBoundary(HistoryBoundary(first, HistoryBoundaryKind.user), true, 1, 1),
		HistorySnapshotBoundary(HistoryBoundary(later, HistoryBoundaryKind.user), false, 2, 2),
	];
	auto claude = new ClaudeCodeAgent;
	auto copilot = new CopilotAgent;

	// Each row gives the outcomes for a first and later boundary, with
	// complete bytes first and then with a torn tail.
	struct Scenario
	{
		Agent agent;
		NativeSessionState state;
		Cut[4] expected;
	}
	foreach (scenario; [
		Scenario(claude, NativeSessionState.dead, [Cut.append, Cut.append, Cut.refuse, Cut.truncate]),
		Scenario(claude, NativeSessionState.liveBusy, [Cut.refuse, Cut.append, Cut.refuse, Cut.truncate]),
		Scenario(claude, NativeSessionState.liveReady, [Cut.native, Cut.native, Cut.native, Cut.native]),
		// Copilot cuts use SDK event boundaries and never a JSONL snapshot.
		Scenario(copilot, NativeSessionState.dead, [Cut.refuse, Cut.refuse, Cut.refuse, Cut.refuse]),
		Scenario(copilot, NativeSessionState.liveBusy, [Cut.refuse, Cut.refuse, Cut.refuse, Cut.refuse]),
		Scenario(copilot, NativeSessionState.liveReady, [Cut.refuse, Cut.refuse, Cut.refuse, Cut.refuse]),
	])
	foreach (i, expected; scenario.expected)
	{
		snapshot.hasPartialTail = i >= 2;
		auto entry = snapshot.boundaries[i % 2];
		// Admission and post-stop both use this predicate. B3 separately
		// checks that execution calls it again after the snapshot changes.
		auto plan = TaskMutationService.planJsonlUndo(snapshot, entry.boundary.anchor,
			scenario.agent, scenario.state, false, false);
		final switch (expected)
		{
		case Cut.refuse:
			assert(plan.refusal.length > 0);
			break;
		case Cut.append:
			assert(!plan.refusal.length && plan.mechanism == HistoryOperationMechanism.jsonl);
			assert(plan.appendUndo.append && plan.backupLine == 0 && plan.entry.firstLine == entry.firstLine);
			break;
		case Cut.truncate:
			assert(!plan.refusal.length && plan.mechanism == HistoryOperationMechanism.jsonl,
				plan.refusal);
			assert(!plan.appendUndo.append && plan.backupLine == 2 && plan.entry.firstLine == entry.firstLine);
			break;
		case Cut.native:
			assert(!plan.refusal.length && plan.mechanism == HistoryOperationMechanism.claude_native);
			break;
		}
	}
}

@("cold Codex source materializes checkout paths only after rechecking the alias")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.agent.drivers.codex.process : AppServerProcess;
	import cydo.agent.resolver : resolveTaskAgentName;
	import cydo.foundation.testing : drainNextTicksAndDueTimers, testGitEnvironment;
	import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
	import cydo.runtime.launch.sandbox_materialization : taskTmpHostPath;
	import cydo.workflow.sessions.task_runner : GitMetadataLaunchFixture, gitMetadataTaskCatalog,
		gitMetadataTestRunner, unrestrictedLaunchTestSandbox, withGitMetadataLaunchFixture;
	import std.algorithm : canFind;
	import std.file : exists, write;
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cold-codex-source", (GitMetadataLaunchFixture fixture) {
		enum tid = 1;
		TaskTable tasks;
		tasks[tid] = TaskData(tid, "local", fixture.primaryRepo);
		auto task = &tasks[tid];
		task.agentName = "codex";
		task.taskType = "reader";
		task.agentSessionId = "thread";
		task.worktreeTid = tid;
		auto catalog = gitMetadataTaskCatalog(fixture, "task_types:\n  reader: {model_class: large}\n");
		auto agent = new CodexAgent;
		size_t opens;
		__traits(getMember, AppServerProcess, "spawnForTest") = (string[]) {
			++opens;
			throw new Exception("Test source open");
		};
		scope (exit) __traits(getMember, AppServerProcess, "spawnForTest") = null;
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("captured-model"))]);
		auto taskDir = buildPath(fixture.root, "tasks", "task");
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), fixture.linkedCheckout, fixture.linkedCheckout,
			taskDirPath: taskDir, driver: AgentDriver.codex, lookupAgent: (int) => cast(Agent) agent);
		runner.host_.broadcastHistoryOperations = (int) {};
		auto config = runner.host_.currentConfig();
		config.agents["codex"].sandbox.env["CAPTURE_TEST"] = "admitted";
		config.workspaces[0].worktree_links = ["shared.txt"];
		write(buildPath(fixture.primaryRepo, "shared.txt"), "shared");
		auto link = buildPath(fixture.linkedCheckout, "shared.txt");
		auto sharedTmp = buildPath(fixture.root, "shared-tmp");
		auto taskTmp = taskTmpHostPath(sharedTmp, tid);
		auto decision = runner.admitTask(*task).decide(TaskAction.fork);
		assert(decision.admitted, decision.refusal.isNull ? "" : decision.refusal.get.reason);
		auto access = HistoryAccess.driverServed(agent, decision.sourceProfile, task.agentSessionId);
		// Moving the worktree while a fork waits invalidates the probe's grants.
		{
			import cydo.agent.drivers.codex.history : CodexHistoryMode;
			import cydo.domain.storage.persistence : LoadedHistory;
			import cydo.protocol : TaskEventEnvelope;
			import std.file : mkdir;
			task.history.reset(Watermark.driverServed());
			auto generation = task.history.beginDriverLoad();
			task.history.completeDriverLoad(generation, LoadedHistory.init, CodexHistoryMode.paginated);
			task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0, JSONFragment(
				`{"type":"turn/stop","history_boundary":{"anchor":"through:first","kind":"agent_turn"}}`))).representation), null);
			auto probe = new Promise!LaunchGitProbes;
			auto worktreePath = runner.host_.worktreePath;
			{
				scope (exit) runner.host_.worktreePath = worktreePath;
				runner.host_.worktreePath = (const TaskData*) {
					throw new Exception("Test worktree path failed");
				};
				auto failureService = makeTestTaskMutationService(TaskMutationServiceHost(
					getTask: (int id) => id in tasks,
					probeLaunchGitMetadata: &runner.probeLaunchGitMetadata,
					whenHistoryLoaded: (int, void delegate(), void delegate(string)) {
						assert(false, "Failed checkout probe reached history loading");
					},
					admitTaskAction: (int id, TaskAction action) {
						assert(id == tid && action == TaskAction.undo);
						return TaskActionDecision(action, launchTid: id, inPlace: false);
					},
				));
				foreach (action; [TaskAction.fork, TaskAction.undo])
				{
					string[] replies;
					auto ws = MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); });
					if (action == TaskAction.fork)
						failureService.forkCodexTask(ws, tid, "through:first", access);
					else
						failureService.undoNativeHistory(ws, tid, UndoRequest(WsMessage(type: WsRequestType.undo_task,
							tid: tid, anchor: "through:first", revert_conversation: true)),
							access, AgentDriver.codex in TaskMutationService.nativeHistoryMutations);
					drainNextTicks();
					assert(replies.length == 1, toJson(replies));
					auto reply = jsonParse!ErrorMessage(replies[0]);
					auto expected = action == TaskAction.fork ? "Fork failed: " : "Undo failed: ";
					assert(reply.type == "error" && reply.tid == tid
						&& reply.message == expected ~ "Test worktree path failed", replies[0]);
					assert(task.historyOperations == 0 && opens == 0 && !exists(taskDir));
				}
			}
			LaunchGitProbes delegate() job;
			auto runProbe = runner.host_.runLaunchProbe;
			scope (exit)
			{
				runner.host_.runLaunchProbe = runProbe;
				runner.host_.worktreePath = worktreePath;
			}
			runner.host_.runLaunchProbe = (LaunchGitProbes delegate() run) {
				assert(job is null);
				job = run;
				return probe;
			};
			auto service = makeTestTaskMutationService(TaskMutationServiceHost(
				getTask: (int id) => id in tasks,
				probeLaunchGitMetadata: &runner.probeLaunchGitMetadata,
				whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
				nativeSessionState: (int) => NativeSessionState.dead,
				servedHistoryMode: (int) => CodexHistoryMode.paginated,
				admitTaskAction: (int id, TaskAction action) => runner.admitTask(tasks[id]).decide(action),
				captureHistoryOperationLaunch: &runner.captureHistoryOperationLaunch,
				writableSession: &runner.writableSession,
				sessionForTask: &runner.sessionForTask,
				captureNativeHistorySource: &runner.captureNativeHistorySource,
				openCodexForkSourceOperation: &runner.openCodexForkSourceOperation,
			));
			string[] replies;
			service.forkCodexTask(MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); }),
				tid, "through:first", access);
			drainNextTicks();
			assert(job !is null && replies.length == 0 && task.historyOperations == 1);
			auto replacement = buildPath(fixture.workspaceRoot, "replacement");
			mkdir(replacement);
			runner.host_.worktreePath = (const TaskData*) => replacement;
			probe.fulfill(job());
			drainNextTicks();

			assert(replies.length == 1, toJson(replies));
			assert(jsonParse!ErrorMessage(replies[0]).message
				== "Fork failed: Task checkout changed while its launch was being prepared: " ~ replacement,
				replies[0]);
			assert(task.historyOperations == 0 && opens == 0 && !exists(taskDir));
		}

		NativeHistorySource captured;
		runner.probeLaunchGitMetadata(tid).then((LaunchGitProbes probes) {
			captured = runner.captureNativeHistorySource(tid, access, decision.destination, &probes.grant);
		}, (Exception error) { assert(false, error.msg); }).ignoreResult();
		drainNextTicksAndDueTimers();
		assert(captured.live.isNull && !exists(taskDir) && !exists(taskTmp) && !exists(link));

		string[] replies;
		string diagnostic;
		auto service = makeTestTaskMutationService(TaskMutationServiceHost(
			getTask: (int id) => id in tasks,
			historySourceAgent: (const TaskData* task) =>
				TaskAgent(resolveTaskAgentName(*config, task.tid, task.agentName, true), agent),
			appendTaskDiagnostic: (int, string, string reason, TaskDiagnosticSeverity severity) { diagnostic = reason; },
			openCodexForkSourceOperation: &runner.openCodexForkSourceOperation,
		));
		void reopen()
		{
			service.withNativeHistoryOperation(MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); }),
				tid, access, captured, AgentDriver.codex in TaskMutationService.nativeHistoryMutations,
				"Fork failed", (AgentSession, void delegate(), Promise!void) { assert(0); });
		}
		auto configured = config.agents["codex"];
		config.agents.remove("codex");
		reopen();
		assert(diagnostic == "Unknown configured agent: codex");
		assert(!opens && !exists(taskDir) && !exists(taskTmp) && !exists(link));

		configured.sandbox.env["CAPTURE_TEST"] = "reloaded";
		config.agents["codex"] = configured;
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("reloaded-model"))]);
		reopen();
		assert(opens == 1 && exists(taskDir) && exists(taskTmp) && exists(link));
		assert(captured.cold.source.sessionConfig.model == "captured-model");
		assert(captured.cold.source.history.sandbox.env["CAPTURE_TEST"] == "admitted");
		assert(captured.cold.source.history.profile.sameHistory(access.profile));
		assert(replies[$ - 1].canFind("Test source open"));
		drainNextTicksAndDueTimers();
	});
}

@("Busy native undo resumes only after the private history owner exits")
unittest
{
	import cydo.foundation.testing : drainNextTicksAndDueTimers;

	foreach (undoError; [null, new Exception("truncate failed")])
		foreach (closeError; [null, new Exception("private owner exited unsuccessfully")])
		{
			TaskData task = TaskData(1, "", "");
			task.installProcessQueue(new TaskProcessQueue((ProcessState state) => resolve(state), ProcessState.Dead));
			task.history.reset(Watermark.driverServed());
			auto generationBeforeUndo = task.history.generation;
			string[] effects, replies, diagnostics;
			TaskDiagnosticSeverity[] severities;
			auto exited = new Promise!void;
			TaskMutationServiceHost host;
			host.getTask = (int) => &task;
			host.historyOperationsChanged = (int) {};
			host.emitTaskReload = (int tid, TaskReloadReason reason, string anchor) {
				assert(tid == 1 && reason == TaskReloadReason.undo);
				assert(anchor == (undoError is null ? "anchor" : null));
				effects ~= "reload";
			};
			host.wakeSession = (int tid, TaskWakeWrite write) {
				assert(tid == 1 && write !is null);
				effects ~= "resume";
				return resolve();
			};
			host.appendTaskDiagnostic = (int tid, string subject, string body, TaskDiagnosticSeverity severity) {
				assert(tid == 1 && replies.length == 1);
				diagnostics ~= subject ~ ": " ~ body;
				severities ~= severity;
			};
			auto service = new TaskMutationService(host);
			auto reply = MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); });
			auto revert = service.new NativeHistoryRevert(reply, 1, "anchor");
			revert.markDispatchedAfterStopForTest();
			revert.attach({
				effects ~= "close";
			}, exited);
			revert.settle(undoError);
			drainNextTicksAndDueTimers();
			assert(effects == ["close"] && replies.length == 0 && task.undoStopInProgress);
			assert(diagnostics.length == 0);

			effects ~= "exit";
			if (closeError !is null)
				exited.reject(closeError);
			else
				exited.fulfill();
			drainNextTicksAndDueTimers();
			assert(effects == (undoError is null
				? ["close", "exit", "reload", "resume"] : ["close", "exit", "reload"]));
			assert(task.history.generation > generationBeforeUndo);
			assert(task.nativeUndoState == NativeUndoState.idle
				&& !task.undoStopInProgress && replies.length == 1);
			if (undoError is null)
			{
				auto result = jsonParse!UndoResultMessage(replies[0]);
				assert(result.type == "undo_result" && result.tid == 1 && result.output == "");
			}
			else
				assert(jsonParse!ErrorMessage(replies[0]).message == "Undo failed: " ~ undoError.msg);
			if (undoError is null && closeError !is null)
			{
				assert(diagnostics == ["Copilot history owner failed to close: " ~ closeError.msg]);
				assert(severities == [TaskDiagnosticSeverity.warning]);
			}
			else
				assert(diagnostics.length == 0);
		}
}

version (linux) version (unittest)
private enum PrivateCopilotUndo { succeeded, killed, rejected }

version (linux)
@("Busy Copilot undo waits for the private SDK to exit after stdin EOF")
unittest { checkPrivateCopilotUndoExit(PrivateCopilotUndo.succeeded); }

version (linux)
@("Kill closes a private Copilot undo with a held successful truncate without waking the task")
unittest { checkPrivateCopilotUndoExit(PrivateCopilotUndo.killed); }

version (linux)
@("Rejected Copilot truncate settles busy undo once after the private SDK exits")
unittest { checkPrivateCopilotUndoExit(PrivateCopilotUndo.rejected); }

version (linux) version (unittest)
private void checkPrivateCopilotUndoExit(PrivateCopilotUndo outcome)
{
	import core.time : msecs;
	import std.algorithm : canFind;
	import ae.sys.timing : setTimeout;
	import cydo.agent.drivers.copilot : TestCopilotHistorySdk;
	import cydo.foundation.testing : HangGuard;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : exists, write;

	auto dir = TestDir("copilot-private-exit");
	const kill = outcome == PrivateCopilotUndo.killed;
	const rejected = outcome == PrivateCopilotUndo.rejected;
	string fault;
	final switch (outcome)
	{
	case PrivateCopilotUndo.succeeded: fault = "success"; break;
	case PrivateCopilotUndo.killed: fault = "holdTruncateReply"; break;
	case PrivateCopilotUndo.rejected: fault = "rejectTruncate"; break;
	}
	auto fixture = new TestCopilotHistorySdk(dir.path, "resume", fault);
	auto agent = new CopilotAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(AgentDriver.copilot, dir.path), "source");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.driverServed());
	task.agentName = "copilot";
	const originalLineage = task.history.lineage;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int) => &task,
		catalogChanged: (int) {},
		pauseAvailabilityChanged: (int) {},
		broadcastHistoryOperations: (int) {},
	));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Dead));
	string[] replies;
	bool reloaded, woke, checkedEOF;
	int stopStatusPublications;
	NativeHistorySourceOperation operation;
	auto guard = HangGuard("Copilot private owner exit gate", {
		write(fixture.releasePath, "");
		if (operation !is null)
			operation.closeStdin(EndMode.terminate);
	});
	scope (exit) guard.cancel();

	TaskMutationServiceHost host;
	host.getTask = (int) => &task;
	host.sessionForTask = (int) => cast(AgentSession) null;
	host.requestTaskDead = (int tid, void delegate() granted, EndMode mode) {
		assert(!kill && tid == 1 && mode == EndMode.cancelTurn && task.undoStopInProgress);
		task.applyCodexUndoStopStatus = () { stopStatusPublications++; };
		granted();
		return resolve();
	};
	host.historySourceAgent = (const TaskData*) => testTaskAgent("copilot", agent);
	host.historyOperationsChanged = (int) {};
	host.emitTaskReload = (int tid, TaskReloadReason reason, string anchor) {
		assert(checkedEOF && !runner.nativeHistorySourceOperationInProgress(tid));
		assert(tid == 1 && reason == TaskReloadReason.undo);
		assert(anchor == (rejected ? null : "user"));
		assert(!reloaded && task.history.lineage == originalLineage + 1);
		assert(task.history.watermark == Watermark.driverServed());
		reloaded = true;
	};
	host.wakeSession = (int, TaskWakeWrite) {
		assert(reloaded);
		woke = true;
		guard.cancel();
		return resolve();
	};
	host.openNativeHistorySourceOperation = (int tid, const ref HistoryAccess, NativeHistorySource,
		string name, bool matches, NativeHistorySourceOperation function(ProcessLaunch) create,
		void delegate(NativeHistorySourceOperation, TaskSessionLaunch) attach) {
		assert(tid == 1 && name == "Copilot" && matches);
		operation = create(fixture.launch);
		runner.registerForkSourceOperation(tid, operation);
		SessionConfig config;
		config.mcpSocketPath = "/must-not-reach-private-resume.sock";
		attach(operation, TaskSessionLaunch(fixture.launch, config));
		return operation;
	};
	auto service = new TaskMutationService(host);
	auto reply = MutationReplySocket((Data data) {
		replies ~= cast(string) data.toGC();
		guard.cancel();
	});
	auto revert = service.new NativeHistoryRevert(reply, 1, "user", kill);
	assert(task.nativeUndoState == NativeUndoState.backingUp);
	revert.backedUp();
	assert(task.nativeUndoState == NativeUndoState.inFlight);
	auto mutation = AgentDriver.copilot in TaskMutationService.nativeHistoryMutations;
	void openPrivateOwner()
	{
		service.revertStoppedNativeHistory(revert, access, mutation, NativeHistorySource.init,
			(AgentSession session, void delegate() dispatched) =>
				mutation.undo(session, HistoryBoundary("user", HistoryBoundaryKind.user), false, null, dispatched));
	}
	if (kill)
		openPrivateOwner();
	else
		revert.stop(&openPrivateOwner);

	void checkEOF()
	{
		if (!exists(fixture.eofPath))
		{
			if (!guard.fired() && replies.length == 0)
				setTimeout(&checkEOF, 10.msecs);
			return;
		}
		assert(runner.nativeHistorySourceOperationInProgress(1) && !reloaded && !woke && replies.length == 0);
		assert(task.history.lineage == originalLineage);
		checkedEOF = true;
		write(fixture.releasePath, "");
	}
	void closeAfterTruncate()
	{
		if (!exists(fixture.truncatePath))
		{
			if (!guard.fired() && replies.length == 0)
				setTimeout(&closeAfterTruncate, 10.msecs);
			return;
		}
		assert(runner.killTask(1, true) is null);
		assert(!task.wasKilledByUser && !task.treeKilled);
		checkEOF();
	}
	if (kill)
		setTimeout(&closeAfterTruncate, 10.msecs);
	else
		setTimeout(&checkEOF, 10.msecs);
	socketManager.loop();
	assert(!guard.fired() && checkedEOF && reloaded);
	assert(woke == (outcome == PrivateCopilotUndo.succeeded));
	assert(task.nativeUndoState == NativeUndoState.idle && !task.undoStopInProgress);
	assert(task.applyCodexUndoStopStatus is null);
	assert(stopStatusPublications == (rejected ? 1 : 0));
	assert(replies.length == 1);
	if (rejected)
	{
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.tid == 1);
		assert(error.message.canFind("operation refused"), error.message);
	}
	else
		assert(jsonParse!UndoResultMessage(replies[0]).type == "undo_result");
}

@("Copilot response undo counts the selected reply and rejects a preview after another reply finishes")
unittest
{
	import cydo.protocol : TaskEventEnvelope;
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	void publish(string event)
	{
		task.history.appendLive(Data(toJson(TaskEventEnvelope(1, 0,
			JSONFragment(event))).representation), null);
	}
	publish(`{"type":"item/started","item_type":"user_message","uuid":"root"}`);
	publish(`{"type":"turn/stop","uuid":"selected","history_boundary":{"anchor":"through:end","kind":"agent_turn"}}`);

	auto agent = new CopilotAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(AgentDriver.copilot, "/profile"), "session");
	TaskMutationServiceHost host;
	host.historySourceAgent = (const TaskData*) => testTaskAgent("copilot", agent);
	host.historyOperationsChanged = (int) {};
	bool waitingForExit;
	host.requestTaskDead = (int, void delegate(), EndMode mode) {
		assert(mode == EndMode.cancelTurn);
		waitingForExit = true;
		return new Promise!void;
	};
	host.getTask = (int) => &task;
	host.resolveTaskHistory = (int) => TaskHistoryResolution.access(access);
	host.captureNativeHistorySource = (int, const ref HistoryAccess, HistoryOperationLaunchContext, GitMetadataSource) => NativeHistorySource.init;
	host.whenHistoryLoaded = (int, void delegate() ready, void delegate(string)) { ready(); };
	host.nativeSessionState = (int) => NativeSessionState.liveReady;
	host.servedHistoryMode = (int) => ubyte(0);
	AgentSession mapped;
	host.sessionForTask = (int) => mapped;
	host.writableSession = (int) => mapped;
	auto service = makeTestTaskMutationService(host);
	auto mutation = AgentDriver.copilot in TaskMutationService.nativeHistoryMutations;
	string result;
	auto socket = MutationReplySocket((Data data) { result = cast(string) data.toGC(); },
		correlationId: "preview-copilot");
	WsMessage request;
	request.anchor = "through:end";
	request.revert_conversation = true;
	request.dry_run = true;
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	assert(result ==
		`{"type":"undo_preview","tid":1,"correlation_id":"preview-copilot","messages_removed":1,"count_unit":"history_entries","can_revert_files":false,"scope":"1 8575b2c9683596d519df1c89545df6f65d4ddd2fe3387b9a6b3cadd0b4ba2c36"}`, result);
	const original = jsonParse!UndoPreviewMessage(result);

	auto pending = new TestCopilotEchoOrder(false);
	pending.session.onOutput = (TranslatedEvent event) { publish(event.translated); };
	mapped = pending.session;
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	assert(jsonParse!UndoPreviewMessage(result).scope_.length == 0);
	pending.connection.respond(pending.request, pending.success());
	drainNextTicksAndDueTimers();
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	assert(jsonParse!UndoPreviewMessage(result).scope_.length == 0);
	pending.idle("previous-end");
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	assert(jsonParse!UndoPreviewMessage(result).scope_.length == 0);

	request.dry_run = false;
	request.expected_scope = original.scope_;
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	drainNextTicks();
	assert(jsonParse!ErrorMessage(result).message == TaskMutationService.undoScopeChanged);
	assert(pending.connection.sentMessages.length == 0);

	pending.echo("later-user");
	drainNextTicksAndDueTimers();
	assert(pending.session.nativeUndoScopeBound && !pending.session.nativeHistoryIdle);
	request.dry_run = true;
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	auto stale = jsonParse!UndoPreviewMessage(result);
	assert(stale.messages_removed == 2 && stale.scope_.length > 0 && stale.scope_ != original.scope_);
	publish(`{"type":"turn/stop","uuid":"later-assistant","history_boundary":{"anchor":"through:later-end","kind":"agent_turn"}}`);
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	auto fresh = jsonParse!UndoPreviewMessage(result);
	assert(fresh.messages_removed == 3 && fresh.scope_ != stale.scope_);

	request.dry_run = false;
	request.expected_scope = stale.scope_;
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	drainNextTicks();
	assert(jsonParse!ErrorMessage(result).message == TaskMutationService.undoScopeChanged);

	request.expected_scope = fresh.scope_;
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	drainNextTicks();
	assert(waitingForExit && task.nativeUndoState == NativeUndoState.backingUp);
	assert(pending.connection.sentMessages.length == 0);
	pending.confirmedExit(0);
	drainNextTicksAndDueTimers();
}

@("A cancelled Copilot prompt binds undo only after the served exit reload")
unittest
{
	import cydo.agent.contract : DriverHistory;
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : TaskEventEnvelope;
	import cydo.workflow.history.pipeline : DriverHistoryPipelineFixture;

	auto fixture = new DriverHistoryPipelineFixture;
	fixture.task.history.reset(Watermark.none());
	enum earlier = `{"id":"earlier","type":"user.message","data":{"content":"earlier","messageId":"m0"}}`;
	auto replay = (new CopilotAgent).createHistoryReplay();
	auto rows = replay.translateHistoryLine(earlier, 1);
	fixture.task.history.appendLive(Data(toJson(TaskEventEnvelope(fixture.tid, 0,
		JSONFragment(rows[0].translated))).representation), rows[0].raw);
	auto pending = new TestCopilotEchoOrder(false);
	auto live = pending.session;
	pending.connection.respond(pending.request, pending.success());
	drainNextTicksAndDueTimers();
	live.invalidatePendingSubmittedMessages();
	pending.echo("cancelled");
	drainNextTicksAndDueTimers();

	int count;
	bool bound;
	TaskMutationService.copilotUndoScope(fixture.task.history, 0, live, count, bound);
	assert(!bound && count == 1);
	pending.confirmedExit(0);
	drainNextTicksAndDueTimers();

	rows ~= replay.translateHistoryLine(
		`{"id":"cancelled","type":"user.message","data":{"content":"prompt","messageId":"m"}}`, 2);
	fixture.task.history.reset(Watermark.driverServed());
	bool loaded;
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () { loaded = true; });
	drainNextTicksAndDueTimers();
	DriverHistory served;
	served.nativeTurnIds = ["earlier", "cancelled"];
	served.events = rows ~ replay.finishHistoryReplay();
	fixture.reads[0].fulfill(served);
	drainNextTicksAndDueTimers();
	assert(loaded);
	TaskMutationService.copilotUndoScope(fixture.task.history, 0, null, count, bound);
	assert(bound && count == 2);
}

@("A Copilot reply after a killed tool run has the same undo scope live and after replay")
unittest
{
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.protocol : TaskEventEnvelope;
	import cydo.agent.sdk : SdkEvent;

	auto agent = new CopilotAgent;
	TaskData live = TaskData(1, "", "");
	TaskData served = TaskData(1, "", "");
	live.history.reset(Watermark.none());
	served.history.reset(Watermark.none());

	void append(ref HistoryStore store, TranslatedEvent row)
	{
		store.appendLive(Data(toJson(TaskEventEnvelope(1, 0,
			JSONFragment(row.translated))).representation), row.raw);
	}

	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &live,
		sendToSubscribed: (int, Data, Nullable!ulong, scope void delegate()) {},
		broadcastHistoryOperations: (int) {},
	));
	auto killed = new TestCopilotEchoOrder(false);
	killed.session.onOutput = (row) { pipeline.appendAndBroadcastTaskEvent(1, row); };
	killed.connection.respond(killed.request, killed.success());
	drainNextTicksAndDueTimers();
	killed.echo("first-user");
	killed.event("assistant.turn_start", "first-start");
	killed.event("assistant.message", "killed-assistant", `{"messageId":"m0","content":""}`);
	killed.tool();
	killed.confirmedExit(-9);
	drainNextTicksAndDueTimers();

	auto resumed = new TestCopilotEchoOrder(false);
	resumed.session.onOutput = (row) { pipeline.appendAndBroadcastTaskEvent(1, row); };
	resumed.event("tool.execution_complete", "late-tool", `{"toolCallId":"answer","success":false,"result":"interrupted"}`);
	resumed.connection.respond(resumed.request, resumed.success());
	drainNextTicksAndDueTimers();
	resumed.echo("second-user");
	resumed.event("assistant.turn_start", "second-start");
	resumed.event("assistant.message", "second-assistant", `{"messageId":"m2","content":"reply"}`);
	resumed.event("assistant.turn_end", "second-end");
	resumed.idle("second-end");
	drainNextTicksAndDueTimers();

	enum journal = [
		`{"id":"first-user","type":"user.message","data":{"content":"prompt"}}`,
		`{"id":"first-start","type":"assistant.turn_start","data":{}}`,
		`{"id":"killed-assistant","type":"assistant.message","data":{"messageId":"m0","content":""}}`,
		`{"id":"native-answer","type":"tool.execution_start","data":{"toolCallId":"answer","toolName":"cydo-Answer"}}`,
		`{"id":"late-tool","type":"tool.execution_complete","data":{"toolCallId":"answer","success":false,"result":"interrupted"}}`,
		`{"id":"second-user","type":"user.message","data":{"content":"prompt"}}`,
		`{"id":"second-start","type":"assistant.turn_start","data":{}}`,
		`{"id":"second-assistant","type":"assistant.message","data":{"messageId":"m2","content":"reply"}}`,
		`{"id":"second-end","type":"assistant.turn_end","data":{}}`,
	];
	SdkEvent[] events;
	foreach (line; journal)
		events ~= jsonParse!SdkEvent(line);
	foreach (row; agent.translatePersistedHistory(events, null).events)
		append(served.history, row);

	string scopeFor(ref HistoryStore store)
	{
		assert(assertHistoryScanCandidatesMatchParse(store).boundaries == 3);
		TaskMutationService.assertLoadedBoundaryLookupMatchesParse(store);
		HistoryBoundary boundary;
		bool opens;
		size_t seq;
		assert(TaskMutationService.resolveLoadedBoundary(store, "through:second-end", boundary, opens, seq));
		int count;
		bool bound;
		auto scope_ = TaskMutationService.copilotUndoScope(store, seq, null, count, bound);
		assert(bound && count == 1 && scope_ == TaskMutationService.undoScope(1, ["second-assistant"]));
		return scope_;
	}
	assert(scopeFor(live.history) == scopeFor(served.history));
	resumed.confirmedExit(0);
	drainNextTicksAndDueTimers();
}

@("An undo confirmation racing a Copilot run stamp is rejected before dispatch")
unittest
{
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto agent = new CopilotAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(AgentDriver.copilot, "/profile"), "echo-order");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		sendToSubscribed: (int, Data, Nullable!ulong, scope void delegate()) {},
		broadcastHistoryOperations: (int) {},
	));
	foreach (event; [
		`{"type":"item/started","item_type":"user_message","uuid":"root"}`,
		`{"type":"turn/stop","uuid":"selected","history_boundary":{"anchor":"through:end","kind":"agent_turn"}}`,
	])
		pipeline.appendAndBroadcastTaskEvent(1, TranslatedEvent(event, null));

	auto pending = new TestCopilotEchoOrder(false);
	pending.session.onOutput = (row) { pipeline.appendAndBroadcastTaskEvent(1, row); };
	pending.connection.respond(pending.request, pending.success());
	drainNextTicksAndDueTimers();
	pending.echo("later");
	pending.event("assistant.message", "later-assistant", `{"messageId":"m","content":"reply"}`);
	pending.event("assistant.turn_end", "later-end");
	drainNextTicksAndDueTimers();

	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		writableSession: (int) => pending.session,
		sessionForTask: (int) => pending.session,
		nativeSessionState: (int) => NativeSessionState.liveReady,
		servedHistoryMode: (int) => ubyte(0),
		whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
	));
	auto mutation = AgentDriver.copilot in TaskMutationService.nativeHistoryMutations;
	string result;
	auto socket = MutationReplySocket((Data data) { result = cast(string) data.toGC(); });
	WsMessage request;
	request.anchor = "through:end";
	request.revert_conversation = true;
	request.dry_run = true;
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	const preview = jsonParse!UndoPreviewMessage(result);
	assert(preview.messages_removed == 2 && preview.scope_.length);

	pending.idle("later-end");
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	const stamped = jsonParse!UndoPreviewMessage(result);
	assert(stamped.messages_removed == 3 && stamped.scope_ != preview.scope_);

	request.dry_run = false;
	request.expected_scope = preview.scope_;
	service.undoNativeHistory(socket, 1, UndoRequest(request), access, mutation);
	drainNextTicks();
	assert(jsonParse!ErrorMessage(result).message == TaskMutationService.undoScopeChanged);
	assert(pending.connection.sentMessages.length == 0);
	pending.confirmedExit(0);
	drainNextTicksAndDueTimers();
}

@("A resumed Copilot owner reconciles standalone durable rows before the first history load")
unittest
{
	foreach (suppressedRoot; [false, true])
		testCopilotStandaloneOverlap(suppressedRoot);
}

version (unittest) private void testCopilotStandaloneOverlap(bool suppressedRoot)
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.agent.sdk : SdkEvent;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	enum tid = 1;
	enum sessionId = "echo-order";
	auto agent = new CopilotAgent;
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", true);
	test.reject(); // The fixture starts with a send. Retire it without opening a run.
	drainNextTicksAndDueTimers();

	auto profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	auto access = HistoryAccess.driverServed(agent, profile, sessionId);
	auto task = TaskData(tid, "local", "/tmp");
	task.history.reset(Watermark.driverServed());
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		loadDriverHistory: (int, HistoryAccess resolved) =>
			agent.loadHistory(resolved.sessionId, resolved.profile,
				() => cast(AgentSession) test.session, () => task.history.liveNativeTurnIds, null),
		broadcastHistoryOperations: (int) {},
	));
	test.session.onLiveHistoryEvent = &task.history.noteLiveNativeTurn;
	test.session.onOutput = (TranslatedEvent event) { pipeline.appendAndBroadcastTaskEvent(tid, event); };

	enum correction = "[SYSTEM: Aborted tool call correction]\n\nInterrupted\n\n[/SYSTEM]";
	auto correctionData = toJson(["content": correction]);
	bool imported;
	test.session.correctAbortedToolCall("Interrupted").then(() { imported = true; }).ignoreResult();
	auto importRequest = test.connection.takeRequest("session.history.importConversation");
	auto importReply = test.success();
	importReply.result = jsonParse!(typeof(importReply.result))("null");
	test.connection.respond(importRequest, importReply);
	test.event("user.message", "correction", correctionData);
	enum noticeData = `{"warningType":"context_limit","message":"Review settings"}`;
	test.event("session.warning", "notice", noticeData);
	test.event("test.unknown_event", "unknown");
	drainNextTicksAndDueTimers();
	if (suppressedRoot)
	{
		test.submit("prompt", "suppressed");
		auto send = test.connection.takeRequest("session.send");
		auto reply = test.success();
		reply.result = jsonParse!(typeof(reply.result))(`{"messageId":"suppressed-id"}`);
		test.connection.respond(send, reply);
		drainNextTicksAndDueTimers();
		test.session.invalidatePendingSubmittedMessages();
		test.event("user.message", "suppressed", `{"content":"prompt","messageId":"suppressed-id"}`);
		test.event("session.warning", "suppressed-notice", noticeData);
		assert("suppressed" !in task.history.liveNativeTurnIds
			&& "suppressed-notice" in task.history.liveNativeTurnIds);
	}
	drainNextTicksAndDueTimers();
	assert(imported && !task.history.isLoaded && !task.history.isLoading);
	assert("correction" in task.history.liveNativeTurnIds && "notice" in task.history.liveNativeTurnIds
		&& "unknown" in task.history.liveNativeTurnIds);

	bool loaded;
	pipeline.whenHistoryLoaded(tid, () { loaded = true; });
	auto read = test.connection.takeRequest("sessions.readPersistedEvents");
	auto page = test.success();
	page.result = jsonParse!(typeof(page.result))(
		`{"cursorStatus":"ok","hasMore":false,"events":[`
		~ `{"type":"user.message","id":"previous","timestamp":"2026-07-24T00:00:00Z","data":{"content":"previous prompt","messageId":"previous-id"}},`
		~ `{"type":"user.message","id":"correction","timestamp":"2026-07-24T00:00:01Z","data":` ~ correctionData ~ `},`
		~ `{"type":"session.warning","id":"notice","timestamp":"2026-07-24T00:00:02Z","data":` ~ noticeData ~ `},`
		~ `{"type":"test.unknown_event","id":"unknown","timestamp":"2026-07-24T00:00:03Z","data":{}}`
		~ (suppressedRoot
			? `,{"type":"user.message","id":"suppressed","timestamp":"2026-07-24T00:00:04Z","data":{"content":"prompt","messageId":"suppressed-id"}},`
				~ `{"type":"session.warning","id":"suppressed-notice","timestamp":"2026-07-24T00:00:05Z","data":` ~ noticeData ~ "}"
			: "") ~ "]}");
	test.connection.respond(read, page);
	drainNextTicksAndDueTimers();
	assert(loaded && task.history.isLoaded);
	assert(assertHistoryScanCandidatesMatchParse(task.history).boundaries > 0);
	TaskMutationService.assertLoadedBoundaryLookupMatchesParse(task.history);

	size_t corrections, notices, unknown, suppressedNotices;
	foreach (seq; 0 .. task.history.length)
	{
		import ae.utils.array : as;
		task.history[seq].enter((scope const(ubyte)[] bytes) {
			auto entry = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			corrections += entry.event.uuid == "correction";
			notices += entry.event.uuid == "notice";
			suppressedNotices += entry.event.uuid == "suppressed-notice";
			if (entry.event.type == "agent/unrecognized")
				unknown += jsonParse!SdkEvent(task.history.rawAt(seq)).id == "unknown";
		});
	}
	assert(corrections == 1 && notices == 1 && unknown == 1 && suppressedNotices == cast(size_t) suppressedRoot);
	size_t matchedSeq;
	bool opensConversation;
	HistoryBoundary boundary;
	assert(TaskMutationService.resolveLoadedBoundary(task.history, "previous", boundary, opensConversation, matchedSeq));
	int count;
	bool bound;
	auto scopeToken = TaskMutationService.copilotUndoScope(task.history, matchedSeq, test.session, count, bound);
	assert(bound == !suppressedRoot && scopeToken.length && count == (suppressedRoot ? 3 : 2));
}

@("A Copilot notification does not invalidate an open Undo preview")
unittest
{
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.agent.drivers.copilot_reasoning_test : copilotCapture, feedCopilotCapture;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	enum tid = 1;
	auto agent = new CopilotAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(AgentDriver.copilot, "/profile"), "echo-order");
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", false, "SPIKE OWNER run Alpha and Beta");
	auto task = TaskData(tid, "local", "/tmp");
	task.history.reset(Watermark.none());
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		sendToSubscribed: (int, Data, Nullable!ulong, scope void delegate()) {},
		broadcastHistoryOperations: (int) {},
	));
	test.session.onOutput = (row) { pipeline.appendAndBroadcastTaskEvent(tid, row); };

	auto live = copilotCapture!"control-idle-bg/live"();
	string promptId;
	size_t notification;
	foreach (index, event; live)
	{
		if (event.type == "system.notification")
		{
			notification = index;
			break;
		}
		if (event.type == "user.message" && !event.agentId.length)
			promptId = event.id;
		test.feedCopilotCapture(event);
	}
	assert(promptId.length && notification > 0 && !test.session.nativeHistoryIdle);

	bool accepted;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		captureNativeHistorySource: (int, const ref HistoryAccess, HistoryOperationLaunchContext, SandboxPathMetadataGrant) => NativeHistorySource.init,
		writableSession: (int) => test.session,
		sessionForTask: (int) => test.session,
		nativeSessionState: (int) => NativeSessionState.liveBusy,
		servedHistoryMode: (int) => ubyte(0),
		whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
		requestTaskDead: (int, void delegate(), EndMode mode) {
			assert(mode == EndMode.cancelTurn);
			accepted = true;
			return new Promise!void;
		},
	));
	auto mutation = AgentDriver.copilot in TaskMutationService.nativeHistoryMutations;
	string result;
	auto socket = MutationReplySocket((Data data) { result = cast(string) data.toGC(); });
	WsMessage request;
	request.anchor = promptId;
	request.revert_conversation = true;
	request.dry_run = true;
	service.undoNativeHistory(socket, tid, UndoRequest(request), access, mutation);
	auto preview = jsonParse!UndoPreviewMessage(result);
	assert(preview.messages_removed == 1 && preview.scope_.length);

	test.feedCopilotCapture(live[notification]);
	request.dry_run = false;
	request.expected_scope = preview.scope_;
	result = null;
	service.undoNativeHistory(socket, tid, UndoRequest(request), access, mutation);
	drainNextTicksAndDueTimers();
	// A busy owner must stop before making the backup. Reaching that stop
	// proves the preview survived confirmation and Undo was admitted.
	assert(accepted && task.nativeUndoState == NativeUndoState.backingUp, result);
	assert(!result.length);
	test.confirmedExit(0);
	drainNextTicksAndDueTimers();
}

@("A resumed Copilot notification run merges with served history once")
unittest
{
	import std.algorithm : find;
	import ae.utils.array : as;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.contract : ResourceDiscovery;
	import cydo.agent.drivers.copilot : TestCopilotEchoOrder;
	import cydo.agent.drivers.copilot_reasoning_test : copilotCapture;
	import cydo.agent.sdk : SdkEvent;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.protocol : TaskResourceKind;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	enum tid = 1;
	auto agent = new CopilotAgent;
	auto test = new TestCopilotEchoOrder(false, "SYSTEM", true);
	test.reject();
	drainNextTicksAndDueTimers();

	auto profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	auto access = HistoryAccess.driverServed(agent, profile, "echo-order");
	auto task = TaskData(tid, "local", "/tmp");
	task.history.reset(Watermark.driverServed());
	ResourceDiscovery[] discovered;
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		loadDriverHistory: (int, HistoryAccess resolved) =>
			agent.loadHistory(resolved.sessionId, resolved.profile,
				() => cast(AgentSession) test.session, () => task.history.liveNativeTurnIds, null),
		sendToSubscribed: (int, Data, Nullable!ulong, scope void delegate()) {},
		broadcastHistoryOperations: (int) {},
		discoverResources: (int owner, ResourceDiscovery[] resources) {
			assert(owner == tid);
			discovered = resources;
		},
	));
	test.session.onLiveHistoryEvent = &task.history.noteLiveNativeTurn;
	test.session.onOutput = (TranslatedEvent event) { pipeline.appendAndBroadcastTaskEvent(tid, event); };

	bool loaded;
	pipeline.whenHistoryLoaded(tid, () { loaded = true; });
	auto read = test.connection.takeRequest("sessions.readPersistedEvents");
	auto live = copilotCapture!"interaction-durable/live"();
	auto suffix = live.find!(event => event.type == "session.resume");
	assert(suffix.length);
	foreach (event; suffix)
		test.session.handleEvent(event);

	auto journal = copilotCapture!"interaction-durable/after-restart.disk.events"();
	auto page = test.success();
	page.result = jsonParse!(typeof(page.result))(
		`{"cursorStatus":"ok","hasMore":false,"events":` ~ toJson(journal) ~ "}");
	test.connection.respond(read, page);
	drainNextTicksAndDueTimers();
	assert(loaded && task.history.isLoaded);
	assert(discovered.length == 2);
	foreach (resource; discovered)
	{
		auto invocation = journal.find!(event => event.type == "subagent.started"
			&& event.agentId == resource.resource.id);
		assert(invocation.length && resource.resource.kind == TaskResourceKind.copilot_subagent);
		assert(resource.toolUseId == invocation[0].data["toolCallId"].deserializeTo!string);
	}

	size_t[string] starts, completions;
	foreach (seq; 0 .. task.history.length)
	{
		auto raw = task.history.rawAt(seq);
		if (!raw.length)
			continue;
		task.history[seq].enter((scope const(ubyte)[] bytes) {
			auto entry = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			if (entry.event.type == "item/started")
				++starts[jsonParse!SdkEvent(raw).id];
			else if (entry.event.type == "item/completed")
				++completions[jsonParse!SdkEvent(raw).id];
		});
	}
	auto prompt = journal.find!(event => !event.agentId.length && event.type == "user.message");
	assert(prompt.length && starts.get(prompt[0].id, 0) == 1);
	foreach (type; ["system.notification", "tool.execution_start"])
	{
		auto rows = suffix.find!(event => event.type == type);
		assert(rows.length && starts.get(rows[0].id, 0) == 1, type);
	}
	auto answer = suffix.find!(event => event.type == "assistant.turn_start")
		.find!(event => event.type == "assistant.message");
	// The live answer starts on its first delta and completes on the durable message.
	assert(answer.length && completions.get(answer[0].id, 0) == 1, "resumed answer");
}

version (linux)
@("The private Copilot owner uses the admitted profile, blocks wake, and holds the shutdown drain until SDK exit")
unittest
{
	foreach (status; [TaskStatus.active, TaskStatus.waiting, TaskStatus.failed])
		checkPrivateCopilotHistoryOwner(status, true);
	checkPrivateCopilotHistoryOwner(TaskStatus.active, false);
}

version (linux) version (unittest)
private void checkPrivateCopilotHistoryOwner(TaskStatus status, bool kill)
{
	import core.time : msecs;
	import ae.sys.timing : setTimeout;
	import cydo.agent.drivers.copilot : TestCopilotHistorySdk;
	import cydo.foundation.testing : HangGuard, drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : exists, write;

	enum tid = 1;
	auto dir = TestDir("copilot-source-operation");
	auto sdk = new TestCopilotHistorySdk(dir.path, "resume");
	auto agent = new CopilotAgent;
	auto profile = NativeHistoryProfile(AgentDriver.copilot, dir.path, true);
	auto access = HistoryAccess.driverServed(agent, profile, "source");
	TaskData task = TaskData(tid, "", "");
	task.agentName = "copilot";
	task.status = status;
	task.agentSessionId = access.sessionId;

	auto runner = new MutationTestRunner(dir.path, TaskSessionRunnerHost(
		getTask: (int id) => id == tid ? &task : null,
		shuttingDown: () => false,
		catalogChanged: (int) {},
		pauseAvailabilityChanged: (int) {},
	));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Dead));

	HistorySourceLaunch launch;
	launch.history.agent = agent;
	launch.history.profile = profile;
	launch.history.rule = agent.nativeHistoryRule;
	launch.history.sandbox.env["HOME"] = dir.path;
	launch.history.sandbox.env["COPILOT_HOME"] = dir.path;
	launch.sessionConfig.mcpSocketPath = "/must-not-reach-private-resume.sock";
	launch.workDir = dir.path;
	launch.executable = sdk.launch.executablePath;
	auto captured = NativeHistorySource(Nullable!HistorySourceLaunch(launch));

	auto service = new TaskMutationService(TaskMutationServiceHost(
		openNativeHistorySourceOperation: (int id, const ref HistoryAccess source,
			NativeHistorySource context, string name, bool matches,
			NativeHistorySourceOperation function(ProcessLaunch) create,
			void delegate(NativeHistorySourceOperation, TaskSessionLaunch) attach)
			=> runner.openNativeHistorySourceOperation!NativeHistorySourceOperation(id, source,
				context, name, matches, create, (NativeHistorySourceOperation operation, TaskSessionLaunch prepared) {
					assert(prepared.processLaunch.nativeHistoryProfile == profile);
					attach(operation, prepared);
				}),
	));

	bool sawEOF, drained;
	string failure;
	auto guard = HangGuard("Copilot source operation drains after SDK exit",
		{ write(sdk.releasePath, ""); runner.shutdownSessions(); });
	scope (exit) guard.cancel();

	auto owner = TaskMutationService.openCopilotHistoryOwner(service, tid, access, captured);
	runner.resumeTask(tid).then(() { assert(0, "Wake succeeded while the private owner was registered"); },
		(Exception error) { failure = error.msg; }).ignoreResult();
	drainNextTicksAndDueTimers();
	assert(failure == "Copilot fork source operation is in progress", failure);
	failure = null;

	void checkEOF()
	{
		if (!exists(sdk.eofPath))
		{
			if (!guard.fired() && !failure.length)
				setTimeout(&checkEOF, 10.msecs);
			return;
		}
		assert(!drained);
		assert(!runner.taskCanKill(tid));
		assert(task.status == status);
		sawEOF = true;
		write(sdk.releasePath, "");
	}
	owner.whenReady((AgentSession session) {
		(cast(CopilotSession) session).truncateHistory(HistoryBoundary("user", HistoryBoundaryKind.user))
			.then({
				assert(runner.taskCanKill(tid));
				if (kill)
					assert(runner.killTask(tid, true) is null);
				else
					owner.close();
				assert(!runner.taskCanKill(tid));
				runner.whenSessionOwnersDrained().then({
					assert(sawEOF);
					drained = true;
					guard.cancel();
				}).ignoreResult();
				setTimeout(&checkEOF, 10.msecs);
			}, (Exception error) { failure = error.msg; owner.close(); write(sdk.releasePath, ""); })
			.ignoreResult();
	}, (Exception error) { failure = error.msg; }).ignoreResult();
	string exitFailure;
	owner.closeSettled.except((Exception error) { exitFailure = error.msg; }).ignoreResult();
	socketManager.loop();
	assert(!failure.length, failure);
	assert(!exitFailure.length, exitFailure);
	assert(!guard.fired() && sawEOF && drained && task.status == status);
}

@("Opening a private Copilot history source refuses mapped tasks and mismatched captured profiles")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : YieldGateTestSession;
	import std.exception : collectExceptionMsg;

	enum tid = 1;
	auto dir = TestDir("copilot-source-refusals");
	auto agent = new CopilotAgent;
	auto profile = NativeHistoryProfile(AgentDriver.copilot, dir.path);
	auto access = HistoryAccess.driverServed(agent, profile, "source");
	TaskData task = TaskData(tid, "", "");
	task.agentSessionId = access.sessionId;
	auto runner = new MutationTestRunner(dir.path, TaskSessionRunnerHost(getTask: (int) => &task));
	HistorySourceLaunch launch;
	launch.history.agent = agent;
	launch.history.profile = profile;

	void open()
	{
		auto captured = NativeHistorySource(Nullable!HistorySourceLaunch(launch));
		runner.openNativeHistorySourceOperation!NativeHistorySourceOperation(tid, access,
			captured, "Copilot", true,
			function NativeHistorySourceOperation(ProcessLaunch) {
				assert(0, "Refused source must not create an owner");
			},
			(NativeHistorySourceOperation, TaskSessionLaunch) { assert(0); });
	}

	launch.history.profile.rootFromEnv = true;
	assert(collectExceptionMsg(open()) == "Copilot fork source operation requires its admitted source context");
	launch.history.profile = profile;
	runner.bindResourceTestOwner(tid, new YieldGateTestSession, agent, profile);
	assert(collectExceptionMsg(open()) == "Copilot history source reopen requires an unmapped task");
}

@("A stopped Copilot fork reaches child admission without capturing or opening a source")
unittest
{
	import cydo.protocol : TaskEventEnvelope;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	auto agent = new CopilotAgent;
	auto profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	auto access = HistoryAccess.driverServed(agent, profile, "source");
	TaskData task = TaskData(tid, "", "");
	task.history.reset(Watermark.none());
	task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0, JSONFragment(
		`{"type":"item/started","item_type":"user_message","history_boundary":{"anchor":"before:prompt","kind":"user"},"text":"prompt"}`
	))).representation), null);
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int) => &task,
		whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
		nativeSessionState: (int) => NativeSessionState.dead,
		servedHistoryMode: (int) => ubyte(0),
		admitTaskAction: (int, TaskAction action) => TaskActionDecision(action, launchTid: tid, sourceProfile: profile),
		captureHistoryOperationLaunch: (int, const ref HistoryAccess, ref HistoryOperationLaunchContext, bool, GitMetadataSource) {},
		writableSession: (int) => null,
		sessionForTask: (int) => null,
		captureNativeHistorySource: delegate NativeHistorySource(int, const ref HistoryAccess, HistoryOperationLaunchContext, GitMetadataSource) {
			assert(0, "A cold Copilot fork must not capture the source");
		},
		taskCreationRefusal: (const TaskData*) => "Test child admission refusal",
	));
	string reply;
	service.forkNativeHistory(MutationReplySocket((Data data) { reply = cast(string) data.toGC(); }),
		tid, "before:prompt", access, AgentDriver.copilot in TaskMutationService.nativeHistoryMutations);
	drainNextTicks();
	assert(jsonParse!ErrorMessage(reply).message == "Fork failed: Test child admission refusal");
}

@("Stopped Codex undo backup waits for its private source operation to close before continuing")
unittest
{
	import ae.utils.jsonrpc : JsonRpcResponse;
	import cydo.agent.drivers.codex : CodexChildRouteFixture, CodexForkSourceOwner;
	import cydo.foundation.json : SerializedObject, jsonParse;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	alias SO = SerializedObject!(immutable char);

	auto persistence = Persistence(":memory:", Durability.fast);
	const tid = persistence.createTask("ws", "/project", "codex");
	auto backupFixture = new CodexChildRouteFixture("source-thread");
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	auto access = HistoryAccess.driverServed(backupFixture.agent, profile, "source-thread");

	TaskTable tasks;
	tasks[tid] = TaskData(tid, "ws", "/project");
	tasks[tid].agentName = "codex";
	tasks[tid].agentSessionId = "source-thread";
	tasks[tid].title = "Original";
	tasks[tid].status = TaskStatus.completed;

	auto backupOp = new CodexForkSourceOperation(ProcessLaunch.init);
	bool backupActive = true;
	backupOp.activate(() { backupActive = false; }, null);
	backupOp.attachOwner(new CodexForkSourceOwner(backupFixture.owner, "source-thread"));

	bool continued, failed;
	string[] replies;
	TaskMutationServiceHost host;
	host.persistence = () => &persistence;
	host.getTask = (int id) => id in tasks;
	host.putTask = (int id, TaskData td) { tasks[id] = move(td); };
	host.deleteTask = (int id) { tasks.remove(id); };
	host.setRelationType = (int, string) {};
	host.setTitle = (int, string) {};
	host.setAgentSessionId = (int, string) {};
	host.makeProcessQueueSF = (int) => null;
	host.emitTaskReload = (int, TaskReloadReason, string) {};
	host.broadcastTaskCreated = (TaskCreatedMessage) {};
	host.historySourceAgent = (const TaskData*) => testTaskAgent("codex", backupFixture.agent);
	host.prepareHistoryOperationLaunch = (int, HistoryOperationLaunchContext) {
		TaskSessionLaunch launch;
		launch.processLaunch.nativeHistoryProfile = profile;
		launch.sessionConfig.workDir = "/work";
		return launch;
	};
	host.openCodexForkSourceOperation = (int value, const ref HistoryAccess source, NativeHistorySource) {
		assert(value == tid && source.sessionId == "source-thread");
		return backupOp;
	};

	auto service = makeTestTaskMutationService(host);
	HistoryOperationLaunchContext destination;
	destination.history.profile = profile;
	service.backUpNativeHistory(
		MutationReplySocket((Data data) { replies ~= cast(string) data.toGC(); }),
		tid, access, AgentDriver.codex in TaskMutationService.nativeHistoryMutations,
		null, destination, NativeHistorySource.init,
		() {
			assert(!backupActive, "continueUndo ran while backup fork source operation was still active");
			continued = true;
		},
		(Exception) { failed = true; });
	drainNextTicks();

	// Complete the backup thread/fork and release the backup child thread.
	JsonRpcResponse forkReply;
	forkReply.result = jsonParse!SO(`{"thread":{"id":"backup-child"},"model":"model"}`);
	backupFixture.connection.respond(backupFixture.connection.takeRequest("thread/fork"), forkReply);
	drainNextTicks();
	JsonRpcResponse unsubscribed;
	unsubscribed.result = SO.from(["status": "unsubscribed"]);
	backupFixture.connection.respond(backupFixture.connection.takeRequest("thread/unsubscribe"), unsubscribed);
	backupFixture.connection.receiveThreadClosed("backup-child");
	drainNextTicks();

	// Source owner unsubscribe was sent and server is retiring, but process has not exited yet.
	backupFixture.connection.takeRequest("thread/unsubscribe");
	assert(backupActive, "backup source operation must remain active until confirmed exit");
	assert(!continued && !failed && replies.length == 0);

	// Confirmed exit releases the backup source operation and only then invokes continueUndo.
	backupFixture.server.confirmedExit(0);
	drainNextTicksAndDueTimers();
	assert(!backupActive && continued && !failed && replies.length == 0);
}

@("A sleeping task refuses undo and both edit mutations")
unittest
{
	enum tid = 1;
	auto task = TaskData(tid, "local", "/project");
	task.status = TaskStatus.sleeping;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: id => id == tid ? &task : null,
	));
	auto socket = new TestClient;
	MutationReply reply = (Data data) => socket.sendForTest(data);

	service.handleUndoTaskMsg(reply, WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "prompt"));
	service.handleEditMessage(reply, WsMessage(type: WsRequestType.edit_message, tid: tid, anchor: "prompt"));
	service.handleEditRawEvent(reply, WsMessage(type: WsRequestType.edit_raw_event, tid: tid, seq: 0));

	assert(socket.sent.length == 3);
	assert(jsonParse!ErrorMessage(socket.sent[0]).message == "Wake or end the wait before undoing");
	foreach (raw; socket.sent[1 .. $])
		assert(jsonParse!ErrorMessage(raw).message == "Wake or end the wait before editing");
}

version (unittest) private import cydo.workflow.sessions.task_runner : YieldGateTestSession;

version (unittest) private final class AlwaysBackupTestSession : YieldGateTestSession, NativeHistoryMutationSession
{
	string[] calls;
	bool revertFailure;
	bool preserveHistory = true;

	@property bool nativeHistoryIdle() { return true; }
	@property bool nativeHistoryTreeIdle() { return true; }
	@property bool preservesPreUndoHistory() { return preserveHistory; }
	@property void onNativeHistoryIdleChanged(void delegate()) {}
	@property void onNativeUndoScopeChanged(void delegate()) {}
}

@("Always-backup native undo forks before reverting the live owner in place")
unittest { checkAlwaysBackupNativeUndo(false); }

@("A failed in-place native revert preserves its live owner and backup")
unittest { checkAlwaysBackupNativeUndo(true); }

@("Always-backup native undo waits for a mapped closing owner before creating the backup")
unittest { checkAlwaysBackupNativeUndo(false, true); }

version (unittest) private void checkAlwaysBackupNativeUndo(bool revertFailure, bool closing = false)
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskEventEnvelope;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto persistence = Persistence(":memory:", Durability.fast);
	const tid = persistence.createTask("ws", "/project", "copilot");
	auto agent = new CopilotAgent;
	auto profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	auto access = HistoryAccess.driverServed(agent, profile, "original");
	TaskTable tasks;
	auto original = TaskData(tid, "ws", "/project");
	original.agentSessionId = access.sessionId;
	original.status = TaskStatus.completed;
	auto process = new TaskProcessQueue(delegate Promise!ProcessState(ProcessState) {
		assert(0, "In-place undo must not transition the process");
	}, ProcessState.Alive);
	original.installProcessQueue(process);
	persistence.setAgentSessionId(tid, access.sessionId);
	original.history.reset(Watermark.none());
	original.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0, JSONFragment(
		`{"type":"item/started","item_type":"user_message","uuid":"prompt","history_boundary":{"anchor":"before:prompt","kind":"user"}}`
	))).representation), null);
	tasks[tid] = move(original);

	auto owner = new AlwaysBackupTestSession;
	owner.revertFailure = revertFailure;
	if (closing)
		owner.end(EndMode.finishTurn);
	auto mapped = owner;
	void delegate() finishExit;
	int stops, backupTid;
	string reloadAnchor;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		persistence: () => &persistence,
		getTask: id => id in tasks,
		putTask: (int id, TaskData child) { tasks[id] = move(child); },
		deleteTask: (int id) { tasks.remove(id); },
		historySourceAgent: (const TaskData*) => testTaskAgent("copilot", agent),
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
		nativeSessionState: (int) => closing ? NativeSessionState.dead : NativeSessionState.liveReady,
		servedHistoryMode: (int) => ubyte(0),
		writableSession: (int) => closing ? null : mapped,
		sessionForTask: (int) => mapped,
		waitForTaskExit: (int id, void delegate() granted) {
			assert(id == tid && mapped is owner && owner.inputClosed);
			auto exited = new Promise!void;
			finishExit = () {
				mapped = null;
				granted();
				exited.fulfill();
			};
			return exited;
		},
		requestTaskDead: (int, void delegate(), EndMode) {
			stops++;
			return new Promise!void;
		},
		captureNativeHistorySource: (int, const ref HistoryAccess, HistoryOperationLaunchContext, SandboxPathMetadataGrant)
			=> NativeHistorySource.init,
		prepareHistoryOperationLaunch: (int, HistoryOperationLaunchContext destination) {
			TaskSessionLaunch launch;
			launch.processLaunch.nativeHistoryProfile = destination.history.profile;
			return launch;
		},
		makeProcessQueueSF: (int) => delegate (ProcessState state) => resolve(state),
		setRelationType: (int id, string relation) { persistence.setRelationType(id, relation); },
		setTitle: &persistence.setTitle,
		setAgentSessionId: &persistence.setAgentSessionId,
		emitTaskReload: (int id, TaskReloadReason reason, string anchor) {
			if (id == tid)
			{
				assert(reason == TaskReloadReason.undo);
				reloadAnchor = anchor;
			}
		},
		broadcastTaskCreated: (TaskCreatedMessage message) {
			assert(message.parent_tid == tid);
			backupTid = message.tid;
		},

	));

	TaskMutationService.NativeHistoryMutation mutation = *(AgentDriver.copilot in TaskMutationService.nativeHistoryMutations);
	mutation.backsUpEveryUndo = true;
	mutation.stopsBeforeBackup = false;
	mutation.wakesAfterStoppedUndo = false;
	mutation.ownerSession = (AgentSession session) => cast(AlwaysBackupTestSession) session;
	mutation.fork = (Agent, AgentSession session, int, string sessionId,
		HistoryBoundary boundary, ProcessLaunch, SessionConfig, void delegate(string) completed, void delegate(string)) {
		assert(sessionId == "original" && boundary.anchor is null);
		(cast(AlwaysBackupTestSession) session).calls ~= "fork";
		completed("backup-session");
	};
	mutation.undo = (AgentSession session, HistoryBoundary boundary, bool revertFiles, string confirmedCut, void delegate() dispatched) {
		assert(boundary.anchor == "before:prompt" && !revertFiles);
		auto live = cast(AlwaysBackupTestSession) session;
		live.calls ~= "revert";
		dispatched();
		auto promise = new Promise!void;
		if (live.revertFailure)
			promise.reject(new Exception("test revert refusal"));
		else
			promise.fulfill();
		return promise;
	};

	if (closing)
	{
		mutation.coldFork = (Agent, string sessionId, HistoryBoundary boundary, ProcessLaunch,
			void delegate(string) completed, void delegate(string)) {
			assert(sessionId == "original" && boundary.anchor is null);
			completed("backup-session");
		};
		mutation.openOwner = (TaskMutationService service, int tid, const ref HistoryAccess,
			NativeHistorySource) {
			enforce(service.host_.sessionForTask(tid) is null, "History source requires an unmapped task");
			assert(service.host_.persistence().loadTasks().length == 2);
			return TaskMutationService.NativeHistoryOwner(
				(void delegate(AgentSession) ready, void delegate(Exception)) {
					ready(new AlwaysBackupTestSession);
					return resolve();
				});
		};
	}

	string result;
	auto socket = MutationReplySocket((Data data) { result = cast(string) data.toGC(); });
	auto request = WsMessage(anchor: "before:prompt", dry_run: true, revert_conversation: true);
	service.undoNativeHistory(socket, tid, UndoRequest(request), access, &mutation);
	request.expected_scope = jsonParse!UndoPreviewMessage(result).scope_;
	request.dry_run = false;
	service.undoNativeHistory(socket, tid, UndoRequest(request), access, &mutation);
	drainNextTicks();

	if (closing)
	{
		assert(finishExit !is null && backupTid == 0 && persistence.loadTasks().length == 1,
			"Undo must wait for the closing owner before creating the backup");
		finishExit();
		drainNextTicks();
		assert(owner.calls.length == 0 && owner.endModes == [EndMode.finishTurn]);
	}
	else
	{
		assert(owner.calls == ["fork", "revert"]);
		assert(owner.alive && !owner.inputClosed && owner.endModes.length == 0);
	}
	assert(stops == 0);
	assert(tasks[tid].status == TaskStatus.completed && tasks[tid].agentSessionId == "original");
	assert(tasks[tid].processQueue is process && !process.deadPending);
	assert(backupTid > tid && tasks[backupTid].parentTid == tid);
	assert(tasks[backupTid].relationType == "undo-backup" && tasks[backupTid].agentSessionId == "backup-session");
	auto rows = persistence.loadTasks();
	assert(rows.length == 2);
	import std.algorithm : any;
	assert(rows.any!(row => row.tid == backupTid && row.agentSessionId == "backup-session"));
	if (revertFailure)
	{
		assert(jsonParse!ErrorMessage(result).message == "Undo failed: test revert refusal");
		assert(reloadAnchor is null);
	}
	else
	{
		assert(jsonParse!UndoResultMessage(result).tid == tid);
		assert(reloadAnchor == request.anchor);
	}
}

@("Native file undo previews paths without line counts and requires conversation undo")
unittest
{
	import cydo.protocol : TaskEventEnvelope;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.algorithm : canFind;

	enum tid = 1;
	auto agent = new CopilotAgent;
	auto access = HistoryAccess.driverServed(agent,
		NativeHistoryProfile(AgentDriver.copilot, "/profile"), "session");
	auto task = TaskData(tid, "", "");
	task.history.reset(Watermark.none());
	task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0, JSONFragment(
		`{"type":"item/started","item_type":"user_message","uuid":"prompt","history_boundary":{"anchor":"before:prompt","kind":"user"}}`
	))).representation), null);
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
		nativeSessionState: (int) => NativeSessionState.liveReady,
		servedHistoryMode: (int) => ubyte(0),
		writableSession: (int) => null,
		sessionForTask: (int) => null,
	));
	TaskMutationService.NativeHistoryMutation mutation = *(AgentDriver.copilot in TaskMutationService.nativeHistoryMutations);
	mutation.filesRequireConversation = true;

	string result;
	auto socket = MutationReplySocket((Data data) { result = cast(string) data.toGC(); });
	auto request = WsMessage(anchor: "before:prompt", dry_run: true, revert_conversation: true);

	mutation.filePlan = (ref HistoryStore, size_t, HistoryBoundary) =>
		TaskMutationService.NativeFileRevertPlan(true, null, ["project/a.txt", "project/b.txt"]);
	service.undoNativeHistory(socket, tid, UndoRequest(request), access, &mutation);
	auto preview = jsonParse!UndoPreviewMessage(result);
	assert(preview.can_revert_files && preview.files_require_conversation);
	assert(preview.file_changes.get.files_changed.get == ["project/a.txt", "project/b.txt"]);
	assert(!result.canFind("insertions") && !result.canFind("deletions"), result);
	assert(!result.canFind("failed_backup_files"), result);

	request.dry_run = false;
	request.expected_scope = preview.scope_;
	request.revert_files = true;
	request.revert_conversation = false;
	service.undoNativeHistory(socket, tid, UndoRequest(request), access, &mutation);
	assert(jsonParse!ErrorMessage(result).message.canFind("reverts files only together with the conversation"), result);

	mutation.filesRequireConversation = false;
	service.undoNativeHistory(socket, tid, UndoRequest(request), access, &mutation);
	assert(jsonParse!ErrorMessage(result).message.canFind("reverts files only together with the conversation"), result);

	mutation.filePlan = (ref HistoryStore, size_t, HistoryBoundary) =>
		TaskMutationService.NativeFileRevertPlan(false, "The selected file state is unavailable");
	request.revert_conversation = true;
	service.undoNativeHistory(socket, tid, UndoRequest(request), access, &mutation);
	assert(jsonParse!ErrorMessage(result).message == "The selected file state is unavailable", result);
}

@("Native undo on a virtual row requires an attached route and reloads with the undo anchor")
unittest
{
	import cydo.agent.contract : ActionState, ActionSupport, DriverHistory, HistoryTarget, ResourceLiveState, TaskResource;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskResourceKind;
	import cydo.workflow.sessions.task_runner : TaskSessionRunnerHost;
	import cydo.workflow.history.pipeline : DriverHistoryPipelineFixture;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto f = new DriverHistoryPipelineFixture(true);
	auto ownerTask = TaskData(f.tid + 1, "local", "/tmp");
	f.task.parentTid = ownerTask.tid;
	f.task.resource = TaskResource(TaskResourceKind.copilot_subagent, "child");
	static class VirtualUndoAgent : CopilotAgent
	{
		override ActionSupport capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
		{
			if (kind == TaskResourceKind.copilot_subagent)
				return ActionSupport(undo: !state.ownerAlive ? ActionState.ownerStopped
					: state.routeAttached ? ActionState.available : ActionState.routeDetached);
			return super.capabilities(kind, state);
		}
	}
	auto agent = new VirtualUndoAgent;
	auto profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	auto access = HistoryAccess.driverServed(agent, profile, DriverHistoryPipelineFixture.sessionId);
	access.target = HistoryTarget(f.task.resource.kind, f.task.resource.id);
	f.resolution = TaskHistoryResolution.access(access);

	string reloadAnchor;
	int reloads;
	f.pipeline.host_.resourceHistoryInvalidated = (int tid, scope Client[], TaskReloadReason reason, string anchor) {
		assert(tid == f.tid && reason == TaskReloadReason.undo);
		reloadAnchor = anchor;
		reloads++;
		f.pipeline.whenHistoryLoaded(tid, () {});
	};

	f.pipeline.whenHistoryLoaded(f.tid, () {});
	f.reads[0].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"item/started","item_type":"user_message","uuid":"prompt","history_boundary":{"anchor":"before:turn","kind":"user"}}`, null)]));
	drainNextTicks();
	assert(f.task.agentSessionId is null && f.task.history.length == 1);
	auto generation = f.task.history.deliveryGeneration;

	TaskData* getTask(int tid)
	{
		return tid == f.tid ? &f.task() : tid == ownerTask.tid ? &ownerTask : null;
	}
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: &getTask,
		taskAgent: (const TaskData*) => testTaskAgent("copilot", agent),
		catalogChanged: (int) {},
	));
	runner.bindResourceTestOwner(ownerTask.tid, new YieldGateTestSession, agent, profile);
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: &getTask,
		resolveTaskHistory: (int) => f.resolution,
		whenHistoryLoaded: (int tid, void delegate() ready, void delegate(string) fail)
			=> f.pipeline.whenHistoryLoaded(tid, ready, fail),
		nativeSessionState: (int) => runner.resourceSessionForTask(f.task) is null
			? NativeSessionState.liveBusy : NativeSessionState.liveReady,
		servedHistoryMode: (int) => ubyte(0),
		writableSession: &runner.writableSession,
		sessionForTask: &runner.sessionForTask,
		resourceSessionForTask: &runner.resourceSessionForTask,
		admitTaskAction: (int tid, TaskAction action) => runner.admitTask(*getTask(tid)).decide(action),
		reloadResourceHistory: &f.pipeline.resourceHistoryUndone,

	));
	string reply;
	MutationReply send = (Data data) { reply = cast(string) data.toGC(); };
	auto request = WsMessage(type: WsRequestType.undo_task, tid: f.tid, anchor: "before:turn", revert_conversation: true);

	service.handleUndoTaskMsg(send, request);
	drainNextTicks();
	assert(jsonParse!ErrorMessage(reply).message == "Copilot child undo requires the attached source route", reply);
	assert(reloads == 0 && f.task.history.deliveryGeneration == generation);

	auto route = new AlwaysBackupTestSession;
	route.preserveHistory = false;
	runner.registerResourceSession(ownerTask.tid, f.tid, route);
	assert(runner.writableSession(f.tid) is null);
	auto decision = runner.admitTask(f.task).decide(TaskAction.undo);
	assert(decision.admitted && decision.inPlace, "An idle virtual route admits undo in place");

	TaskMutationService.NativeHistoryMutation mutation = *(AgentDriver.copilot in TaskMutationService.nativeHistoryMutations);
	mutation.ownerSession = (AgentSession session) => cast(AlwaysBackupTestSession) session;
	mutation.undo = (AgentSession session, HistoryBoundary boundary, bool revertFiles, string confirmedCut, void delegate() dispatched) {
		assert(boundary.anchor == "before:turn" && !revertFiles);
		(cast(AlwaysBackupTestSession) session).calls ~= "revert";
		dispatched();
		return resolve();
	};
	request.dry_run = true;
	service.undoNativeHistory(MutationReplySocket.forUndo(send, request), f.tid, UndoRequest(request), access, &mutation);
	request.expected_scope = jsonParse!UndoPreviewMessage(reply).scope_;
	assert(request.expected_scope.length, reply);
	request.dry_run = false;
	service.undoNativeHistory(MutationReplySocket.forUndo(send, request), f.tid, UndoRequest(request), access, &mutation);
	drainNextTicks();
	assert(jsonParse!UndoResultMessage(reply).tid == f.tid);
	assert(route.calls == ["revert"]);
	assert(reloads == 1 && reloadAnchor == request.anchor);
	assert(f.task.history.deliveryGeneration != generation && f.reads.length == 2);
	f.reads[1].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(f.task.history.isLoaded && f.task.history.length == 0);
}

@("OpenCode previews native user and assistant cuts from recorded history")
unittest
{
	import cydo.agent.drivers.opencode.events : readJsonDiscriminator;
	import cydo.agent.drivers.opencode.history : MessagePage;
	import cydo.protocol : TaskEventEnvelope;

	static foreach (fixture; [
		["git-write.history.json", "msg_fixture_git_1", "written.txt"],
		["git-failed-step.history.json", "msg_fixture_failed_git", "written.txt"],
		["child-revert.pre-revert.history.json", "msg_fixture_spawn_revert", ""],
		["fork-revert.pre-revert.history.json", "msg_fixture_fr_1", ""],
		["steer-queue.history.json", "msg_fixture_sq_1", ""],
	])
	{{
		auto records = jsonParse!MessagePage(import("opencode/" ~ fixture[0])).data;
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		foreach (row; translateHistoryRecords(records))
			task.history.appendLive(Data(toJson(TaskEventEnvelope(1, 0,
				JSONFragment(row.translated))).representation), row.raw);

		void assertScope(string anchor, HistoryBoundaryKind kind, size_t expectedCut, int expectedCount)
		{
			HistoryBoundary boundary;
			bool opens;
			size_t seq;
			assert(TaskMutationService.resolveLoadedBoundary(task.history, anchor, boundary, opens, seq));
			assert(boundary.kind == kind && opens == (expectedCut == 0));
			auto cut = selectOpencodeUndoCut(records, boundary);
			assert(cut.kept == records[0 .. expectedCut] && cut.removed == records[expectedCut .. $]);
			assert(cut.messageId == readJsonDiscriminator(records[expectedCut].json, "id"));
			auto expected = OpencodeUndoCut(readJsonDiscriminator(records[expectedCut].json, "id"),
				records[0 .. expectedCut], records[expectedCut .. $]);
			int count;
			auto scope_ = TaskMutationService.opencodeUndoScope(task.history, cut, count);
			assert(count == expectedCount);
			assert(scope_ == opencodeCutDigest(expected));
		}

		static if (fixture[0] == "git-write.history.json")
			enum userCount = 6;
		else static if (fixture[0] == "git-failed-step.history.json")
			enum userCount = 1;
		else static if (fixture[0] == "child-revert.pre-revert.history.json")
			enum userCount = 3;
		else
			enum userCount = 4;
		assertScope(fixture[1], HistoryBoundaryKind.user, 0, userCount);
		static if (fixture[0] == "child-revert.pre-revert.history.json")
			assertScope("through:msg_28f351550001NItyhonrCvkQKC", HistoryBoundaryKind.agent_turn, 5, 1);
		else static if (fixture[0] == "steer-queue.history.json")
			assertScope("through:msg_27b716865001EJAci6XAXUmlju", HistoryBoundaryKind.agent_turn, 1, 3);

		auto boundary = HistoryBoundary(fixture[1], HistoryBoundaryKind.user);
		auto cut = selectOpencodeUndoCut(records, boundary);
		auto plan = TaskMutationService.opencodeFilePlan(cut, boundary);
		static if (fixture[0] == "git-failed-step.history.json")
			assert(plan.available && plan.files == [fixture[2]]);
		else static if (fixture[2].length)
			assert(plan.available && plan.files == [fixture[2], "shell.txt"]);
		else static if (fixture[0] == "child-revert.pre-revert.history.json")
			assert(!plan.available && plan.refusal == "This turn started subagents; their changes are not reverted");
		else
			assert(!plan.available && plan.refusal == "No file changes recorded (OpenCode needs a Git workspace for file snapshots)");
		boundary.kind = HistoryBoundaryKind.agent_turn;
		plan = TaskMutationService.opencodeFilePlan(cut, boundary);
		assert(!plan.available && plan.refusal == "File revert is only available when undoing a message");
	}}
}

version (unittest) private final class OpenCodeUndoHandoffFixture
{
	import cydo.agent.drivers.opencode.history : MessagePage;
	import cydo.protocol : TaskEventEnvelope;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	enum anchor = "msg_fixture_git_1";
	TaskData task;
	TaskMutationService service;
	AgentSession owner;
	OwnedJSONFragment[] records;
	Promise!(OwnedJSONFragment[]) heldRecords;
	string[] replies;
	int probes, launchCaptures, sourceCaptures, backupAttempts;
	HistoryAccess access;

	this(string projectPath)
	{
		auto profile = NativeHistoryProfile(AgentDriver.opencode, projectPath);
		access = HistoryAccess.driverServed(new OpencodeAgent, profile, "original");
		task = TaskData(tid, "local", projectPath);
		task.agentSessionId = access.sessionId;
		task.history.reset(Watermark.none());
		records = jsonParse!MessagePage(import("opencode/git-write.history.json")).data;
		foreach (row; translateHistoryRecords(records))
			task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0,
				JSONFragment(row.translated))).representation), row.raw);

		service = makeTestTaskMutationService(TaskMutationServiceHost(
			getTask: (int id) => id == tid ? &task : null,
			beginHistoryOperation: (int id) {
				assert(id == tid);
				task.acquireHistoryOperation((int) {});
				return () { task.releaseHistoryOperation((int) {}); };
			},
			sessionForTask: (int) => owner,
			writableSession: (int) => owner,
			nativeSessionState: (int) => owner is null ? NativeSessionState.dead : NativeSessionState.liveReady,
			servedHistoryMode: (int) => ubyte(0),
			admitTaskAction: (int id, TaskAction action) {
				assert(id == tid && action == TaskAction.undo);
				auto decision = TaskActionDecision(action, launchTid: tid, sourceProfile: profile,
					inPlace: owner !is null);
				decision.destination.history.profile = profile;
				return decision;
			},
			whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
			loadOpencodeUndoRecords: (int id, HistoryAccess resolved, AgentSession recordOwner) {
				assert(id == tid && resolved.sessionId == access.sessionId && recordOwner is owner);
				return heldRecords is null ? resolve(records) : heldRecords;
			},
			probeLaunchGitMetadata: (int) {
				++probes;
				return resolve(LaunchGitProbes.init);
			},
			captureHistoryOperationLaunch: (int, const ref HistoryAccess,
				ref HistoryOperationLaunchContext, bool, GitMetadataSource) {
				// Launch capture in a non-Git directory does not consult the metadata grant.
				++launchCaptures;
			},
			captureNativeHistorySource: delegate NativeHistorySource(int, const ref HistoryAccess,
				HistoryOperationLaunchContext, GitMetadataSource) {
				++sourceCaptures;
				throw new Exception("Unexpected native history source capture");
			},
			historySourceAgent: (const TaskData*) => testTaskAgent("opencode", access.agent),
			persistence: delegate Persistence*() {
				++backupAttempts;
				throw new Exception("Unexpected native undo backup");
			},
		));
	}

	void undo(WsMessage request)
	{
		MutationReply reply = (Data data) { replies ~= cast(string) data.toGC(); };
		service.undoNativeHistory(MutationReplySocket.forUndo(reply, request), tid, UndoRequest(request), access,
			AgentDriver.opencode in TaskMutationService.nativeHistoryMutations);
	}

	WsMessage previewAndConfirm()
	{
		auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: anchor,
			dry_run: true, revert_conversation: true, correlation_id: "preview");
		undo(request);
		drainNextTicks();
		assert(replies.length == 1 && task.historyOperations == 0);
		request.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
		assert(request.expected_scope.length, replies[0]);
		request.dry_run = false;
		request.correlation_id = "confirm";
		replies = null;
		return request;
	}

	void assertRefused()
	{
		assert(replies.length == 1);
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.tid == tid && error.correlation_id == "confirm", replies[0]);
		assert(error.message == "Task state changed while preparing undo; try again", replies[0]);
		assert(launchCaptures == 0 && sourceCaptures == 0 && backupAttempts == 0);
		assert(task.historyOperations == 0 && task.nativeUndoState == NativeUndoState.idle);
	}
}

@("OpenCode native undo refuses when an owner attaches during the native record load")
unittest
{
	auto scratch = TestDir("opencode-undo-owner-handoff");
	auto fixture = new OpenCodeUndoHandoffFixture(scratch.path);
	auto request = fixture.previewAndConfirm();
	fixture.heldRecords = new Promise!(OwnedJSONFragment[]);
	fixture.undo(request);
	drainNextTicks();
	assert(fixture.probes == 1 && fixture.replies.length == 0 && fixture.task.historyOperations == 1);
	fixture.owner = new AlwaysBackupTestSession;
	fixture.heldRecords.fulfill(fixture.records);
	drainNextTicks();
	fixture.assertRefused();
}

@("Native undo refuses before launch capture when history loading changes in-place admission")
unittest
{
	import cydo.agent.drivers.codex : makeUnattachedCodexSessionForTest;
	import cydo.protocol : TaskEventEnvelope;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	auto scratch = TestDir("non-git-undo-backup-handoff");
	auto task = TaskData(tid, "local", scratch.path);
	task.agentSessionId = "thread";
	auto profile = NativeHistoryProfile(AgentDriver.codex, scratch.path);
	auto access = HistoryAccess.driverServed(new CodexAgent, profile, task.agentSessionId);
	task.history.reset(Watermark.none());
	foreach (event; [
		`{"type":"item/started","item_type":"user_message","history_boundary":{"anchor":"before:t1","kind":"user"}}`,
		`{"type":"turn/stop","history_boundary":{"anchor":"through:t1","kind":"agent_turn"}}`,
	])
		task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0, JSONFragment(event))).representation), null);

	void delegate(int) confirmedExit;
	auto owner = makeUnattachedCodexSessionForTest!CodexSession(tid, SessionConfig.init, confirmedExit);
	void delegate() completeHistory;
	bool holdHistory;
	int probes, launchCaptures;
	auto service = makeTestTaskMutationService(TaskMutationServiceHost(
		getTask: (int id) => id == tid ? &task : null,
		beginHistoryOperation: (int id) {
			assert(id == tid);
			task.acquireHistoryOperation((int) {});
			return () { task.releaseHistoryOperation((int) {}); };
		},
		sessionForTask: (int) => owner,
		writableSession: (int) => owner,
		nativeSessionState: (int) => owner is null ? NativeSessionState.dead : NativeSessionState.liveReady,
		servedHistoryMode: (int) => ubyte(0),
		admitTaskAction: (int id, TaskAction action) {
			assert(id == tid && action == TaskAction.undo);
			return TaskActionDecision(action, launchTid: tid, sourceProfile: profile, inPlace: owner !is null);
		},
		whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) {
			if (holdHistory)
				completeHistory = ready;
			else
				ready();
		},
		probeLaunchGitMetadata: (int) {
			++probes;
			return resolve(LaunchGitProbes.init);
		},
		captureHistoryOperationLaunch: (int, const ref HistoryAccess,
			ref HistoryOperationLaunchContext, bool, GitMetadataSource) {
			// Non-Git capture does not consult the metadata grant.
			++launchCaptures;
			throw new Exception("Unexpected undo launch capture");
		},
	));

	string[] replies;
	MutationReply reply = (Data data) { replies ~= cast(string) data.toGC(); };
	auto mutation = AgentDriver.codex in TaskMutationService.nativeHistoryMutations;
	auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, anchor: "before:t1", dry_run: true,
		revert_conversation: true, correlation_id: "preview");
	service.undoNativeHistory(MutationReplySocket.forUndo(reply, request), tid, UndoRequest(request), access, mutation);
	assert(replies.length == 1 && task.historyOperations == 0);
	request.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
	assert(request.expected_scope.length, replies[0]);

	holdHistory = true;
	request.dry_run = false;
	request.correlation_id = "confirm";
	replies = null;
	service.undoNativeHistory(MutationReplySocket.forUndo(reply, request), tid, UndoRequest(request), access, mutation);
	assert(completeHistory !is null && probes == 0);
	assert(replies.length == 0 && task.historyOperations == 1);
	owner = null;
	completeHistory();
	assert(replies.length == 1);
	assert(jsonParse!ErrorMessage(replies[0]).message == "Task state changed while preparing undo; try again", replies[0]);
	assert(probes == 0 && launchCaptures == 0 && task.historyOperations == 0);
}
