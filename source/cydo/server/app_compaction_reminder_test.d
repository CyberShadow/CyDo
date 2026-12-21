module cydo.server.app_compaction_reminder_test;

version (unittest):

import ae.net.asockets : DisconnectType;
import configy.attributes : SetInfo;
import std.algorithm : canFind, count;
import std.file : mkdirRecurse, write;
import std.path : buildPath;
import std.uuid : randomUUID;

import cydo.agent.contract : Agent;
import cydo.agent.session : AgentSession, AgentSubmissionReceipt, NoActiveTurn, SessionSubmissionCancelled;
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.domain.task_types.definition : parsePromptTemplateText;
import cydo.domain.tasks.model : ProcessState, TaskData, TaskProcessQueue, TurnPurpose, TurnResult;
import cydo.foundation.json : toJson;
import cydo.foundation.testing : TestDir, drainNextTicks, drainNextTicksAndDueTimers, testGitEnvironment;
import cydo.protocol : ContentBlock, SessionCompactedEvent, TaskOverrides, TaskStatus, TranslatedEvent;
import cydo.runtime.config : WorkspaceConfig;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.server.app_test_support : GatedSubmissionFixture, GatedSubmissionRunner, GatedSubmissionSession;
import cydo.workflow.sessions.task_runner : TaskSessionRunner, TaskSessionRunnerHost,
	configureControllableSessionHost, makeTestTaskSessionRunner;
import cydo.workflow.workspace.task_path_resolver : TaskPathResolver, TaskPathResolverHost;

private final class ReminderFixture
{
	GatedSubmissionFixture base;
	alias base this;

	this(string root)
	{
		mkdirRecurse(buildPath(root, "system_prompts"));
		write(buildPath(root, "system_prompts", "master.md"), "{{ role_prompt }}");
		write(buildPath(root, "system_prompts", "test.md"), "Test task instructions");
		mkdirRecurse(buildPath(root, "prompts"));
		write(buildPath(root, "prompts", "blank.md"), "Blank prompt\n");
		auto definitions = buildPath(root, "task-types.yaml");
		write(definitions, "task_types:\n"
			~ "  test:\n"
			~ "    model_class: large\n"
			~ "    system_prompt_template: system_prompts/test.md\n");

		base = new GatedSubmissionFixture(":memory:", root);
		base.configureInitialSubmission(root);
		task.agentName = "test";
		app.projectRepos.admitBeforeLoop([root]);
		task.projectPath = root;
		app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		app.runtimeState.testConfig.system_keyword = "SYSTEM";
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, root, definitions, (string name) => [name]);
		app.taskPathResolver = new TaskPathResolver(TaskPathResolverHost(
			projectRepo: path => app.projectRepos.lookup(path),
			workspaces: () => [WorkspaceConfig(name: "local", root: root)],
			dataDir: () => app.dataDir,
			taskDirTemplate: () => parsePromptTemplateText("{{ workspace_root }}/tasks/{{ tid }}"),
		));
		app.taskSessionRunner = new GatedSubmissionRunner(app, session);
	}

	@property TaskData* task() { return &app.tasks[tid]; }
	@property TaskSessionRunner runner() { return app.taskSessionRunner; }

	void useControllableRunner(Agent agent)
	{
		auto host = TaskSessionRunnerHost(
			getTask: (int id) => id in app.tasks,
			currentConfig: () => &app.runtimeState.testConfig(),
			currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
			taskTypeCatalog: app.taskTypeCatalog,
			hasLiveBatchOwner: (int) => false,
			hasOutstandingWork: (int) => false,
			hasPendingChildQuestion: (int) => false,
			pump: (int) => false,
			transitionTaskFrom: &app.taskLifecycle.transitionTask,
			persistFailureText: &app.persistence.setFailureText,
			persistResultText: &app.persistence.setResultText,
			recordChildTerminal: (int) => false,
			onTaskTurnCompletedAlive: &app.workflowTools.onTaskTurnCompletedAlive,
		);
		configureControllableSessionHost(host, agent);
		host.broadcastTask = &app.historyPipeline.broadcastTask;
		host.shuttingDown = () => app.shuttingDown;
		app.taskSessionRunner = makeTestTaskSessionRunner(host);
	}

	void install(AgentSession target, Agent agent)
	{
		task.exitRequested = false;
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
		runner.installControllableSession(tid, target, agent,
			NativeHistoryProfile(agent.driver, task.projectPath), task.agentSessionId);
	}

	void close() { socket.disconnectIfConnected("test complete", DisconnectType.requested); }

	void trigger()
	{
		app.planHistoryBroadcast(tid, TranslatedEvent(toJson(SessionCompactedEvent.init), null));
	}

	void accept(size_t index)
	{
		session.accept(index, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
	}

	string carrier(string text = "carrier")
	{
		auto nonce = randomUUID().toString();
		auto claim = runner.claimTurn(tid, TurnPurpose.aside);
		auto index = session.sendCalls;
		app.sendPreparedTaskMessage(tid, session, claim, [ContentBlock("text", text)], nonce: nonce)
			.ignoreResult();
		accept(index);
		return nonce;
	}

	void echo(size_t index)
	{
		app.planHistoryBroadcast(tid,
			session.nativeUserEcho(session.contents[index][0].text, session.correlations[index]));
	}

	void turnResult(bool interrupted = false)
	{
		task.compactionReminder.turnEnded();
		task.recordTurnResult(TurnResult.init, interrupted);
	}

	@property size_t diagnostics()
	{
		return socket.sent.count!(payload => payload.canFind("Failed to deliver post-compaction reminder"));
	}
}

