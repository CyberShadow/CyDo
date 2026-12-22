module cydo.server.session_steering;

import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

import cydo.domain.tasks.model : TaskTable;
import std.meta : AliasSeq;
import std.typecons : Nullable;
import cydo.workflow.tasks.mutations : TaskMutationService;
import std.array : join;
import std.exception : enforce;
import std.logger : errorf;
import std.string : representation;

import ae.net.asockets : onNextTick, socketManager;
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise;

import cydo.agent.contract : Agent, TaskHistoryResolution, TaskHistoryResolutionKind;
import cydo.agent.drivers.claude : ClaudeCodeSession, SendNowOutcome;
import cydo.agent.drivers.codex : CodexSession;
import cydo.agent.drivers.copilot : CopilotSession, CopilotSubagentHistoryRefused;
import cydo.agent.drivers.pi.session : PiSession;
import cydo.agent.session : AgentSession, MessageSource, SessionSubmissionCancelled, SubmissionHistoryCancelled, SubmissionOutcome;
import cydo.domain.task_types.definition : TaskTypeDef, byName;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.domain.tasks.model : TaskData, TurnClaim, TurnPurpose;
import cydo.foundation.system.known_messages : KnownSystemMessageKind, systemMessagePrefix, wrapKnownSystemMessage;
import cydo.server.history_operations_publisher : HistoryOperationsPublisher;
import cydo.server.task_resume : resumeBrowserTask;
import cydo.protocol : CydoMeta, CompactOperation, CompactionMechanism, ContentBlock, DeniedCall, ErrorMessage, ErrorOperation,
	KillScope, RetryCommandInput, TaskDiagnosticSeverity, TaskResourceKind, TaskStatus, TranslatedEvent,
	UserMessageConsumedEvent, WsMessage, WsRequestType;
import cydo.runtime.config : CydoConfig;
import cydo.server.runtime_state : RuntimeState;
import cydo.server.task_list : TaskList;
import cydo.server.task_prompts : TaskPrompts, preparePrompt;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.workflow.sessions.task_runner : TaskAction, TaskActionDecision, TaskRefusal, TaskSessionRunner;

package(cydo):

alias PausedActions = AliasSeq!(TaskAction.send, TaskAction.interrupt,
	TaskAction.stop, TaskAction.resume, TaskAction.fork, TaskAction.undo,
	TaskAction.edit_message, TaskAction.edit_raw_event, TaskAction.unsend, TaskAction.send_now,
	TaskAction.background_tool_call, TaskAction.approve_retry,
	TaskAction.mcp_status, TaskAction.mcp_reconnect, TaskAction.mcp_toggle, TaskAction.disk_cleanup);

Nullable!TaskAction commandAction(string command)
{
	switch (command)
	{
	case WsRequestType.seal_draft:
		return Nullable!TaskAction(TaskAction.send);
	case WsRequestType.interrupt:
		return Nullable!TaskAction(TaskAction.interrupt);
	case WsRequestType.close_stdin:
		return Nullable!TaskAction(TaskAction.stop);
	case WsRequestType.resume, WsRequestType.check_condition_wait:
		return Nullable!TaskAction(TaskAction.resume);
	case WsRequestType.fork_task:
		return Nullable!TaskAction(TaskAction.fork);
	case WsRequestType.undo_task:
		return Nullable!TaskAction(TaskAction.undo);
	case WsRequestType.edit_message:
		return Nullable!TaskAction(TaskAction.edit_message);
	case WsRequestType.edit_raw_event:
		return Nullable!TaskAction(TaskAction.edit_raw_event);
	case WsRequestType.unsend_message:
		return Nullable!TaskAction(TaskAction.unsend);
	case WsRequestType.send_now:
		return Nullable!TaskAction(TaskAction.send_now);
	case WsRequestType.set_draft, WsRequestType.remove_draft_images:
		return Nullable!TaskAction(TaskAction.draft);
	case WsRequestType.set_task_type, WsRequestType.set_entry_point, WsRequestType.set_agent_name, WsRequestType.set_task_overrides, WsRequestType.set_draft_selection:
		return Nullable!TaskAction(TaskAction.configure);
	case WsRequestType.permission_prompt_response, WsRequestType.permission_prompt_cancel_timeout,
		WsRequestType.ask_user_response, WsRequestType.agent_dialog_response, WsRequestType.set_ask_user_draft, WsRequestType.set_permission_draft:
		return Nullable!TaskAction(TaskAction.respond);
	case WsRequestType.approve_retry:
		return Nullable!TaskAction(TaskAction.approve_retry);
	case WsRequestType.set_archived, WsRequestType.set_task_title, WsRequestType.dismiss_attention,
		WsRequestType.delete_task:
		return Nullable!TaskAction(TaskAction.manage);
	case WsRequestType.promote_task:
		return Nullable!TaskAction(TaskAction.promote);
	case WsRequestType.request_disk_cleanup:
		return Nullable!TaskAction(TaskAction.disk_cleanup);
	case WsRequestType.request_mcp_status:
		return Nullable!TaskAction(TaskAction.mcp_status);
	case WsRequestType.mcp_reconnect:
		return Nullable!TaskAction(TaskAction.mcp_reconnect);
	case WsRequestType.mcp_toggle:
		return Nullable!TaskAction(TaskAction.mcp_toggle);
	case WsRequestType.background_tool_call:
		return Nullable!TaskAction(TaskAction.background_tool_call);
	default:
		return Nullable!TaskAction.init;
	}
}

