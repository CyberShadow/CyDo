module cydo.server.app_agy_publication_test;

version (linux):
version (unittest):

import core.exception : AssertError;
import std.algorithm : canFind, find;
import std.format : format;

import configy.attributes : SetInfo;

import cydo.agent.contract : ResourceDiscovery;
import cydo.agent.drivers.agy : AgyLifecycleFixture, AgySession, feedAgyRouteUpdate, replyAgyRoutePrompt, startAgyRoutePrompt;
import cydo.agent.drivers.agy_subagents : edgeDiscovery, readAgySubagentEdges;
import cydo.agent.drivers.agy_subagents_test : depthRoot, restoreAgyDepthFixture;
import cydo.agent.session : EndMode, NativeRunView;
import cydo.foundation.json : toJson;
import cydo.foundation.platform.process : ProcessSpec;
import cydo.foundation.testing : drainNextTicks, TestDir;
import cydo.protocol : ContentBlock, TaskStatus, TranslatedEvent, translatedEventHead;
import cydo.runtime.config : AgentConfig, AgentDriver;
import cydo.runtime.launch.types : NativeHistoryProfile, testLaunch;
import cydo.server.app : App;
import cydo.server.app_test_support : makeResourceTestApp;

/// Binds a real Antigravity session with the runner's production callbacks and
/// flushes the catalog from each host call. The flush marks only an unrelated
/// task, so the publication check compares the owner's stored row with live state.
private final class PublicationProbe
{
	App app;
	AgyLifecycleFixture acp;
	int owner, child, unrelated;
	string[] visited;
	string[] failures;
	private bool armed;
	private string flushOnly;

	this(string path, string resume = null, string flushOnly = null)
	{
		this.flushOnly = flushOnly;
		acp = new AgyLifecycleFixture(path);
		acp.launch = testLaunch(profile: NativeHistoryProfile(AgentDriver.agy,
			acp.launch.nativeHistoryProfile.root, true), spec: ProcessSpec(cwd: path)).launch;
		auto profile = acp.launch.nativeHistoryProfile;
		restoreAgyDepthFixture(profile.root);
		app = makeResourceTestApp(path);
		app.runtimeState.testConfig.agents["agy"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.agy, true));
		app.runtimeState.testConfig.agents["agy"].sandbox.env[acp.agent.nativeHistoryRule.profileEnvName] = profile.root;
		app.runtimeState.testAgentsByName["agy"] = acp.agent;
		unrelated = app.createTask("local", null, "agy");
		owner = app.createTask("local", null, "agy");
		app.tasks[owner].agentSessionId = depthRoot;
		app.persistence.setAgentSessionId(owner, depthRoot);
		app.tasks[owner].firstSubmissionAccepted = true;
		app.tasks[owner].status = TaskStatus.active;
		child = app.taskResources.allocate(owner,
			[edgeDiscovery(readAgySubagentEdges(profile.root, depthRoot)[0], depthRoot)])[0];

		auto host = &app.taskSessionRunner.host_;
		auto applyNativeRun = host.applyNativeRun;
		auto appendResourceEvent = host.appendResourceEvent;
		auto catalogChanged = host.catalogChanged;
		host.broadcastTask = (int tid, TranslatedEvent event) {
			flush("owner output " ~ translatedEventHead(event.translated).type);
		};
		host.applyNativeRun = (int tid, NativeRunView view) {
			flush(view.running ? "child running" : "child settled");
			applyNativeRun(tid, view);
		};
		host.appendResourceEvent = (int tid, TranslatedEvent event) {
			flush("child output " ~ translatedEventHead(event.translated).type);
			appendResourceEvent(tid, event);
		};
		host.catalogChanged = (int tid) {
			catalogChanged(tid);
			flush("catalog change");
		};
		host.broadcastHistoryOperations = (int tid) { flush("history operations"); };
		host.publishUndoTurnChange = (int tid) { flush("undo scope"); };
		host.discoverResource = (int tid, ref ResourceDiscovery discovery) {
			flush("discovery");
			return app.taskResources.discoverLive(tid, discovery)
				&& app.taskSessionRunner.attachResourceRoute(tid, child);
		};
		host.nativeTitleObserved = (int tid, string title) { flush("title"); };
		host.touchAndPersistLastActive = (int) {};
		host.startJsonlWatch = (int) {};
		host.stopJsonlWatch = (int) {};
		host.openToolCalls = (int) {};
		host.abandonToolCalls = (int) {};
		host.hasLiveBatchOwner = (int) => false;
		host.pump = (int) => true;
		host.persistResultText = (int, string) {};
		host.setAgentSessionId = (int, string) {};
		host.pauseUnavailableReason = () => cast(string) null;

		app.historyPipeline.host_.resourceFeedActivity = (int) {};
		app.historyPipeline.host_.sendToSubscribed = &app.clientHub.sendToSubscribed;
		app.historyPipeline.host_.sendBufferedHistory = &app.clientHub.sendToSubscribedExcept;