@("End records a compaction reminder for the replacement session")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();

	auto agent = f.app.runtimeState.registeredAgent("test");
	f.useControllableRunner(agent);
	f.task.agentSessionId = "ending-session";
	f.install(f.session, agent);
	scope (exit)
	{
		f.app.shuttingDown = true;
		if (f.runner.sessionForTask(f.tid) !is null)
			f.session.deliverServerExit(0);
	}

	f.runner.requestDead(f.tid, userEnd: true).ignoreResult();
	drainNextTicks();
	assert(f.task.ending);
	assert(f.runner.sessionForTask(f.tid) is f.session);
	f.trigger();
	// R1 moved recording behind the liveness gate.
	assert(f.task.compactionReminder.sendable && f.session.sendCalls == 0);

	f.session.deliverServerExit(0);
	drainNextTicks();
	assert(f.runner.sessionForTask(f.tid) is null);
	f.session = new GatedSubmissionSession;
	f.install(f.session, agent);
	auto carrier = f.carrier();
	assert(f.session.sendCalls == 2 && f.session.activeTurnSteerCalls == 1);
	auto nonce = f.session.correlations[1];
	assert(nonce.length && nonce != carrier && f.task.compactionReminder.outstanding == nonce);
}

@("A previous turn's reminder refusal leaves the current reminder outstanding")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();

	f.trigger();
	auto first = f.session.correlations[0];
	f.turnResult();
	assert(f.task.compactionReminder.sendable);
	f.carrier();
	auto second = f.session.correlations[2];
	assert(first.length && second.length && first != second);

	f.session.gates[0].reject(new NoActiveTurn("no active turn"));
	drainNextTicks();
	// The old refusal callback re-armed whichever attempt was submitted.
	assert(f.task.compactionReminder.outstanding == second);
	assert(f.diagnostics == 0);
	f.carrier();
	assert(f.session.activeTurnSteerCalls == 2 && f.session.sendCalls == 4);
}

@("A turn result re-arms a reminder accepted without a native echo")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();

	f.trigger();
	f.accept(0);
	// Discharging on acceptance or clearing owed at turn end loses the resend.
	assert(f.task.compactionReminder.outstanding == f.session.correlations[0]);
	f.turnResult();
	assert(f.task.compactionReminder.sendable);
	f.carrier();
	assert(f.session.activeTurnSteerCalls == 2 && f.session.sendCalls == 3);
	assert(f.session.correlations[2].length && f.session.correlations[2] != f.session.correlations[0]);
}

@("Session exit re-arms a reminder accepted without a native echo")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();
	auto agent = f.app.runtimeState.registeredAgent("test");
	f.useControllableRunner(agent);
	f.task.agentSessionId = "exiting-session";
	f.install(f.session, agent);

	f.trigger();
	f.accept(0);
	auto first = f.session.correlations[0];
	assert(first.length && f.task.compactionReminder.outstanding == first);

	f.runner.requestDead(f.tid).ignoreResult();
	drainNextTicks();
	f.session.deliverServerExit(0);
	drainNextTicks();
	assert(f.runner.sessionForTask(f.tid) is null);
	// Clearing the obligation or retaining the old nonce at exit blocks the resend.
	assert(f.task.compactionReminder.sendable);
	f.session = new GatedSubmissionSession;
	f.install(f.session, agent);
	scope (exit)
	{
		f.app.shuttingDown = true;
		f.session.deliverServerExit(0);
	}

	f.carrier();
	assert(f.session.activeTurnSteerCalls == 1 && f.session.sendCalls == 2);
	assert(f.session.correlations[1].length && f.session.correlations[1] != first);
}