bool requiresCorrelation(string command)
{
	return command == WsRequestType.set_entry_point || command == WsRequestType.set_agent_name
		|| command == WsRequestType.set_task_title || command == WsRequestType.set_task_overrides
		|| command == WsRequestType.set_task_type || command == WsRequestType.set_draft_selection
		|| command == WsRequestType.ask_user_response || command == WsRequestType.permission_prompt_response
		|| command == WsRequestType.send_now || command == WsRequestType.request_disk_usage
		|| command == WsRequestType.request_disk_cleanup;
}

bool hasOptionalWriteResult(string command)
{
	return command == WsRequestType.set_draft || command == WsRequestType.remove_draft_images
		|| command == WsRequestType.set_ask_user_draft || command == WsRequestType.set_permission_draft
		|| command == WsRequestType.resume || command == WsRequestType.request_mcp_status
		|| command == WsRequestType.mcp_reconnect || command == WsRequestType.mcp_toggle;
}

string taskRefusalSubject(string command)
{
	switch (command)
	{
	case WsRequestType.permission_prompt_response, WsRequestType.permission_prompt_cancel_timeout:
		return "Permission denied";
	case WsRequestType.resume, WsRequestType.check_condition_wait:
		return "Failed to resume session";
	case WsRequestType.fork_task:
		return "Fork failed";
	case WsRequestType.undo_task:
		return "Undo failed";
	default:
		return null;
	}
}

string taskRefusalReason(const ref TaskActionDecision decision, string command)
{
	auto refusal = decision.refusal.get;
	return refusal.kind == TaskRefusal.Kind.unsupported
		? "This task does not support " ~ command : refusal.reason;
}

void finishCorrelatedTaskRefusal(Client ws, WsMessage json, const ref TaskActionDecision decision,
	void delegate(Client, WsMessage, string) finishTaskWrite,
	void delegate(int, const ref TaskActionDecision, string) recordUnavailableAgentRefusal)
{
	finishTaskWrite(ws, json, taskRefusalReason(decision, json.type));
	recordUnavailableAgentRefusal(json.tid, decision, json.type);
}

string sealRefusal(const ref TaskData task, bool paused,
	const ref TaskActionDecision decision)
{
	if (paused)
		return "paused";
	if (task.archived || task.archiving)
		return "archived";
	return decision.admitted ? null : taskRefusalReason(decision, WsRequestType.seal_draft);
}

private bool rejectsPausedCommand(string command, Nullable!TaskAction action)
{
	import std.algorithm : canFind;
	if (command == WsRequestType.set_archived || command == WsRequestType.set_task_overrides || command == WsRequestType.compact_task)
		return true;
	return !action.isNull && [PausedActions].canFind(action.get);
}

bool rejectPausedTaskRequest(Client ws, WsMessage json, Nullable!TaskAction action,
	void delegate(Client, WsMessage, string) finishTaskWrite, void delegate(Client, Data) reply)
{
	if (!rejectsPausedCommand(json.type, action))
		return false;
	enum reason = "Task is paused";
	switch (json.type)
	{
		case WsRequestType.unsend_message:
			reply(ws, SessionSteering.unsendError(json.tid, json.correlation_id, reason));
			return true;
		case WsRequestType.undo_task:
			TaskMutationService.rejectUndoTask((Data data) => reply(ws, data), json, reason);
			return true;
		case WsRequestType.resume, WsRequestType.request_mcp_status, WsRequestType.mcp_reconnect, WsRequestType.mcp_toggle:
			if (!json.correlation_id.length)
				goto default;
			goto case;
		case WsRequestType.send_now, WsRequestType.set_task_overrides:
			finishTaskWrite(ws, json, reason);
			return true;
		case WsRequestType.set_ask_user_draft, WsRequestType.set_permission_draft:
			if (json.correlation_id.length)
				goto case WsRequestType.set_task_overrides;
			goto default;
		default:
			reply(ws, Data(toJson(ErrorMessage("error", reason, json.tid)).representation));
			return true;
	}
}

enum PreparedMessageDispatch { message, manualClaudeCompact }

