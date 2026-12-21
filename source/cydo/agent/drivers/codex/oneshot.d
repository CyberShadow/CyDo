module cydo.agent.drivers.codex.oneshot;

import std.conv : to;
import std.exception : enforce;
import std.string : strip;

import cydo.foundation.json : JSONFragment, toJson;
import ae.utils.jsonrpc : JsonRpcResponse;
import ae.utils.promise : Promise;

import cydo.agent.contract : oneShotFailure;
import cydo.agent.drivers.codex.app_server : CodexSessionRouteTarget, extractCodexErrorMessage;
import cydo.agent.drivers.codex.process : AppServerProcess;
import cydo.agent.drivers.codex.rpc;
import cydo.agent.session : EndingCause;
import cydo.protocol : TranslatedEvent;

package Promise!string runCodexOneShot(AppServerProcess server, string prompt,
	string model, string effort, string cwd)
{
	model = codexRequestModel(model);
	return (new CodexOneShotOperation(server)).start(prompt, model, effort, cwd);
}

private final class CodexOneShotOperation
{
	private AppServerProcess server;
	private int routeTid;
	private CodexSessionRouteTarget route;
	private Promise!string result;
	private string threadId;
	private string reply;
	private bool receivedReply;
	private string exitReason;
	private bool settled;

	this(AppServerProcess server)
	{
		this.server = server;
		result = new Promise!string;
		route.handleItemStarted = (ItemStartedParams params, string raw) {};
		route.handleDelta = (DeltaParams params, string method, string raw) {};
		route.handleTerminalInteraction = (TerminalInteractionParams params, string raw) {};
		route.handleTokenUsageUpdated = (TokenUsageUpdatedParams params, string raw) {};
		route.emitTranslatedEvent = (TranslatedEvent event) {};
		// One-shots take their result from the completed turn.
		route.admitsDiagnostic = (string) => false;
		route.handleItemCompleted = &onItemCompleted;
		route.handleTurnCompleted = &onTurnCompleted;
		route.onServerExit = &onServerExit;
		route.beginEnding = (EndingCause cause, string reason) { exitReason = reason; };
		routeTid = server.reserveOperationRouteTid();
		server.registerOperationSessionByTid(routeTid, route);
	}

	Promise!string start(string prompt, string model, string effort, string cwd)
	{
		server.onReady({
			ThreadStartParams params;
			params.cwd = cwd;
			params.model = model;
			params.approvalPolicy = "never";
			params.approvalsReviewer = "user";
			params.sandbox = "danger-full-access";
			params.config = JSONFragment(`{"thread_unload_delay_secs":0}`);
			params.ephemeral = true;
			send("thread/start", toJson(params), (JsonRpcResponse response) {
				auto started = response.getResult!ThreadStartResult();
				auto id = started.thread.id;
				enforce(id.length, "empty thread ID");
				auto appliedModel = started.model.length ? started.model : started.thread.model;
				if (appliedModel.length)
					server.setThreadModel(id, appliedModel);
				void applyTurnModel()
				{
					if (model.length)
						server.setThreadModel(id, model);
				}
				route.handleTurnStarted = (TurnRef turn, string raw) { applyTurnModel(); };
				server.registerSession(id, route, root: true);
				threadId = id;

				TurnStartParams turn;
				turn.threadId = id;
				turn.approvalPolicy = "never";
				turn.approvalsReviewer = "user";
				turn.model = model;
				turn.effort = effort;
				turn.input = [TurnStartInput("text", prompt)];
				turn.sandboxPolicy = SandboxPolicy("externalSandbox", "enabled");
				send("turn/start", toJson(turn), (JsonRpcResponse response) { applyTurnModel(); });
			});
		}, (Exception error) {
			finish(oneShotFailure("codex app-server is unavailable", error.msg));
		});
		return result;
	}

	private void send(string method, string params, void delegate(JsonRpcResponse) success)
	{
		void fail(Exception error)
		{
			if (!settled && !server.dead)
				finish(oneShotFailure("codex " ~ method ~ " failed", error.msg));
		}

		try
		{
			server.sendRequest(method, params).then((JsonRpcResponse response) {
				if (settled || server.dead)
					return;
				if (response.isError)
				{
					finish(oneShotFailure("codex " ~ method ~ " failed", response.error.get.message));
					return;
				}
				success(response);
			}).except(&fail).ignoreResult();
		}
		catch (Exception error)
			fail(error);
	}