@("An interrupted Codex turn settles idle after a late reminder steer receipt")
unittest
{
	import ae.utils.jsonrpc : JsonRpcResponse;
	import cydo.agent.drivers.codex : CodexAgent, RouteOwnerKind, SO, TestCodexConnection;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.agent.drivers.codex.rpc : SessionThreadStartResult, Sourced, TurnRef, TurnStartResult;
	import cydo.agent.contract : SessionConfig;
	import cydo.agent.session : SubmissionOutcome;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();
	auto agent = cast(CodexAgent) f.app.runtimeState.registeredAgent("test");
	agent.setSystemKeyword("SYSTEM");
	f.useControllableRunner(agent);
	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection);
	auto session = agent.makeSession(server, f.tid, SessionConfig.init, RouteOwnerKind.task);
	f.task.agentSessionId = "submission-thread";
	f.install(session, agent);
	scope (exit)
	{
		f.app.shuttingDown = true;
		connection.peerDisconnected("test complete");
		server.confirmedExit(0);
		drainNextTicksAndDueTimers();
	}

	SessionThreadStartResult started;
	started.thread.id = f.task.agentSessionId;
	started.model = "model";
	session.onThreadStarted(Sourced!SessionThreadStartResult(started, ""), null, scratch.path);

	void startCarrier(string text, string turn)
	{
		auto claim = f.runner.claimTurn(f.tid, TurnPurpose.mainWork);
		auto nonce = randomUUID().toString();
		f.app.sendPreparedTaskMessage(f.tid, session, claim, [ContentBlock("text", text)],
			nonce: nonce).then((SubmissionOutcome outcome) {
			assert(outcome.rejection is null);
			f.runner.settleClaim(f.tid, claim, outcome);
		}).ignoreResult();
		JsonRpcResponse reply;
		reply.result = SO.from(TurnStartResult(TurnRef(turn)));
		connection.respond(connection.takeRequest("turn/start"), reply);
		connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"submission-thread","turn":{"id":`
			~ toJson(turn) ~ `,"rootTurnId":` ~ toJson(turn) ~ `}}}`);
		drainNextTicks();
		connection.receiveNotification(`{"method":"item/started","params":{"threadId":"submission-thread","turnId":`
			~ toJson(turn) ~ `,"item":{"id":` ~ toJson("user-" ~ turn)
			~ `,"type":"userMessage","clientId":` ~ toJson(nonce)
			~ `,"content":[{"type":"text","text":` ~ toJson(text) ~ `}]}}}`);
		drainNextTicks();
	}

	startCarrier("first carrier", "first-turn");
	f.trigger();
	auto steer = connection.takeRequest("turn/steer");
	connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"submission-thread","turn":{"id":"first-turn","status":"interrupted"}}}`);
	drainNextTicks();
	const resultBeforeReceipt = f.task.hadTurnResult;
	JsonRpcResponse reply;
	reply.result = SO.from(TurnRef("first-turn"));
	connection.respond(steer, reply);
	drainNextTicks();

	assert(f.task.hadTurnResult, "The runner must receive the buffered result after the steer receipt");
	// Without the driver's hold, this receipt reopens the finished turn.
	assert(f.task.turns.quiescent, "The late steer receipt must not reopen the interrupted turn");
	assert(!resultBeforeReceipt, "The runner must not receive the result before the steer receipt");
	assert(f.task.status == TaskStatus.alive);
	assert(f.task.compactionReminder.sendable);
	startCarrier("second carrier", "second-turn");
	connection.takeRequest("turn/steer");
	assert(connection.sentMessages.length == 0);
}

@("A carrier echo with reminder text leaves the reminder outstanding")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();

	f.trigger();
	auto nonce = f.session.correlations[0];
	f.accept(0);
	auto carrier = f.carrier(f.session.contents[0][0].text);
	assert(nonce.length && carrier != nonce);
	f.echo(1);
	// The old heading match treated this unrelated echo as delivery.
	assert(f.task.compactionReminder.outstanding == nonce);

	f.turnResult(true);
	assert(f.task.compactionReminder.sendable);
	f.carrier();
	assert(f.session.activeTurnSteerCalls == 2 && f.session.sendCalls == 4);
}