/// The decision runs within the driver's receipt handler and must not re-enter it.
Exception decideInlineReceipt(bool historyChanged, Exception delegate() commit, ref Exception commitFailure)
{
	if (historyChanged)
		return new SubmissionHistoryCancelled("Submission was cancelled because task history changed");
	try
		return commit();
	catch (Exception failure)
	{
		commitFailure = failure;
		throw failure;
	}
}

struct SessionSteeringHost
{
	void delegate(Client, Data) reply;
	RuntimeState runtimeState;
	TaskList taskList;
	TaskPrompts taskPrompts;
	TaskData* delegate(int tid) getTask;
	TaskSessionRunner delegate() taskSessionRunner;
	HistoryEventPipeline delegate() historyPipeline;
	const(TaskTypeDef)[] delegate(string projectPath) taskTypesForProject;
	CydoMeta delegate(KnownSystemMessageKind kind) buildKnownSystemMessageMeta;
	void delegate(Client ws, Data payload) sendTo;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, string body) sendWaitCancellation;
	void delegate(int tid, string subject, string body) appendTaskDiagnostic;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim,
		KnownSystemMessageKind kind, string body, MessageSource source) sendKnownSystemMessage;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim,
		const(ContentBlock)[] content, const(CydoMeta)[] cydoMeta, string nonce, Agent compactAgent,
		PreparedMessageDispatch dispatch, void delegate(TaskData*) acceptedSubmissionMutation,
		MessageSource source) sendPreparedTaskMessage;
	TaskHistoryResolution delegate(int tid) resolveTaskHistory;
	HistoryOperationsPublisher historyOperations;
	void delegate(int tid) activateRunningTurn;
	void delegate(int tid, string subject, string reason) reportUnavailableAgent;
	void delegate(Exception e) failFast;
	bool delegate(int tid) isArchiveTransitioning;
	bool delegate(const TaskData* td) reopensForUser;
	void delegate(int tid, TaskStatus[] expectedFrom, TaskStatus to, TaskNotificationChange) transitionTaskFrom;
	void delegate(int tid) pumpWorkflow;
	bool delegate(ref TaskData task) taskCanStop;
	void delegate(Client ws, WsMessage json, string error, string notice) finishTaskWrite;
	string delegate(ref const TaskData td) taskLaunchRefusal;
}

final class SessionSteering
{
	private SessionSteeringHost host;

	void cancelWaitOnAcceptance(int tid, AgentSession target, TaskData* task)
	{
		auto notice = task.dropPendingWait();
		if (notice is null)
			return;
		host.appendTaskDiagnostic(tid, "Wait cancelled", "A message reached the task before it went to sleep.");
		queueWaitEndedNotice(tid, target, notice);
	}

	void queueWaitEndedNotice(int tid, AgentSession target, string notice)
	{
		auto runner = host.taskSessionRunner();
		auto claim = runner.claimTurn(tid, TurnPurpose.aside);
		void settleNotice(SubmissionOutcome outcome)
		{
			if (outcome.rejection !is null)
				host.appendTaskDiagnostic(tid, "Wait ended, but the notice could not be delivered", notice);
			runner.settleClaim(tid, claim, outcome);
		}
		onNextTick(socketManager, {
			if (!runner.canWrite(tid, target))
			{
				settleNotice(SubmissionOutcome(new SessionSubmissionCancelled("Session closed before the wait notice could be written")));
				return;
			}
			host.sendWaitCancellation(tid, target, claim, notice)
				.then(&settleNotice).except(host.failFast).ignoreResult();
		});
	}

	this(SessionSteeringHost host)
	{
		this.host = host;
	}

	private ref const(CydoConfig) config() => host.runtimeState.config;

	void resumeTask(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		auto correlationId = json.correlation_id;
		auto type = json.type;
		void reply(string reason = null)
		{
			if (correlationId.length)
				host.finishTaskWrite(ws, WsMessage(type: type, tid: tid, correlation_id: correlationId), reason, null);
			else if (reason.length)
				host.sendTo(ws, Data(toJson(ErrorMessage("error", reason, tid)).representation));
		}

		resumeBrowserTask(tid, tid >= 0 ? host.getTask(tid) : null, host.isArchiveTransitioning(tid),
			host.taskLaunchRefusal, host.taskSessionRunner(), host.historyPipeline(), &reply, () => onResumeGranted(tid));
	}

	void onResumeGranted(int tid)
	{
		auto current = host.getTask(tid);
		const reopensChild = host.reopensForUser(current);
		if (current.status != TaskStatus.alive)
			host.transitionTaskFrom(tid, [TaskStatus.pending, TaskStatus.active,
				TaskStatus.waiting, TaskStatus.completed, TaskStatus.failed],
				TaskStatus.alive, TaskNotificationChange.clearAttention);
		if (reopensChild)
			host.getTask(tid).reopenTurnForUser();
		host.pumpWorkflow(tid);
	}