	private void onItemCompleted(ItemCompletedParams params, string raw)
	{
		if (params.item.type == "agentMessage")
		{
			reply = params.item.text;
			receivedReply = true;
		}
	}

	private void onTurnCompleted(TurnCompletedParams params, string raw)
	{
		switch (params.turn.status)
		{
			case "completed":
				if (receivedReply)
					finish(null, reply.strip());
				else
					finish(oneShotFailure("codex turn completed without a reply", ""));
				break;
			case "failed":
				auto message = extractCodexErrorMessage(params.turn.error);
				finish(oneShotFailure("codex turn failed", message.length ? message : "Unknown error"));
				break;
			case "interrupted":
				finish(oneShotFailure("codex turn was interrupted", ""));
				break;
			default:
				assert(false, "Unexpected Codex completed turn status: " ~ params.turn.status);
		}
	}

	private void onServerExit(int status)
	{
		finish(oneShotFailure("codex app-server exited with status " ~ status.to!string, exitReason));
	}

	private void finish(Exception error, string text = null)
	{
		if (settled)
			return;
		settled = true;
		if (threadId.length)
			if (auto release = server.unregisterSession(threadId, &onServerExit))
				release.ignoreResult();
		server.unregisterSessionByTid(routeTid, &onServerExit);
		if (error is null)
			result.fulfill(text);
		else
			result.reject(error);
	}
}

version (unittest)
{
	import cydo.foundation.json : jsonParse;
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcRequest;
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	private JsonRpcResponse oneShotResult(string json)
	{
		JsonRpcResponse response;
		response.result = jsonParse!SO(json);
		return response;
	}

	private class TestOneShot
	{
		TestCodexConnection connection;
		AppServerProcess server;
		string[] replies, errors;

		this(bool handshake = false)
		{
			connection = new TestCodexConnection;
			server = makeTestAppServerProcess(connection, handshake);
		}

		void start()
		{
			runCodexOneShot(server, "prompt", "small-model", "low", "/work")
				.then((string reply) { replies ~= reply; },
					(Exception error) { errors ~= error.msg; }).ignoreResult();
			drainNextTicks();
		}

		JsonRpcRequest startTurn(string id = "thread")
		{
			connection.respond(connection.takeRequest("thread/start"),
				oneShotResult(`{"thread":{"id":"` ~ id ~ `"}}`));
			drainNextTicks();
			return connection.takeRequest("turn/start");
		}

		void threadTurnStarted(string threadId, string turnId)
		{
			connection.receiveNotification(`{"method":"turn/started","params":{"threadId":"` ~ threadId
				~ `","turn":{"id":"` ~ turnId ~ `","rootTurnId":"` ~ turnId ~ `"}}}`);
		}

		void complete(string status = "completed")
		{
			threadTurnStarted("thread", "turn");
			connection.receiveNotification(`{"method":"turn/completed","params":{"threadId":"thread",`
				~ `"turn":{"id":"turn","status":"` ~ status ~ `"}}}`);
			drainNextTicks();
		}

		void expectRetirement(string unsubscribedThread = null)
		{
			if (unsubscribedThread !is null)
			{
				auto request = connection.takeRequest("thread/unsubscribe");
				assert(toJson(request.params) == `{"threadId":"` ~ unsubscribedThread ~ `"}`);
				assert(!server.hasThreadRouteForTest(unsubscribedThread));
				connection.respond(request, oneShotResult(`{"status":"unsubscribed"}`));
			}
			assert(server.state == AppServerProcess.State.retiring);
			assert(connection.sentMessages.length == 0);
		}
	}
}