@("A later compaction in the same turn sends a new reminder after an echo")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();

	f.trigger();
	f.accept(0);
	f.echo(0);
	assert(!f.task.compactionReminder.owed);
	f.trigger();
	// The old echoed state suppressed all triggers through turn end.
	assert(f.session.activeTurnSteerCalls == 2);
	f.trigger();
	assert(f.session.activeTurnSteerCalls == 2);
	f.accept(1);
	f.echo(1);
	assert(!f.task.compactionReminder.owed);
	f.turnResult();
	f.carrier();
	assert(f.session.activeTurnSteerCalls == 2 && f.session.sendCalls == 3);
}

@("An outstanding reminder echo satisfies compactions observed before it")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();

	f.trigger();
	f.accept(0);
	f.trigger();
	// An implementation that clears or supersedes the outstanding nonce on
	// each trigger either sends twice here or fails to discharge on the echo.
	assert(f.session.activeTurnSteerCalls == 1);
	f.echo(0);
	assert(!f.task.compactionReminder.owed);
	f.turnResult();
	f.carrier();
	assert(f.session.activeTurnSteerCalls == 1 && f.session.sendCalls == 2);
}

@("Manual compaction waits to steer the reminder into the next carrier turn")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();
	auto agent = f.app.runtimeState.registeredAgent("test");
	f.useControllableRunner(agent);
	f.install(f.session, agent);
	scope (exit)
	{
		f.app.shuttingDown = true;
		f.session.deliverServerExit(0);
	}
	f.session.emitNativeSessionStarted("manual-compact");
	auto binding = f.runner.liveHistoryBinding(f.tid, f.session);
	assert(binding !is null);
	binding.manualClaudeCompaction = true;

	f.trigger();
	// Removing the manual gate would send and take a claim before a carrier.
	assert(f.task.compactionReminder.sendable && f.task.turns.quiescent);
	assert(f.session.sendCalls == 0);

	binding.manualClaudeCompaction = false;
	f.carrier();
	// Dispatching the reminder as ordinary input would bypass active-turn steering.
	assert(f.session.activeTurnSteerCalls == 1 && f.session.sendCalls == 2);
}

@("Only an unexpected rejection of the current reminder emits a diagnostic")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (error; [cast(Exception) new NoActiveTurn("no active turn"),
		new SessionSubmissionCancelled("cancelled"), new Exception("steer failed")])
	{
		auto scratch = TestDir("a");
		auto f = new ReminderFixture(scratch.path);
		scope (exit) f.close();

		f.trigger();
		f.session.gates[0].reject(error);
		drainNextTicks();
		assert(f.task.compactionReminder.sendable);
		// Dropping either expected-error filter logs a spurious diagnostic.
		const expected = !cast(NoActiveTurn) error && !cast(SessionSubmissionCancelled) error;
		assert(f.diagnostics == (expected ? 1 : 0));
		f.trigger();
		assert(f.session.activeTurnSteerCalls == 2);
	}
}

@("An unexpected rejection of a superseded reminder emits no diagnostic")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();

	f.trigger();
	f.turnResult();
	f.carrier();
	f.session.reject(0, "late steer failure");
	drainNextTicks();
	// Reporting the error before checking the nonce logs a stale failure.
	assert(f.diagnostics == 0 && f.task.compactionReminder.outstanding == f.session.correlations[2]);
}

@("Compaction reminder preparation failure reports the vanished task role once")
unittest
{
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("a");
	auto f = new ReminderFixture(scratch.path);
	scope (exit) f.close();

	f.task.taskType = "vanished-type";
	TaskOverrides overrides = f.task.overrides;
	overrides.system_prompt_template = "{{ default }}";
	f.task.overrides = overrides;
	f.app.historyPipeline.broadcastTask(f.tid, TranslatedEvent(toJson(SessionCompactedEvent.init), null));
	assert(f.submissionMessages[$ - 1].canFind(`"type":"session/compacted"`));
	drainNextTicks();
	// Owing the reminder before preparation would reattempt the missing role.
	assert(f.diagnostics == 1 && !f.task.compactionReminder.owed && f.session.sendCalls == 0);
	assert(f.socket.sent.canFind!(payload => payload.canFind("nothing further down the prompt search path")));
	f.carrier();
	assert(f.diagnostics == 1 && f.session.activeTurnSteerCalls == 0);
}