	void closeStdin(WsMessage json, Client ws = Client.init)
	{
		auto tid = json.tid;
		auto task = tid >= 0 ? host.getTask(tid) : null;
		if (task is null)
			return;
		auto runner = host.taskSessionRunner();
		if (task.resource.kind == TaskResourceKind.copilot_subagent)
			runner.endResource(tid).then(() {}, (Exception error) {
				host.sendTo(ws, Data(toJson(ErrorMessage("error", error.msg, tid)).representation));
			}).ignoreResult();
		else
			runner.requestTaskEnd(tid);
	}

	void killTask(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = tid >= 0 ? host.getTask(tid) : null;
		if (td is null)
			return;
		string reason;
		auto runner = host.taskSessionRunner();
		final switch (json.scope_.get)
		{
		case KillScope.task:
			reason = runner.killTask(tid, host.taskCanStop(*host.getTask(tid)));
			break;
		case KillScope.subtree:
			reason = runner.killTaskTree(tid,
				(int member) => member != tid || host.taskCanStop(*host.getTask(tid))).join("\n");
			break;
		}
		if (reason)
			host.reply(ws, Data(toJson(ErrorMessage("error", reason, tid)).representation));
	}

	static Data unsendError(int tid, string correlationId, string reason)
	{
		auto operation = correlationId.length ? ErrorOperation.unsend_message : ErrorOperation.none;
		return Data(toJson(ErrorMessage("error", reason, tid,
			operation, correlationId)).representation);
	}

	/// Withdraw a user message the agent has queued but not yet consumed.
	/// On success every client drops the message (a "cancelled" queue
	/// confirmation); the requesting client returns its text to the composer.
	void unsendMessage(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = host.getTask(tid);
		if (td is null)
			return;
		auto nonce = json.correlation_id;
		void refuse(string message)
		{
			host.sendTo(ws, unsendError(tid, nonce, message));
		}
		auto claude = cast(ClaudeCodeSession) host.taskSessionRunner().writableSession(tid);
		if (claude is null)
			return host.reply(ws, unsendError(tid, nonce, "Only messages queued in a running Claude session can be un-sent"));
		auto uuid = td.unconsumedBrowserNativeSubmission(nonce);
		if (uuid.length == 0)
			return host.reply(ws, unsendError(tid, nonce, "The message was already delivered"));
		auto generation = td.history.generation;
		claude.withdrawQueuedMessage(uuid).then((bool withdrawn) {
			import std.datetime : Clock;
			import ae.utils.time.types : AbsTime;

			auto current = host.getTask(tid);
			// A reload can reuse the UUID before the withdrawal settles.
			if (current is null || current.history.generation != generation)
				return;
			if (!withdrawn)
				return refuse("The message was already delivered");
			if (current.nativeSubmission(uuid).found)
				current.withdrawNativeSubmission(uuid, generation);
			auto translated = toJson(UserMessageConsumedEvent(uuid: uuid,
				consumed_as: "cancelled", correlation_id: nonce));
			host.historyPipeline().appendAndBroadcastTaskEvent(tid,
				TranslatedEvent(translated, null, AbsTime(Clock.currStdTime)));
		}, (Exception e) {
			// Errors from a previous lineage cannot settle the current attempt.
			if (auto current = host.getTask(tid))
				if (current.history.generation == generation)
					refuse("Un-send failed: " ~ e.msg);
		}).ignoreResult();
	}

	void sendQueuedNow(Client ws, WsMessage json)
	{
		enforce(json.item_id.length, "send_now requires item_id");

		auto claude = cast(ClaudeCodeSession) host.taskSessionRunner().writableSession(json.tid);
		if (claude is null)
			return host.finishTaskWrite(ws, json, "Only messages queued in a running Claude session can be sent now", null);

		enum deliveredNotice = "The message is already being delivered.";
		auto uuid = host.getTask(json.tid).unconsumedBrowserNativeSubmission(json.item_id);
		if (!uuid.length)
			return host.finishTaskWrite(ws, json, null, deliveredNotice);

		const tid = json.tid;
		auto correlationId = json.correlation_id;
		claude.sendQueuedNow(uuid).then((SendNowOutcome outcome) {
			host.finishTaskWrite(ws, WsMessage(tid: tid, correlation_id: correlationId),
				null, outcome == SendNowOutcome.nothing_waiting ? deliveredNotice : null);
		}, (Exception e) {
			host.finishTaskWrite(ws, WsMessage(tid: tid, correlation_id: correlationId),
				"Send now failed: " ~ e.msg, null);
		}).ignoreResult();
	}