@("Codex one-shot starts an ephemeral thread and returns the last message before the start reply")
unittest
{
	auto test = new TestOneShot;
	CodexSessionRouteTarget task;
	task.onServerExit = (int) {};
	test.server.registerSessionByTid(1, task);
	test.start();
	auto thread = test.connection.takeRequest("thread/start");
	assert(toJson(thread.params) ==
		`{"cwd":"/work","model":"small-model","approvalPolicy":"never","approvalsReviewer":"user","sandbox":"danger-full-access",`
		~ `"config":{"thread_unload_delay_secs":0},"ephemeral":true}`);
	test.connection.respond(thread, oneShotResult(`{"thread":{"id":"thread"}}`));
	drainNextTicks();

	auto turn = test.connection.takeRequest("turn/start");
	auto params = jsonParse!TurnStartParams(toJson(turn.params));
	assert(params.threadId == "thread" && params.model == "small-model" && params.effort == "low");
	assert(params.input == [TurnStartInput("text", "prompt")]);
	assert(params.approvalPolicy == "never");
	assert(params.approvalsReviewer == "user");
	assert(params.sandboxPolicy == SandboxPolicy("externalSandbox", "enabled"));

	test.connection.receiveNotification(`{"method":"item/completed","params":{"threadId":"thread",`
		~ `"turnId":"turn","item":{"id":"first","type":"agentMessage","text":"Earlier"}}}`);
	test.connection.receiveNotification(`{"method":"item/completed","params":{"threadId":"thread",`
		~ `"turnId":"turn","item":{"id":"last","type":"agentMessage","text":"  Final reply  "}}}`);
	test.complete();
	assert(test.replies == ["Final reply"] && test.errors.length == 0);
	auto unsubscribe = test.connection.takeRequest("thread/unsubscribe");
	assert(toJson(unsubscribe.params) == `{"threadId":"thread"}`);
	test.connection.respond(unsubscribe, oneShotResult(`{"status":"unsubscribed"}`));
	assert(!test.server.hasThreadRouteForTest("thread"));
	assert(test.server.state == AppServerProcess.State.ready);

	JsonRpcResponse error;
	error.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "late start error");
	test.connection.respond(turn, error);
	drainNextTicks();
	assert(test.replies == ["Final reply"] && test.errors.length == 0);
	assert(test.connection.sentMessages.length == 0);
	test.server.unregisterSessionByTid(1, task.onServerExit);
	test.expectRetirement();
}

@("Codex credits ephemeral usage to the thread/start reply model when no model was requested")
unittest
{
	import cydo.domain.usage.token_usage : TokenUsageObservation;

	auto test = new TestOneShot;
	TokenUsageObservation[] observed;
	test.server.tokenUsageSink = (observation) { observed ~= observation; };
	runCodexOneShot(test.server, "prompt", null, null, "/work").ignoreResult();
	drainNextTicks();
	test.connection.respond(test.connection.takeRequest("thread/start"),
		oneShotResult(`{"thread":{"id":"thread"},"model":"server-default"}`));
	drainNextTicks();
	auto turn = test.connection.takeRequest("turn/start");
	test.connection.respond(turn, oneShotResult(`{"turn":{"id":"turn"}}`));
	test.connection.receiveNotification(`{"method":"thread/tokenUsage/updated","params":{"threadId":"thread",`
		~ `"turnId":"turn","tokenUsage":{"total":{"outputTokens":2},"last":{"outputTokens":2}}}}`);
	drainNextTicks();
	assert(observed.length == 1);
	assert(observed[0].stream == "codex:thread" && observed[0].model == "server-default");
	test.complete();
	test.expectRetirement("thread");
}

@("Codex one-shot ignores retry notifications and reports the final auth diagnostic")
unittest
{
	auto test = new TestOneShot;
	test.start();
	auto turn = test.startTurn("01a24351-1107-7320-a6ca-16992fe225c9");
	test.connection.respond(turn, oneShotResult(`{"turn":{"id":"01a24351-1111-7130-ad8a-2c768279810c"}}`));
	test.threadTurnStarted("01a24351-1107-7320-a6ca-16992fe225c9",
		"01a24351-1111-7130-ad8a-2c768279810c");
	// Received frames from the Codex 0.171.0 absent.jsonl spike.
	test.connection.receiveNotification(`{"method": "error", "params": {"error": {"message": "Reconnecting... 1/5", "codexErrorInfo": {"responseStreamDisconnected": {"httpStatusCode": 401}}, "additionalDetails": "unexpected status 401 Unauthorized: Missing mock ChatGPT bearer token, url: http://127.0.0.1:9000/v1/responses", "misalignment": null}, "willRetry": true, "threadId": "01a24351-1107-7320-a6ca-16992fe225c9", "turnId": "01a24351-1111-7130-ad8a-2c768279810c"}, "emittedAtMs": 1796425716033}`);
	drainNextTicks();
	assert(test.errors.length == 0 && test.replies.length == 0);
	assert(!test.server.dead && test.connection.sentMessages.length == 0);
	test.connection.receiveNotification(`{"method": "turn/completed", "params": {"threadId": "01a24351-1107-7320-a6ca-16992fe225c9", "turn": {"id": "01a24351-1111-7130-ad8a-2c768279810c", "rootTurnId": "01a24351-1111-7130-ad8a-2c768279810c", "items": [], "itemsView": "notLoaded", "status": "failed", "error": {"message": "unexpected status 401 Unauthorized: Missing mock ChatGPT bearer token, url: http://127.0.0.1:9000/v1/responses", "codexErrorInfo": {"httpConnectionFailed": {"httpStatusCode": 401}}, "additionalDetails": null, "misalignment": null}, "startedAt": 1796425715, "completedAt": 1796425722, "durationMs": 6420}}, "emittedAtMs": 1796425722408}`);
	drainNextTicks();
	assert(test.errors == ["codex turn failed: unexpected status 401 Unauthorized: "
		~ "Missing mock ChatGPT bearer token, url: http://127.0.0.1:9000/v1/responses"]);
	assert(test.replies.length == 0);
	test.expectRetirement("01a24351-1107-7320-a6ca-16992fe225c9");
}

