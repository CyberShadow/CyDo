module cydo.server.app_agy_undo_test;

version (linux):
version (unittest):

import std.algorithm : canFind;
import std.algorithm.mutation : move;
import std.format : format;
import std.string : representation;

import ae.sys.data : Data;
import ae.utils.promise : Promise, resolve;

import cydo.agent.contract : HistoryAccess, TaskHistoryResolution;
import cydo.agent.drivers.agy : AgyLifecycleFixture, AgySession, feedAgyRouteUpdate;
import cydo.agent.resolver : testTaskAgent;
import cydo.agent.session : AgentSession, EndMode;
import cydo.domain.tasks.model : ProcessState, TaskData, TaskProcessQueue, Watermark;
import cydo.foundation.json : JSONFragment, jsonParse, toJson;
import cydo.foundation.testing : drainNextTicks, TestDir;
import cydo.protocol : ContentBlock, ErrorMessage, TaskCreatedMessage, TaskEventEnvelope,
	TaskReloadReason, TaskStatus, UndoPreviewMessage, UndoResultMessage, WsMessage, WsRequestType;
import cydo.runtime.config : AgentDriver;
import cydo.server.app : App;
import cydo.server.app_test_support : makeResourceTestApp;
import cydo.server.history_lineage : rebindUndoneSession;
import cydo.domain.tasks.history_operations : NativeSessionState;
import cydo.workflow.sessions.task_runner : HistoryOperationLaunchContext, makeTestTaskSessionRunner, TaskSessionLaunch, TaskSessionRunner,
	TaskSessionRunnerHost;
import cydo.workflow.tasks.mutations : makeTestTaskMutationService, TaskMutationService, TaskMutationServiceHost;

private final class Fixture
{
	enum oldSid = "original";
	enum newSid = "shortened";
	enum anchor = "before:step-1";
	App app;
	AgyLifecycleFixture acp;
	TaskSessionRunner runner;
	TaskMutationService service;
	TaskProcessQueue queue;
	AgentSession mapped;
	int tid;
	int resumes;
	int backup;
	string[] replies;
	string[] reloads;
	bool checkedRollback;
	Promise!ProcessState stopped;