	/// A person overrules the auto mode classifier's denial of a tool call:
	/// tell the agent it may retry exactly that call. `content` holds the
	/// call (`{"tool_name":…,"input":…}`).
	void approveRetry(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		if (tid < 0)
			return;
		auto td = host.getTask(tid);
		if (td is null)
			return;
		auto call = jsonParse!DeniedCall(json.content.json);
		auto command = jsonParse!RetryCommandInput(call.input.json).command;
		auto text = host.taskPrompts.readPromptFile("prompts/approve_and_retry.md", td.projectPath, [
			"tool_name": call.tool_name,
			"noun": command.length > 0 ? "command" : "call",
			"quoted": command.length > 0 ? toJson(command) : call.input.json.idup,
		]);
		// The person's decision, worded by CyDo.
		auto target = host.taskSessionRunner().writableSession(tid);
		if (target is null)
			return;
		auto claim = host.taskSessionRunner().claimTurn(tid, TurnPurpose.mainWork);
		host.sendKnownSystemMessage(tid, target, claim, KnownSystemMessageKind.approveRetry, text,
			MessageSource.user).then((SubmissionOutcome outcome) {
			scope(success) host.taskSessionRunner().settleClaim(tid, claim, outcome);
			auto e = outcome.rejection;
			if (e is null || outcome.cancelled || cast(SubmissionHistoryCancelled) e)
				return;
			host.sendTo(ws,
				Data(toJson(ErrorMessage("error", e.msg, tid)).representation));
		}).except(host.failFast).ignoreResult();
	}

	void compactTask(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		void refuse(string reason)
		{
			host.reply(ws, Data(toJson(ErrorMessage("error", reason, tid)).representation));
		}
		auto refuseAsync = (string reason) {
			host.sendTo(ws, Data(toJson(ErrorMessage("error", reason, tid)).representation));
		};
		if (host.getTask(tid) is null)
			return refuse("Task is no longer available");
		auto target = host.taskSessionRunner().sessionForTask(tid);
		if (auto copilot = cast(CopilotSession) target)
			if (copilot.subagentHistoryBusy)
				return refuse(CopilotSubagentHistoryRefused.reason);
		auto binding = host.taskSessionRunner().liveHistoryBinding(tid, target);
		// Compact resolves only the live session's history. A startup or stopped
		// task can still have history resolved through its configured agent.
		auto resolution = binding is null ? TaskHistoryResolution.noSession() : host.resolveTaskHistory(tid);
		auto operation = host.historyOperations.forResolution(tid, resolution).compact;
		if (!operation.ready)
		{
			if (resolution.kind == TaskHistoryResolutionKind.access
				&& operation == CompactOperation.init)
				return refuse("This agent can't compact its context");
			return refuse("Context can only be compacted while the agent is running and idle");
		}
		if (json.instructions.length > 0 && !operation.instructions)
			return refuse("This agent can't compact with focus instructions");

		auto claim = host.taskSessionRunner().claimTurn(tid, TurnPurpose.aside);
		if (auto claude = cast(ClaudeCodeSession) target)
		{
			assert(operation.mechanism == CompactionMechanism.claude_command);
			binding.manualClaudeCompaction = true;
			auto text = ClaudeCodeSession.compactCommand(json.instructions);
			host.sendPreparedTaskMessage(tid, claude, claim, [ContentBlock("text", text)],
				null, null, binding.agent, PreparedMessageDispatch.manualClaudeCompact,
				(TaskData*) { host.activateRunningTurn(tid); }, MessageSource.user)
				.then((SubmissionOutcome outcome) {
					host.taskSessionRunner().settleClaim(tid, claim, outcome);
					if (outcome.rejection !is null)
					{
						if (auto current = host.taskSessionRunner().liveHistoryBinding(tid, claude))
							current.manualClaudeCompaction = false;
						host.historyOperations.schedule(tid);
						refuseAsync(outcome.rejection.msg);
					}
				}).except(host.failFast).ignoreResult();
		}
		else if (auto pi = cast(PiSession) target)
		{
			assert(operation.mechanism == CompactionMechanism.pi_native);
			acceptNativeCompaction(tid, pi, claim, pi.compact(json.instructions), refuseAsync);
		}
		else if (auto copilot = cast(CopilotSession) target)
		{
			assert(operation.mechanism == CompactionMechanism.copilot_native);
			acceptNativeCompaction(tid, copilot, claim, copilot.compact(json.instructions), refuseAsync);
		}
		else
		{
			auto codex = cast(CodexSession) target;
			assert(codex !is null && operation.mechanism == CompactionMechanism.codex_native);
			startCodexCompaction(tid, codex, claim, refuseAsync);
		}
	}

	void startCodexCompaction(int tid, CodexSession codex, TurnClaim claim,
		void delegate(string) refuse)
	{
		acceptNativeCompaction(tid, codex, claim, codex.compactThread(), refuse);
	}