@("Codex one-shot returns its reply after a thread diagnostic")
unittest
{
	auto test = new TestOneShot;
	test.start();
	auto turn = test.startTurn();
	test.connection.respond(turn, oneShotResult(`{"turn":{"id":"turn"}}`));
	test.connection.receiveNotification(`{"method":"error","params":{"threadId":"thread",`
		~ `"willRetry":false,"error":{"message":"Thread diagnostic"}}}`);
	drainNextTicks();
	assert(test.replies.length == 0 && test.errors.length == 0);

	test.connection.receiveNotification(`{"method":"item/completed","params":{"threadId":"thread",`
		~ `"turnId":"turn","item":{"id":"reply","type":"agentMessage","text":"Final reply"}}}`);
	test.complete();
	assert(test.replies == ["Final reply"] && test.errors.length == 0);
	test.expectRetirement("thread");
}

@("Codex one-shot reports a rejected ChatGPT token refresh")
unittest
{
	auto test = new TestOneShot;
	test.start();
	auto turn = test.startTurn("01a24351-30f4-7661-8ad8-ca7112d23de0");
	test.connection.respond(turn, oneShotResult(`{"turn":{"id":"01a24351-31c7-7c90-b271-5d548df86191"}}`));
	test.threadTurnStarted("01a24351-30f4-7661-8ad8-ca7112d23de0",
		"01a24351-31c7-7c90-b271-5d548df86191");
	// Received frame from the Codex 0.171.0 wrong.jsonl spike.
	test.connection.receiveNotification(`{"method": "turn/completed", "params": {"threadId": "01a24351-30f4-7661-8ad8-ca7112d23de0", "turn": {"id": "01a24351-31c7-7c90-b271-5d548df86191", "rootTurnId": "01a24351-31c7-7c90-b271-5d548df86191", "items": [], "itemsView": "notLoaded", "status": "failed", "error": {"message": "Your access token could not be refreshed. Please log out and sign in again.", "codexErrorInfo": "unauthorized", "additionalDetails": null, "misalignment": null}, "startedAt": 1796425724, "completedAt": 1796425725, "durationMs": 936}}, "emittedAtMs": 1796425725298}`);
	drainNextTicks();
	assert(test.errors == ["codex turn failed: Your access token could not be refreshed. Please log out and sign in again."]);
	assert(test.replies.length == 0);
	test.expectRetirement("01a24351-30f4-7661-8ad8-ca7112d23de0");
}

@("Codex one-shot cleans up after an RPC start error")
unittest
{
	foreach (method; ["thread/start", "turn/start"])
	{
		auto test = new TestOneShot;
		test.start();
		auto request = method == "thread/start" ? test.connection.takeRequest(method) : test.startTurn();
		JsonRpcResponse error;
		error.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, "start rejected");
		test.connection.respond(request, error);
		drainNextTicks();
		assert(test.errors == ["codex " ~ method ~ " failed: start rejected"]);
		assert(test.replies.length == 0);
		test.expectRetirement(method == "thread/start" ? null : "thread");
	}
}