	this(string path, NativeSessionState state = NativeSessionState.dead)
	{
		app = makeResourceTestApp(path);
		acp = new AgyLifecycleFixture(path);
		acp.launch.nativeHistoryProfile.driver = AgentDriver.agy;
		auto profile = acp.launch.nativeHistoryProfile;
		tid = app.persistence.createTask("local", path, "agy");
		app.tasks[tid] = TaskData(tid, "local", path);
		app.tasks[tid].agentName = "agy";
		app.tasks[tid].agentSessionId = oldSid;
		app.tasks[tid].status = TaskStatus.completed;
		app.persistence.setAgentSessionId(tid, oldSid);
		app.tasks[tid].history.reset(Watermark.none());

		queue = new TaskProcessQueue((ProcessState goal) {
			if (goal == ProcessState.Alive || mapped is null)
				return resolve(goal);
			stopped = new Promise!ProcessState;
			mapped.end(EndMode.cancelTurn);
			return stopped;
		}, state == NativeSessionState.dead ? ProcessState.Dead : ProcessState.Alive);
		app.tasks[tid].installProcessQueue(queue);
		runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: &app.lookupTask,
			snapshotTaskIds: () => app.tasks.keys,
		));

		service = makeTestTaskMutationService(TaskMutationServiceHost(
			getTask: &app.lookupTask,
			putTask: (int id, TaskData task) { app.tasks[id] = move(task); },
			persistence: () => &app.persistence,
			deleteTask: &deleteTask,
			historySourceAgent: (const TaskData*) => testTaskAgent("agy", acp.agent),
			resolveTaskHistory: (int id) => TaskHistoryResolution.access(
				HistoryAccess.driverServed(acp.agent, profile, app.tasks[id].agentSessionId)),
			whenHistoryLoaded: (int, void delegate() ready, void delegate(string)) { ready(); },
			nativeSessionState: (int) => mapped is null ? NativeSessionState.dead
				: (cast(AgySession) mapped).nativeHistoryIdle ? NativeSessionState.liveReady : NativeSessionState.liveBusy,
			servedHistoryMode: (int) => ubyte(0),
			sessionForTask: (int) => mapped,
			writableSession: (int) => mapped,
			holdTaskDead: (int id, Promise!void delegate() granted, EndMode mode) {
				assert(id == tid && mode == EndMode.cancelTurn);
				return runner.requestDead(id, granted, mode);
			},
			wakeSession: (int id, Promise!void delegate(AgentSession) write) {
				assert(id == tid);
				++resumes;
				return queue.requestAlive(() => resolve());
			},
			prepareHistoryOperationLaunch: (int, HistoryOperationLaunchContext destination) {
				TaskSessionLaunch launch;
				launch.processLaunch = acp.launch;
				assert(launch.processLaunch.nativeHistoryProfile == destination.history.profile);
				return launch;
			},
			makeProcessQueueSF: (int) => delegate (ProcessState goal) => resolve(goal),
			setTitle: &app.persistence.setTitle,
			setRelationType: &app.persistence.setRelationType,
			rebindUndoneSession: (int id, int child, string oldId, string newId, ref bool committed) {
				scope (failure)
					if (!committed && app.lookupTask(id) !is null)
					{
						assert(savedIds() == [id: oldSid, child: ""]);
						assert(app.tasks[id].agentSessionId == oldSid && app.tasks[child].agentSessionId == "");
						checkedRollback = true;
					}
				rebindUndoneSession(app, id, child, oldId, newId, committed);
			},
			emitTaskReload: (int id, TaskReloadReason reason, string cut) {
				assert(id == tid && reason == TaskReloadReason.undo);
				reloads ~= cut;
			},
			broadcastTaskCreated: (TaskCreatedMessage message) {
				assert(message.parent_tid == tid && message.relation_type == "undo-backup");
				backup = message.tid;
			},
		));

		if (state == NativeSessionState.dead)
		{
			append(`{"type":"item/started","item_type":"user_message","text":"first"}`);
			append(`{"type":"item/started","item_type":"user_message","uuid":"before:step-1","history_boundary":{"anchor":"before:step-1","kind":"user"}}`);
		}
		else
		{
			acp.start();
			drainNextTicks();
			acp.reply(`{"sessionId":"original"}`);
			mapped = acp.session;
			mapped.onOutput = event => append(event.translated);
			mapped.onExit = (int) {
				mapped = null;
				if (stopped !is null)
					stopped.fulfill(ProcessState.Dead);
			};
			prompt("first");
			assistant("step-1");
			acp.reply(`{"stopReason":"end_turn"}`);
			prompt("undo this");
			if (state == NativeSessionState.liveReady)
				acp.reply(`{"stopReason":"end_turn"}`);
		}
	}

	void append(string event)
	{
		app.tasks[tid].history.appendLive(Data(toJson(TaskEventEnvelope(tid, 0,
			JSONFragment(event))).representation), null);
	}

	void prompt(string message)
	{
		mapped.sendMessage([ContentBlock("text", message)], message).ignoreResult();
		drainNextTicks();
	}

	void assistant(string step)
	{
		feedAgyRouteUpdate(acp, oldSid, format(
			`{"sessionUpdate":"agent_message_chunk","messageId":"%s","content":{"type":"text","text":"reply"}}`, step));
		drainNextTicks();
	}

	void deleteTask(int id)
	{
		if (auto process = app.tasks[id].processQueue)
			process.markTaskDeleted();
		app.persistence.deleteTask(id);
		app.tasks.remove(id);
	}

	string[int] savedIds()
	{
		string[int] ids;
		foreach (row; app.persistence.loadTasks())
			ids[row.tid] = row.agentSessionId;
		return ids;
	}

	void undo(WsMessage request)
	{
		replies = null;
		service.handleUndoTaskMsg((Data frame) { replies ~= cast(string) frame.toGC(); }, request);
		drainNextTicks();
	}

	WsMessage preview()
	{
		auto request = WsMessage(type: WsRequestType.undo_task, tid: tid, dry_run: true,
			revert_conversation: true, anchor: anchor, correlation_id: "agy-undo");
		undo(request);
		assert(replies.length == 1 && jsonParse!UndoPreviewMessage(replies[0]).type == "undo_preview",
			toJson(replies));
		request.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
		request.dry_run = false;
		return request;
	}

	void beginFork()
	{
		auto request = preview();
		assert(request.expected_scope.length);
		const live = mapped !is null;
		const busy = live && !(cast(AgySession) mapped).nativeHistoryIdle;
		undo(request);
		if (live)
		{
			assert(acp.forkConn is null);
			if (busy)
			{
				assert(acp.methods[$ - 1] == "session/cancel");
				acp.reply(`{"stopReason":"cancelled"}`);
			}
			assert(acp.methods[$ - 1] == "session/close");
			acp.reply();
			drainNextTicks();
		}
		assert(acp.spawns.length == (live ? 2 : 1));
		assert(acp.methods(acp.forkConn) == ["session/fork"]);
		auto params = acp.forkConn.sent[0];
		assert(params.canFind(`"sessionId":"original"`) && params.canFind(`"messageId":"step-1"`), params);
		assert(replies.length == 0 && resumes == 0 && reloads.length == 0);
		assert(app.tasks[tid].agentSessionId == oldSid && savedIds().length == 2);
	}

	void finishFork(bool fail = false)
	{
		const spawns = acp.spawns.length;
		acp.reply(fail ? `{"code":-32602,"message":"cut rejected"}` : `{"sessionId":"shortened"}`,
			acp.forkConn, error: fail);
		drainNextTicks();
		assert(acp.spawns.length == spawns && acp.methods(acp.forkConn) == ["session/fork"]);
		assert(!queue.deadPending && replies.length == 1, toJson(replies));
		acp.assertWritesComplete();
	}

	void assertSuccess(int expectedResumes)
	{
		assert(jsonParse!UndoResultMessage(replies[0]).type == "undo_result", replies[0]);
		assert(reloads == [anchor] && resumes == expectedResumes);
		assert(backup != 0 && app.tasks[backup].parentTid == tid);
		assert(app.tasks[backup].title == "(pre-undo)");
		assert(app.tasks[tid].agentSessionId == newSid && app.tasks[backup].agentSessionId == oldSid);
		assert(savedIds() == [tid: newSid, backup: oldSid]);
	}

	void assertFailure(string message)
	{
		auto error = jsonParse!ErrorMessage(replies[0]);
		assert(error.type == "error" && error.correlation_id == "agy-undo" && error.message.canFind(message),
			replies[0]);
		assert(resumes == 0);
	}
}