	private void acceptNativeCompaction(int tid, AgentSession session, TurnClaim claim,
		Promise!void acceptance, void delegate(string) refuse)
	{
		acceptance.then(() {
			// The output barrier keeps exit and unmapping behind acceptance.
			assert(host.taskSessionRunner().sessionForTask(tid) is session, "Compact acceptance lost its mapped session");
			host.getTask(tid).acceptTurn(claim);
			if (!host.taskSessionRunner().sessionEnding(tid))
				host.activateRunningTurn(tid);
			host.taskList.catalogChanged(tid);
		}, (Exception error) {
			host.taskSessionRunner().settleClaim(tid, claim, SubmissionOutcome(error));
			refuse(error.msg);
		}).except(host.failFast).ignoreResult();
	}

	string buildPostCompactionReminder(string taskType, string systemPrompt)
	{
		auto body = "[CYDO TASK MODE REMINDER]\n\n"
			~ "This is CyDo task metadata, not project or user content.\n\n"
			~ "Active task mode: " ~ taskType
			~ "\n\n[TASK DESCRIPTION]\n" ~ systemPrompt
			~ "\n[END TASK DESCRIPTION]\n\n"
			~ "Use this as the active CyDo task mode metadata for interpreting what kind of work to do next.\n\n";
		return wrapKnownSystemMessage(config.system_keyword,
			KnownSystemMessageKind.postCompactionTaskModeReminder, body);
	}

	void submissionAccepted(int tid)
	{
		if (host.getTask(tid).compactionReminder.sendable)
			onNextTick(socketManager, {
				auto td = host.getTask(tid);
				if (td !is null && td.compactionReminder.sendable)
					maybeSendCompactionReminderSteering(tid);
			});
	}

	/// Send post-compaction reminder as an in-flight steering message when possible.
	/// Returns true if reminder was queued to the agent.
	bool maybeSendCompactionReminderSteering(int tid)
	{
		auto td = host.getTask(tid);
		if (td is null)
			return false;
		if (td.compactionReminder.owed && !td.compactionReminder.sendable)
			return false;

		auto runner = host.taskSessionRunner();
		auto target = runner.sessionForTask(tid);
		auto codex = cast(CodexSession) target;
		auto pi = cast(PiSession) target;
		auto copilot = cast(CopilotSession) target;
		auto binding = runner.liveHistoryBinding(tid, target);
		const manual = (binding !is null && binding.manualClaudeCompaction)
			|| (codex !is null && codex.manualCompactionInProgress)
			|| (pi !is null && pi.manualCompactionInProgress)
			|| (copilot !is null && copilot.manualCompactionInProgress);
		Agent compactAgent;
		if (manual)
		{
			assert(binding !is null);
			compactAgent = binding.agent;
			if (compactAgent.supportsDeveloperPrompt)
				return false;
		}

		string systemPrompt;
		SubmissionOutcome preparation;
		try
			preparation = preparePrompt({
				auto typeDef = host.taskTypesForProject(td.projectPath).byName(td.taskType);
				if (compactAgent is null)
					systemPrompt = host.taskPrompts.taskSystemPromptForMessage(td, typeDef, td.overrides.system_prompt_template);
				else
					systemPrompt = host.taskPrompts.renderTaskRolePrompt(td, typeDef, td.overrides.system_prompt_template, live: binding);
			});
		catch (Exception e)
		{
			errorf("Failed to prepare prompt for task %d: %s", tid, e.toString());
			preparation = SubmissionOutcome(e);
		}
		if (preparation.rejection !is null)
		{
			auto reason = preparation.rejection.msg;
			// Publish after the compaction event reaches history and clients.
			onNextTick(socketManager, {
				host.historyPipeline().appendTaskDiagnostic(tid,
					"Failed to deliver post-compaction reminder", reason, TaskDiagnosticSeverity.warning);
				host.taskList.catalogChanged(tid);
			});
			return false;
		}
		if (systemPrompt.length == 0)
			return false;

		td.compactionReminder.compacted();
		if (manual || !runner.taskAlive(tid) || !runner.canWrite(tid, target))
			return false;

		import std.uuid : randomUUID;

		auto nonce = randomUUID().toString();
		auto claim = runner.claimTurn(tid, TurnPurpose.aside);
		td.compactionReminder.submitted(nonce, claim);
		auto reminder = buildPostCompactionReminder(td.taskType, systemPrompt);
		auto reminderMeta = host.buildKnownSystemMessageMeta(
			KnownSystemMessageKind.postCompactionTaskModeReminder);
		auto submission = host.sendPreparedTaskMessage(tid, target, claim, [ContentBlock("text", reminder)],
			[reminderMeta], nonce, null, PreparedMessageDispatch.message, null, MessageSource.harness);
		submission.then((SubmissionOutcome outcome) {
				scope(success) host.taskSessionRunner().settleClaim(tid, claim, outcome);
				auto e = outcome.rejection;
				if (e is null)
					return;
				auto rejected = host.getTask(tid);
				assert(rejected !is null,
					"Compaction reminder task disappeared during submission");
				if (!rejected.compactionReminder.failed(nonce, outcome.cancelled))
					return;
				if (!outcome.cancelled)
				{
					host.reportUnavailableAgent(tid, "Failed to deliver post-compaction reminder", e.msg);
					host.taskList.catalogChanged(tid);
				}
			}).except(host.failFast).ignoreResult();
		return true;
	}
}