@("Codex one-shot rejects an interrupted turn")
unittest
{
	auto test = new TestOneShot;
	test.start();
	auto turn = test.startTurn("01a24351-42e0-7103-a11b-bb50d4c84f5a");
	test.connection.respond(turn, oneShotResult(`{"turn":{"id":"01a24351-4366-7652-a402-2c4a606ee66a"}}`));
	test.threadTurnStarted("01a24351-42e0-7103-a11b-bb50d4c84f5a",
		"01a24351-4366-7652-a402-2c4a606ee66a");
	// Received frame from the Codex 0.171.0 interrupt.jsonl spike.
	test.connection.receiveNotification(`{"method": "turn/completed", "params": {"threadId": "01a24351-42e0-7103-a11b-bb50d4c84f5a", "turn": {"id": "01a24351-4366-7652-a402-2c4a606ee66a", "rootTurnId": "01a24351-4366-7652-a402-2c4a606ee66a", "items": [], "itemsView": "notLoaded", "status": "interrupted", "error": null, "startedAt": 1796425728, "completedAt": 1796425728, "durationMs": 1}}, "emittedAtMs": 1796425728874}`);
	drainNextTicks();
	assert(test.errors == ["codex turn was interrupted"] && test.replies.length == 0);
	test.expectRetirement("01a24351-42e0-7103-a11b-bb50d4c84f5a");
}

@("Codex one-shot rejects a completed turn without an agent message")
unittest
{
	auto test = new TestOneShot;
	test.start();
	test.startTurn();
	test.complete();
	assert(test.errors == ["codex turn completed without a reply"] && test.replies.length == 0);
	test.expectRetirement("thread");
}

@("Codex one-shot rejects on owner exit in the middle of a turn")
unittest
{
	import std.algorithm : startsWith;

	auto test = new TestOneShot;
	test.start();
	test.startTurn();
	test.connection.peerDisconnected("fixture transport lost");
	test.server.confirmedExit(7);
	drainNextTicksAndDueTimers();
	assert(test.errors.length == 1 && test.errors[0].startsWith("codex app-server exited with status 7"));
	assert(test.replies.length == 0);
	assert(test.server.state == AppServerProcess.State.dead);
	assert(!test.server.hasThreadRouteForTest("thread"));
	assert(test.connection.sentMessages.length == 0);
}

@("Codex one-shot reports readiness failure without starting a thread")
unittest
{
	auto test = new TestOneShot(true);
	test.connection.takeRequest("initialize");
	test.start();
	assert(test.connection.sentMessages.length == 0);
	test.connection.peerDisconnected("fixture startup lost");
	test.server.confirmedExit(1);
	drainNextTicksAndDueTimers();
	assert(test.errors == ["codex app-server is unavailable: JSON-RPC connection closed: fixture startup lost"]);
	assert(test.replies.length == 0);
	assert(test.server.state == AppServerProcess.State.dead);
	assert(test.connection.sentMessages.length == 0);
}

@("Codex one-shot declines command approval without ending the turn")
unittest
{
	auto test = new TestOneShot;
	test.start();
	test.startTurn();
	test.connection.receive(`{"jsonrpc":"2.0","id":37,"method":"item/commandExecution/requestApproval",`
		~ `"params":{"threadId":"thread","turnId":"turn","itemId":"command","kind":"command","command":"printf x","startedAtMs":0}}`);
	drainNextTicksAndDueTimers();
	assert(test.connection.sentMessages.length == 1);
	auto response = jsonParse!JsonRpcResponse(test.connection.sentMessages[0]);
	test.connection.sentMessages = null;
	assert(response.id == SO.from(37) && !response.isError);
	assert(jsonParse!ApprovalDecision(toJson(response.result)).decision == "decline");
	assert(test.errors.length == 0 && test.replies.length == 0);
	test.complete();
	test.expectRetirement("thread");
}

@("A Codex one-shot keeps its owner alive after the task route is released")
unittest
{
	auto test = new TestOneShot;
	CodexSessionRouteTarget task;
	task.onServerExit = (int) {};
	test.server.registerSessionByTid(1, task);
	test.start();
	test.server.unregisterSessionByTid(1, task.onServerExit);
	assert(test.server.state == AppServerProcess.State.ready);
	test.startTurn();
	test.complete();
	test.expectRetirement("thread");
}