@("Antigravity undo rebinds stopped, live-idle and live-busy tasks with one cut fork")
unittest
{
	foreach (state; [NativeSessionState.dead, NativeSessionState.liveReady, NativeSessionState.liveBusy])
	{
		auto dir = TestDir("agy-undo-rebind");
		auto f = new Fixture(dir.path, state);
		f.beginFork();
		f.finishFork();
		f.assertSuccess(state == NativeSessionState.dead ? 0 : 1);
	}
}

@("Antigravity undo cleans up a failed cut and reloads a stopped live source without its anchor")
unittest
{
	auto dir = TestDir("agy-undo-rejected");
	auto f = new Fixture(dir.path, NativeSessionState.liveBusy);
	f.beginFork();
	f.finishFork(fail: true);
	f.assertFailure("cut rejected");
	assert(f.reloads == [cast(string) null] && f.mapped is null);
	assert(f.app.tasks.length == 1 && f.app.tasks[f.tid].agentSessionId == f.oldSid);
	assert(f.savedIds() == [f.tid: f.oldSid]);
}

@("Antigravity undo rolls back the child assignment when SQLite rejects the source assignment")
unittest
{
	auto dir = TestDir("agy-undo-rollback");
	auto f = new Fixture(dir.path);
	f.beginFork();
	f.app.persistence.db.db.exec(format(
		"CREATE TRIGGER reject_source BEFORE UPDATE OF agent_session_id ON tasks WHEN NEW.tid = %s "
		~ "BEGIN SELECT RAISE(ABORT, 'source assignment rejected'); END", f.tid));
	f.finishFork();
	f.assertFailure("source assignment rejected");
	assert(f.checkedRollback && f.reloads == [cast(string) null]);
	assert(f.app.tasks.length == 1 && f.savedIds() == [f.tid: f.oldSid]);
}