		app.seedCatalog();
		acp.start(resume);
		app.taskSessionRunner.installControllableSession(owner, acp.session, acp.agent, profile, resume);
		wrapNative!"nativeIdleChanged_"("idle callback");
		wrapNative!"nativeScopeChanged_"("scope callback");
		auto persisted = __traits(getMember, session, "onNativeSessionPersisted_");
		assert(persisted !is null);
		__traits(getMember, session, "onNativeSessionPersisted_") = (string id) {
			flush("session persisted");
			persisted(id);
			flush("session persisted return");
		};
		app.taskList.publisher.flush();
		armed = true;
		drainNextTicks();
	}

	private void wrapNative(string member)(string where)
	{
		auto production = __traits(getMember, session, member);
		assert(production !is null, member);
		__traits(getMember, session, member) = () {
			flush(where);
			production();
		};
	}

	@property AgySession session() { return cast(AgySession) acp.session; }

	void flush(string where)
	{
		if (!armed)
			return;
		visited ~= where;
		if (flushOnly.length && where != flushOnly)
			return;
		app.taskList.catalogChanged(unrelated);
		try
			app.taskList.publisher.flush();
		catch (AssertError error)
		{
			failures ~= where ~ ": " ~ error.msg;
			// Resynchronize so that each callback reports its own drift.
			app.taskList.catalogChanged(owner);
			app.taskList.catalogChanged(child);
			app.taskList.publisher.flush();
		}
	}

	void prompt(string text)
	{
		session.sendMessage([ContentBlock("text", text)]).ignoreResult();
	}

	/// Feeds the reply without draining, so the turn result stays behind the held echo.
	void feedPromptReply()
	{
		acp.conn.feed(format(`{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}`, acp.promptIds()[$ - 1]));
	}

	void assertForkReady()
	{
		flush("drained");
		auto row = app.taskList.publisher.rowsForBootstrap([owner])[0];
		assert(row.action_refusals.get.fork.isNull, row.action_refusals.get.fork.get);
	}

	string[] take()
	{
		auto result = failures;
		failures = null;
		return result;
	}

	void close()
	{
		armed = false;
		app.taskSessionRunner.unmapTestSession(owner);
		acp.session.end(EndMode.finishTurn);
		acp.reply();
		assert(acp.server.dead);
		acp.assertWritesComplete();
	}
}

@("Antigravity callbacks never expose unpublished catalog rows")
unittest
{
	string[] failures;
	void record(string name, PublicationProbe probe, string[] expected)
	{
		foreach (where; expected)
			assert(probe.visited.canFind(where), name ~ " did not reach " ~ where ~ ": " ~ toJson(probe.visited));
		foreach (failure; probe.take())
			failures ~= name ~ ": " ~ failure;
	}

	foreach (resume; [false, true])
	{
		auto dir = TestDir("agy-publication");
		auto probe = new PublicationProbe(dir.path, resume ? depthRoot : null);
		probe.acp.reply(resume ? "{}" : format(`{"sessionId":"%s"}`, depthRoot));
		record(resume ? "resume" : "start", probe, resume
			? ["owner output session/init", "session persisted", "session persisted return", "discovery", "catalog change", "idle callback"]
			: ["owner output session/init", "session persisted", "catalog change", "idle callback"]);
		if (resume)
			probe.acp.reply(); // Child attachment.
		probe.assertForkReady();

		probe.visited = null;
		probe.prompt("held");
		probe.feedPromptReply();
		assert(!probe.visited.canFind("owner output turn/result"));
		drainNextTicks();
		record("held turn", probe, ["owner output turn/result", "idle callback", "scope callback"]);
		probe.assertForkReady();

		probe.visited = null;
		probe.prompt("held title");
		probe.feedPromptReply();
		feedTitle(probe);
		assert(!probe.visited.canFind("title"));
		drainNextTicks();
		record("held title", probe, ["title", "idle callback"]);
		auto order = probe.visited.find("owner output turn/result");
		assert(order.canFind("title"), toJson(probe.visited));
		probe.assertForkReady();

		probe.visited = null;
		startAgyRoutePrompt(probe.acp);
		auto edge = readAgySubagentEdges(probe.acp.launch.nativeHistoryProfile.root, depthRoot)[0];
		feedAgyRouteUpdate(probe.acp, depthRoot, format(
			`{"sessionUpdate":"tool_call","toolCallId":"%s","name":"invoke_subagent","status":"completed"}`,
			edge.toolUseId));
		if (!resume)
			probe.acp.reply(); // Child attachment.
		assert(probe.app.tasks[probe.child].resourceNativeRun.running);
		probe.visited = null;
		replyAgyRoutePrompt(probe.acp);
		record("child settlement", probe, ["child settled", "child output turn/result", "owner output turn/result"]);
		probe.assertForkReady();

		probe.visited = null;
		startAgyRoutePrompt(probe.acp);
		probe.session.protocolFailure("test failure", null);
		record("protocol failure", probe, ["owner output cydo/task_diagnostic"]);
		record("drained", probe, null);
		probe.armed = false;
		probe.app.taskSessionRunner.unmapTestSession(probe.owner);
	}
	auto dir = TestDir("agy-discovery-publication");
	auto discovery = new PublicationProbe(dir.path, depthRoot, "discovery");
	discovery.acp.reply();
	record("isolated discovery", discovery, ["discovery"]);
	discovery.acp.reply(); // Child attachment.
	discovery.assertForkReady();
	discovery.close();
	assert(failures.length == 0, toJson(failures));
}

private void feedTitle(PublicationProbe probe)
{
	probe.acp.conn.feed(format(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"%s","update":{"sessionUpdate":"session_info_update","title":"Native title"}}}`,
		depthRoot));
}