bool isCompactionReminderTriggerEvent(P)(const ref P probe)
{
	import std.algorithm : canFind;

	return probe.type == "session/compacted"
		|| (probe.type == "session/status" && probe.status.canFind("Compacting context"));
}

bool isCompactionReminderTriggerRaw(string raw)
{
	@JSONPartial static struct Item { string type; }
	@JSONPartial static struct Params { Item item; }
	@JSONPartial static struct RpcProbe { string method; Params params; }

	if (raw is null)
		return false;
	try
	{
		auto probe = jsonParse!RpcProbe(raw);
		return probe.method == "item/started" && probe.params.item.type == "contextCompaction";
	}
	catch (Exception)
		return false;
}

@("compaction triggers use the translated event type and status")
unittest
{
	import cydo.foundation.json : JSONOptional;

	@JSONPartial static struct Probe
	{
		string type;
		@JSONOptional string item_type, status;
	}

	bool triggers(string event)
	{
		auto probe = jsonParse!Probe(event);
		return isCompactionReminderTriggerEvent(probe);
	}

	enum tool = `{"item_type":"tool_use","type":"item/started","input":`;
	assert(!triggers(tool ~ `{"type":"session/compacted"}}`));
	assert(!triggers(
		`{"item_type":"tool_use","status":"Compacting context","input":{"type":"session/status"},"type":"item/started"}`));
	assert(!triggers(`{"status":"Ready","input":{"status":"Compacting context"},"type":"session/status"}`));
	assert(triggers(`{"input":{"type":"item/started"},"type":"session\/compacted"}`));
	assert(triggers(`{"status":"Compacting context","type":"session\/status"}`));
}

@("raw compaction triggers require the exact notification method and item type")
unittest
{
	assert(isCompactionReminderTriggerRaw(
		`{"method":"item/started","params":{"item":{"type":"contextCompaction","id":"01a24512-06b9-7391-9af3-f4e3cbe00cad","startedAtMs":1796455139001,"completedAtMs":null},"threadId":"01a24512-0568-7041-bcb5-dfae97e00f7d","turnId":"01a24512-06b2-7453-a457-14cf5b60f71d","startedAtMs":1796455139001},"emittedAtMs":1796455139001}`));
	assert(!isCompactionReminderTriggerRaw(
		`{"method":"item/started","params":{"item":{"type":"commandExecution","input":{"type":"contextCompaction"}}}}`));
	assert(!isCompactionReminderTriggerRaw(
		`{"method":"item/completed","params":{"item":{"type":"contextCompaction","input":{"method":"item/started"}}}}`));
	assert(!isCompactionReminderTriggerRaw(
		`{"method":"item/started","params":{"item":{"type":"contextCompaction"}}`));
}

version (unittest)
{
	import cydo.foundation.json : JSONFragment, JSONOptional;

	import cydo.foundation.client : TestClient;
	import cydo.server.runtime_state : RuntimeStateHost;
	import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner, TaskSessionRunnerHost;
}

@("un-send ignores unknown tasks and refuses tasks without a writable Claude session")
unittest
{
	TaskTable tasks;
	tasks[1] = TaskData(1, "main", "/workspace/project");
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(getTask: tid => tid in tasks));
	bool taskFound;
	auto steering = new SessionSteering(SessionSteeringHost(
		reply: (ws, payload) => (cast(TestClient) ws).sendForTest(payload),
		getTask: (tid) {
			auto task = tid in tasks;
			taskFound = task !is null;
			return task;
		},
		taskSessionRunner: () {
			assert(taskFound, "Un-send inspected the session for a missing task");
			return runner;
		},
	));
	auto socket = new TestClient;
	scope (exit) socket.disconnect();

	steering.unsendMessage(socket, WsMessage(type: WsRequestType.unsend_message, tid: 2));
	assert(socket.sent.length == 0);

	steering.unsendMessage(socket, WsMessage(type: WsRequestType.unsend_message, tid: 1, correlation_id: "queued"));
	assert(socket.sent.length == 1);
	auto error = jsonParse!ErrorMessage(socket.sent[0]);
	assert(error.type == "error" && error.tid == 1);
	assert(error.message == "Only messages queued in a running Claude session can be un-sent");
	assert(error.operation == ErrorOperation.unsend_message && error.correlation_id == "queued");
}