@("Antigravity undo preserves both committed session owners after a publication exception")
unittest
{
	auto dir = TestDir("agy-undo-post-commit");
	auto f = new Fixture(dir.path, NativeSessionState.liveReady);
	f.beginFork();
	import cydo.protocol : TaskCatalogRow, TaskDetails;
	import cydo.web.catalog_store : TaskLaunchAvailability;
	import cydo.web.catalog_publisher : CatalogAvailability, CatalogPublisher, CatalogPublisherHost;

	bool publicationAttempted;
	auto catalog = new CatalogPublisher(CatalogPublisherHost(
		getTask: &f.app.lookupTask,
		row: (ref TaskData task, const TaskLaunchAvailability) =>
			TaskCatalogRow(tid: task.tid, agent_session_id: task.agentSessionId, status: task.status),
		batchAvailability: (size_t) => cast(CatalogAvailability)
			((ref const TaskData) => TaskLaunchAvailability.init),
		dependents: (int changed) {
			if (!publicationAttempted)
			{
				publicationAttempted = true;
				assert(changed != f.tid);
				assert(f.savedIds() == [f.tid: f.newSid, changed: f.oldSid]);
				assert(f.app.tasks[f.tid].agentSessionId == f.newSid);
				assert(f.app.tasks[changed].agentSessionId == f.oldSid);
				throw new Exception("injected post-commit publication failure");
			}
			return cast(int[]) null;
		},
		childCountOf: (int) => size_t(0),
		details: (ref TaskData, TaskLaunchAvailability) => TaskDetails.init,
		draftImagesSeq: () => 0L,
		visibleTids: () => [f.tid],
		hub: f.app.clientHub,
	));
	catalog.seed("agy-undo-test");
	f.app.tasks.bindObserver(catalog);
	f.app.taskList.publisher = catalog;
	f.finishFork();
	assert(publicationAttempted);
	f.assertFailure("injected post-commit publication failure");
	assert(f.reloads == [cast(string) null]);
	auto ids = f.savedIds();
	assert(ids.length == 2 && ids[f.tid] == f.newSid && f.app.tasks[f.tid].agentSessionId == f.newSid);
	foreach (id, sid; ids)
		if (id != f.tid)
			assert(sid == f.oldSid && f.app.tasks[id].agentSessionId == f.oldSid);
}

@("Antigravity undo holds a queued wake until it can observe the rebound session")
unittest
{
	auto dir = TestDir("agy-undo-wake");
	auto f = new Fixture(dir.path);
	f.beginFork();
	string wokenSid;
	f.queue.requestAlive(() {
		wokenSid = f.app.tasks[f.tid].agentSessionId;
		return resolve();
	}).ignoreResult();
	drainNextTicks();
	assert(wokenSid is null && f.queue.alivePending);
	f.finishFork();
	assert(wokenSid == f.newSid);
	f.assertSuccess(0);
}

@("Antigravity undo releases its Dead hold and removes the provisional child if the source disappears")
unittest
{
	auto dir = TestDir("agy-undo-deleted");
	auto f = new Fixture(dir.path);
	f.beginFork();
	f.deleteTask(f.tid);
	bool released;
	f.queue.requestDead(() { released = true; }).ignoreResult();
	drainNextTicks();
	assert(!released);
	f.finishFork();
	assert(released);
	f.assertFailure("Task not found");
	assert(f.app.tasks.length == 0 && f.savedIds().length == 0 && f.reloads.length == 0);
}