@("approve-retry ignores unavailable tasks and leaves a task without a writable session idle")
unittest
{
	import std.file : write;
	import std.path : buildPath;

	import cydo.foundation.testing : TestDir;
	import cydo.server.task_prompts : TaskPromptsHost;

	auto scratch = TestDir("cydo-steering-approve-retry");
	write(buildPath(scratch.sub("prompts"), "approve_and_retry.md"), "Retry {{noun}} {{quoted}}.");
	auto root = scratch.path;
	TaskTable tasks;
	tasks[1] = TaskData(1, "main", root);
	size_t promptLookups;
	auto prompts = new TaskPrompts(TaskPromptsHost(projectRepo: path => ProjectRepoResolution(path, false), promptSearchPath: (string projectPath) {
		assert(projectPath == root);
		++promptLookups;
		return [root];
	}));
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: tid => tid in tasks,
		catalogChanged: (int) { assert(false, "Approve-retry claimed a turn"); },
	));
	auto steering = new SessionSteering(SessionSteeringHost(
		reply: (ws, payload) => (cast(TestClient) ws).sendForTest(payload),
		getTask: (tid) {
			assert(tid >= 0, "Approve-retry looked up a negative task id");
			return tid in tasks;
		},
		taskPrompts: prompts,
		taskSessionRunner: () => runner,
		sendKnownSystemMessage: delegate Promise!SubmissionOutcome(int, AgentSession,
			TurnClaim, KnownSystemMessageKind, string, MessageSource) {
			assert(false, "Approve-retry sent to a task without a writable session");
		},
	));
	auto socket = new TestClient;
	scope (exit) socket.disconnect();

	foreach (tid; [-1, 2])
	{
		steering.approveRetry(socket, WsMessage(type: WsRequestType.approve_retry, tid: tid,
			content: JSONFragment("not JSON")));
		assert(promptLookups == 0 && socket.sent.length == 0);
	}

	assert(tasks[1].turns.quiescent);
	steering.approveRetry(socket, WsMessage(type: WsRequestType.approve_retry, tid: 1,
		content: JSONFragment(`{"tool_name":"Bash","input":{"command":"pwd"}}`)));
	assert(promptLookups == 1);
	assert(tasks[1].turns.quiescent && socket.sent.length == 0);
}

@("compaction reminders leave unknown and in-flight tasks alone")
unittest
{
	import std.traits : Parameters;

	import cydo.domain.tasks.model : withTestProcessQueue;
	import cydo.workflow.sessions.task_runner : YieldGateTestSession;

	TaskTable tasks;
	tasks[1] = TaskData(1, "main", "/workspace/project");
	tasks[1].compactionReminder.compacted();
	tasks[1].compactionReminder.submitted("reminder", new TurnClaim);
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(getTask: tid => tid in tasks));
	withTestProcessQueue(&tasks[1]);
	runner.mapTestSession(1, new YieldGateTestSession);
	assert(runner.taskAlive(1) && !runner.sessionEnding(1));
	alias SendPrepared = typeof(SessionSteeringHost.init.sendPreparedTaskMessage);
	bool taskFound;
	auto steering = new SessionSteering(SessionSteeringHost(
		reply: (ws, payload) => (cast(TestClient) ws).sendForTest(payload),
		getTask: (tid) {
			auto task = tid in tasks;
			taskFound = task !is null;
			return task;
		},
		taskSessionRunner: () {
			assert(taskFound, "Reminder inspected the session for a missing task");
			return runner;
		},
		taskTypesForProject: delegate const(TaskTypeDef)[](string) {
			assert(false, "Skipped reminder started prompt preparation");
		},
		buildKnownSystemMessageMeta: delegate CydoMeta(KnownSystemMessageKind) {
			assert(false, "Skipped reminder built system message metadata");
		},
		sendPreparedTaskMessage: delegate Promise!SubmissionOutcome(Parameters!SendPrepared) {
			assert(false, "Skipped reminder submitted a message");
		},
	));

	foreach (tid; [3, 1])
	{
		assert(!steering.maybeSendCompactionReminderSteering(tid));
		assert(tasks[1].compactionReminder.outstanding == "reminder");
	}
}

@("manual compaction refuses an unknown task")
unittest
{
	TaskTable tasks;
	auto steering = new SessionSteering(SessionSteeringHost(
		reply: (ws, payload) => (cast(TestClient) ws).sendForTest(payload),
		getTask: tid => tid in tasks,
		taskSessionRunner: delegate TaskSessionRunner() {
			assert(false, "Manual compaction inspected the session for a missing task");
		},
	));
	auto socket = new TestClient;
	scope (exit) socket.disconnect();

	steering.compactTask(socket, WsMessage(type: WsRequestType.compact_task, tid: 1));
	assert(socket.sent.length == 1);
	auto error = jsonParse!ErrorMessage(socket.sent[0]);
	assert(error.type == "error" && error.tid == 1);
	assert(error.message == "Task is no longer available");
}