@("An offered Kill during Antigravity undo cancels the queued user wake and suppresses resume")
unittest
{
	auto dir = TestDir("agy-undo-kill");
	auto f = new Fixture(dir.path, NativeSessionState.liveReady);
	f.beginFork();
	Exception cancelled;
	f.runner.wakeSession(f.tid, (AgentSession) {
		assert(false, "Kill must cancel the queued user wake");
		return resolve();
	}, userReopen: true).except((Exception error) { cancelled = error; }).ignoreResult();
	assert(f.runner.killPlan(f.tid, true).action == TaskSessionRunner.KillAction.cancelQueuedWake);
	assert(f.runner.killTask(f.tid, true) is null);
	f.finishFork();
	assert(cancelled !is null);
	f.assertSuccess(0);
}

@("Killing a task tree during its Antigravity undo suppresses resume")
unittest
{
	auto dir = TestDir("agy-undo-tree-kill");
	auto f = new Fixture(dir.path, NativeSessionState.liveReady);
	f.beginFork();
	assert(f.runner.killTaskTree(f.tid, (int) => true).length == 0);
	f.finishFork();
	f.assertSuccess(0);
}


@("Antigravity rejects undo confirmations made stale by a steer, boundaryless prompt or reply")
unittest
{
	enum Append { steer, prompt, reply }
	foreach (append; [Append.steer, Append.prompt, Append.reply])
	{
		auto dir = TestDir("agy-undo-scope");
		auto state = append == Append.prompt ? NativeSessionState.liveReady : NativeSessionState.liveBusy;
		auto f = new Fixture(dir.path, state);
		auto before = f.preview();
		final switch (append)
		{
		case Append.steer:
			f.assistant("step-2");
			auto ownerPrompt = f.acp.promptIds[$ - 1];
			f.prompt("steer");
			assert(f.acp.promptIds[$ - 1] != ownerPrompt);
			f.acp.replyTo(ownerPrompt, `{"stopReason":"end_turn"}`);
			break;
		case Append.prompt:
			f.prompt("after a turn with no reply");
			break;
		case Append.reply:
			f.assistant("step-2");
			f.acp.reply(`{"stopReason":"end_turn"}`);
			break;
		}
		auto after = f.preview();
		assert(after.expected_scope.length && after.expected_scope != before.expected_scope);
		assert(jsonParse!UndoPreviewMessage(f.replies[0]).messages_removed == 2, toJson(f.replies));
		f.undo(before);
		f.assertFailure("The conversation changed since Undo was opened");
		assert(f.acp.forkConn is null && f.reloads.length == 0);
		if (append != Append.reply)
			f.acp.reply(`{"stopReason":"end_turn"}`);
		f.mapped.end(EndMode.finishTurn);
		f.acp.reply();
		f.acp.assertWritesComplete();
	}
}

@("Antigravity undo scope is unbound until a held prompt echo reaches history")
unittest
{
	auto dir = TestDir("agy-undo-held-echo");
	auto f = new Fixture(dir.path, NativeSessionState.liveReady);
	auto before = f.preview();
	auto pending = before;
	pending.dry_run = true;

	// Read Undo while the receipt and its echo are still on the next tick.
	f.mapped.sendMessage([ContentBlock("text", "held prompt")], "held").ignoreResult();
	f.replies = null;
	f.service.handleUndoTaskMsg((Data frame) { f.replies ~= cast(string) frame.toGC(); }, pending);
	assert(f.replies.length == 1, toJson(f.replies));
	auto held = jsonParse!UndoPreviewMessage(f.replies[0]);
	assert(held.type == "undo_preview" && held.messages_removed == 1 && held.scope_.length == 0, f.replies[0]);
	drainNextTicks();
	auto after = f.preview();
	assert(after.expected_scope.length && after.expected_scope != before.expected_scope);
	f.acp.reply(`{"stopReason":"end_turn"}`);
	f.mapped.end(EndMode.finishTurn);
	f.acp.reply();
	f.acp.assertWritesComplete();
}
