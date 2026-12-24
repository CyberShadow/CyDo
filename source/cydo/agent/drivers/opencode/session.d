module cydo.agent.drivers.opencode.session;

version (unittest) import cydo.runtime.launch.types : LaunchIsolation, LinuxLaunchRecipe,
	NativeHistoryProfile, testLaunch;
version (unittest) import cydo.runtime.config : AgentDriver;
version (unittest) import cydo.foundation.platform.process : ProcessSpec;
import ae.net.asockets : onNextTick, socketManager;
import ae.utils.promise : Promise, reject, resolve;
import cydo.agent.contract;
import cydo.agent.elicitation : checkedElicitationUrl, ElicitationUnsupported;
import cydo.agent.drivers.opencode.children;
import cydo.agent.drivers.opencode.events;
import cydo.agent.drivers.opencode.history : fetchChildResources, fetchLastRecordId, fetchLatestIdleMessage, fetchSessionHistory, fetchSessionRecords, fetchStepSinceIdle, selectOpencodeUndoCut, opencodeCutDigest, opencodeUndoScopeChanged, OpencodeHistoryTranslator, idleMessageId, OpencodeReplay;
import cydo.agent.drivers.opencode.server;
import cydo.agent.process : AgentProcess, EnvironmentEntry, ExecFailure, SpawnInvocation, ReadinessQueue, TaskSpawnOptions;
import cydo.agent.session;
import cydo.agent.session_output : SessionOutput;
import cydo.domain.policy.permissions;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, JSONPartial, JSONRequired, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import cydo.protocol;
import cydo.runtime.config : ModelSpec, ModelSpecFields, opencodeModelSeparator, validateOpenCodeModelEffort;
import cydo.runtime.launch.sandbox_resolver : cydoBinaryPath;
import cydo.runtime.launch.types : MemoryKill, ProcessLaunch;
import std.algorithm.searching : canFind, find;
import std.array : join;
import std.base64 : Base64;
import std.conv : to;
import std.exception : enforce;
import std.file : mkdirRecurse, remove;
import std.path : buildPath;
import std.stdio : File;
import std.string : endsWith, startsWith, strip;
import std.typecons : Nullable;
import std.uuid : randomUUID;

package enum opencodeTestedVersion = "2.5.1";
private enum cydoMcpName = "mcp__cydo_";
private enum mcpStatusChangedEvent = "mcp.status.changed";

private struct LocalMcp
{
	string type = "local";
	string[] command;
	string[string] environment;
	bool codemode = false;
	static struct Timeout { uint execution = int.max; }
	Timeout timeout;
}

private struct OneShotAgent
{
	string mode = "primary";
	PermissionRule[] permissions = [PermissionRule("*", "*", "deny")];
}

private struct OpenCodeConfig
{
	@JSONOptional string[] instructions;
	static struct Mcp { @JSONOptional LocalMcp[string] servers; }
	@JSONOptional Mcp mcp;
	@JSONOptional PermissionRule[] permissions;
	@JSONOptional PermissionRule[] policies;
	@JSONOptional OneShotAgent[string] agents;
	string update = "disable";
}

private OpenCodeConfig sessionConfig(int tid, const ref SessionConfig config, string instructions)
{
	OpenCodeConfig generated;
	generated.instructions = [instructions];
	// tool/mcp.ts and tool/runtime.ts join the server and tool names with "_".
	generated.mcp.servers = [cydoMcpName: LocalMcp(command: [cydoBinaryPath, "mcp-server"], environment: [
		"CYDO_TID": tid.to!string,
		"CYDO_SOCKET": config.mcpSocketPath,
		"CYDO_TOOL_PLACEHOLDERS": toJson(config.toolPlaceholders),
		"CYDO_INCLUDE_TOOLS": config.includeTools.join(","),
		"CYDO_MCP_ALLOW_EMPTY_CALL_ID": "1",
	])];
	generated.permissions = [
		PermissionRule("*", "*", "ask"),
		PermissionRule("mcp__cydo__*", "*", "allow"),
		PermissionRule("question", "*", "deny"),
	];
	generated.policies = [PermissionRule("experimental.permission.save", "*", "deny")];
	if (!config.allowNativeSubagents)
		generated.permissions ~= PermissionRule("subagent", "*", "deny");
	return generated;
}

private string permissionMode(string policy)
{
	return policy.length ? policy : "default";
}

@("OpenCode reports the default permission mode when no policy is configured")
unittest
{
	assert(permissionMode(null) == "default");
	assert(permissionMode("allow") == "allow");
}

private SpawnInvocation command(ProcessLaunch launch, string[] arguments,
	EnvironmentEntry[] driverEnv = null)
{
	auto exe = launch.executablePath.length ? launch.executablePath : launch.requestedExecutable;
	return SpawnInvocation.forTask(launch, [exe] ~ arguments,
		TaskSpawnOptions(memoryScopeSlice: launch.sandbox.agentScope.isNull ? null : launch.sandbox.agentScope.get.host.slice,
			driverEnv: driverEnv));
}

private string parseVersion(string output)
{
	import std.regex : ctRegex, matchFirst;

	auto match = output.strip.matchFirst(ctRegex!("^opencode v([0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\\+[0-9A-Za-z.-]+)?)$"));
	enforce(!match.empty, "Unexpected OpenCode version output: " ~ output);
	return match[1];
}

package Promise!string probeOpencodeVersion(ProcessLaunch launch)
{
	auto result = new Promise!string;
	try
	{
		auto child = new AgentProcess(command(launch, ["--version"]), noStdin: true, logName: "opencode-version");
		string stdout, stderr;
		child.onStdoutLine = (line) { stdout ~= line ~ "\n"; };
		child.onStderrLine = (line) { stderr ~= line ~ "\n"; };
		child.onExit = (status) {
			try
			{
				enforce(status == 0, "OpenCode version probe failed: " ~ stderr);
				result.fulfill(parseVersion(stdout));
			}
			catch (Exception e)
				result.reject(e);
		};
	}
	catch (Exception e)
		result.reject(e);
	return result;
}

version (linux)
private void writeInstructions(string path, string content)
{
	import core.sys.posix.fcntl : open, O_CREAT, O_EXCL, O_WRONLY, O_CLOEXEC;
	import core.sys.posix.sys.stat : S_IRUSR, S_IWUSR;
	import std.exception : errnoEnforce;
	import std.string : toStringz;

	auto fd = open(path.toStringz, O_CLOEXEC | O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR);
	errnoEnforce(fd >= 0, "Create OpenCode instructions " ~ path);
	scope (failure) remove(path);
	File file;
	file.fdopen(fd, "wb");
	file.rawWrite(content);
	file.close();
}
else version (Windows)
private void writeInstructions(string path, string content)
{
	throw new Exception("OpenCode agent driver is unsupported on Windows");
}

private string serverPassword()
{
	ubyte[32] bytes;
	auto random = File("/dev/urandom", "rb");
	enforce(random.rawRead(bytes[]).length == bytes.length, "Read OpenCode server password");
	return Base64.encode(bytes[]).idup;
}

private ModelRef nativeModel(string model, string effort)
{
	auto separator = opencodeModelSeparator(model);
	return ModelRef(model[0 .. separator], model[separator + 1 .. $], effort);
}

private ModelRef normalizeNativeModel(ModelRef model)
{
	// OpenCode projects an omitted effort as the default variant.
	if (model.variant == "default")
		model.variant = null;
	return model;
}

private struct ModelRequest { ModelRef model; }
private struct ModelChangeSource { ModelRequest request; ushort status; }

@JSONPartial package struct EventScopeEnvelope
{
	@JSONRequired string id;
	@JSONRequired string type;
	@JSONRequired JSONFragment data;
}

private bool executionTerminal(string type)
{
	return type == "session.execution.succeeded" || type == "session.execution.failed"
		|| type == "session.execution.interrupted";
}

private EventScopeEnvelope decodeEventScope(string raw)
{
	try
		return jsonParse!EventScopeEnvelope(raw);
	catch (Exception error)
		throw new Exception(error.msg ~ " — " ~ raw);
}

private string eventSessionId(ref const EventScopeEnvelope event)
{
	@JSONPartial static struct Scope { @JSONRequired string sessionID; }
	@JSONPartial static struct Form { @JSONRequired Scope form; }
	@JSONPartial static struct Job { @JSONRequired Scope info; }
	@JSONPartial static struct ShellInfo { @JSONRequired Scope metadata; }
	@JSONPartial static struct Shell { @JSONRequired ShellInfo info; }
	string id;
	auto data = event.data.json;
	auto type = event.type;
	if (type == "form.created")
		id = jsonParse!Form(data).form.sessionID;
	else if (type == "experimental.job.updated")
		id = jsonParse!Job(data).info.sessionID;
	else if (type == "shell.created")
		id = jsonParse!Shell(data).info.metadata.sessionID;
	else if (type.startsWith("session.") || type.startsWith("permission.") || type.startsWith("form."))
		id = jsonParse!Scope(data).sessionID;
	return id;
}

private void requireEventSession(ref const EventScopeEnvelope event, OpencodeSessionFold fold)
{
	auto type = event.type;
	if (type == "shell.exited" || type == "shell.deleted")
	{
		auto shell = readJsonDiscriminator(event.data.json, "id");
		enforce(fold.ownsShell(shell), "OpenCode " ~ type ~ " belongs to unknown shell " ~ shell);
		return;
	}
	auto id = eventSessionId(event);
	enforce(!id.length || id == fold.sessionId || (id == "global" && type.startsWith("form.")),
		"OpenCode " ~ type ~ " belongs to session " ~ id ~ ", expected " ~ fold.sessionId);
}

private string formCancelPath(const ref FormCreatedData form)
{
	return "/api/session/" ~ form.form.sessionID ~ "/form/" ~ form.form.id;
}

package struct PermissionNotFound
{
	@JSONRequired @JSONName("_tag") string tag;
	@JSONRequired @JSONName("requestID") string id;
	@JSONRequired string message;
}

private struct FormAlreadySettled
{
	@JSONRequired @JSONName("_tag") string tag;
	@JSONRequired string id;
	@JSONRequired string message;
}

package bool isStaleSettlement(T)(Exception error, ushort status, string tag, string id)
{
	auto http = cast(OpencodeHttpException) error;
	if (!http || http.statusCode != status)
		return false;
	try
	{
		auto body = jsonParse!T(http.responseBody);
		return body.tag == tag && body.id == id;
	}
	catch (Exception)
		return false;
}

package bool isMissingSession(Exception error, string id)
{
	static struct SessionNotFound
	{
		@JSONRequired @JSONName("_tag") string tag;
		@JSONRequired @JSONName("sessionID") string id;
		@JSONRequired string message;
	}
	return isStaleSettlement!SessionNotFound(error, 404, "SessionNotFoundError", id);
}

private bool oneShotSucceeded(TurnResultEvent terminal)
{
	return terminal.end_reason == TurnEndReason.completed && !terminal.is_error;
}

private struct CreateSession
{
	LocationRef location;
	@JSONOptional Nullable!ModelRef model;
	@JSONOptional string agent;
}

// The public session record has location, timestamps and other view data.
@JSONPartial
private struct NativeSession
{
	@JSONRequired string id;
	@JSONOptional ModelRef model;
	@JSONOptional SessionRevertInfo revert;
}

private struct NativeSessionResponse
{
	@JSONRequired NativeSession data;
}

static assert(isOwnedJson!NativeSession && isOwnedJson!NativeSessionResponse);

package struct PromptFile { string uri; }
package struct CydoSource { string source; @JSONOptional string correlation_id; }
package struct CydoMetadata { CydoSource cydo; }
package struct Prompt
{
	string id;
	string text;
	@JSONOptional PromptFile[] files;
	CydoMetadata metadata;
	string delivery = "steer";
}

package Prompt userPrompt(const(ContentBlock)[] content, MessageSource source, string correlation = null)
{
	Prompt prompt;
	prompt.id = "msg_" ~ randomUUID().toString();
	prompt.text = extractContentText(content);
	prompt.metadata = CydoMetadata(CydoSource(source.to!string, correlation));
	foreach (ref block; content)
		if (block.type == "image")
			prompt.files ~= PromptFile("data:" ~ block.media_type ~ ";base64," ~ block.data);
	return prompt;
}

private class NativeServer
{
	OpencodeServerLease lease;
	OpencodeHttpClient client, waitClient;
	OpencodeEventSubscription events;
	void delegate(string reason) onFailure;
	void delegate(int status) onExit;

	this()
	{
		lease = new OpencodeServerLease;
		events = new OpencodeEventSubscription;
	}

	// Waiting for execution must leave the main client free to answer native requests.
	Promise!void waitForIdle(string id)
	{
		if (!waitClient)
			waitClient = client.independent();
		return waitClient.request("POST", "/api/experimental/session/" ~ id ~ "/wait")
			.then((response) {
				enforce(response.status == 204, "OpenCode idle wait expected HTTP 204");
			});
	}

	// A null event list opens only the HTTP client.
	void start(ProcessLaunch launch, OpenCodeConfig config, const(string)[] eventTypes = subscribedEventTypes)
	{
		auto password = serverPassword();
		EnvironmentEntry[] overrides = [
			EnvironmentEntry("OPENCODE_PASSWORD", password),
			EnvironmentEntry("OPENCODE_CONFIG_CONTENT", toJson(config)),
			EnvironmentEntry("OPENCODE_DISABLE_AUTOUPDATE", "1"),
		];

		lease.onReady = (url) {
			try
			{
				client = new OpencodeHttpClient(url, password);
				if (eventTypes !is null)
					events.connect(url, password, eventTypes);
				else
					events.onConnected(null);
			}
			catch (Exception error)
				onFailure(error.msg);
		};
		lease.onReadyError = (reason) { onFailure(reason); };
		events.onStartupError = (reason) { onFailure(reason); };
		events.onStreamError = (reason) { onFailure(reason); };
		lease.onExit = (status) {
			events.markProcessExited();
			events.close();
			closeClients();
			onExit(status);
		};
		lease.start(command(launch, ["serve", "--stdio", "--port", "0"], overrides));
	}

	void close()
	{
		events.close();
		closeClients();
		lease.close();
	}

	private void closeClients()
	{
		if (waitClient)
			waitClient.close();
		if (client)
			client.close();
	}
}

package Promise!DriverHistory readPassiveOpencodeHistory(DriverHistoryLaunch historyLaunch, string id, HistoryTarget target)
{
	auto launch = historyLaunch.processLaunch;
	auto result = new Promise!DriverHistory;
	auto worker = new NativeServer;
	DriverHistory replay;
	Exception failure;
	bool loaded;
	worker.onFailure = (reason) { failure = new Exception(reason); worker.close(); };
	worker.onExit = (status) {
		if (failure)
			result.reject(failure);
		else if (!loaded || status != 0)
			result.reject(new Exception("OpenCode history worker exited before completion"));
		else
			result.fulfill(replay);
	};
	worker.events.onConnected = (string) {
		resolve().then(() {
			auto historyId = target.isSession ? id : target.id;
			return fetchSessionHistory(worker.client, historyId, 200, !target.isSession).then((OpencodeReplay history) {
				if (!target.isSession)
				{
					replay = DriverHistory(history.rows);
					return resolve();
				}
				auto init = SessionInitEvent(session_id: historyId, cwd: launch.workDir,
					permission_mode: permissionMode(historyLaunch.sessionConfig.permissions.policy), agent: "opencode");
				return worker.client.request("GET", "/api/session/" ~ historyId).then((response) {
					auto native = jsonParse!NativeSessionResponse(response.responseBody).data;
					enforce(native.id == historyId, "OpenCode returned a different history session");
					init.model = native.model.id.length ? native.model.providerID ~ "/" ~ native.model.id : null;
					replay = DriverHistory([TranslatedEvent(toJson(init), response.responseBody)] ~ history.rows);
					return fetchChildResources(worker.client, id).then((children) { replay.resources = children; });
				});
			});
		}).then({
			loaded = true;
			worker.close();
		}).except((Exception error) {
			if (!target.isSession && isMissingSession(error, target.id))
			{
				replay = DriverHistory(missingResource: true);
				loaded = true;
			}
			else
				failure = error;
			worker.close();
		}).ignoreResult();
	};
	try
		worker.start(launch, OpenCodeConfig.init, null);
	catch (Exception e)
		result.reject(e);
	return result;
}

private Promise!string forkOpencodeHistory(OpencodeHttpClient client, string id, HistoryBoundary boundary)
{
	static struct ForkRequest { @JSONOptional string before; }

	Promise!string fork(string before)
	{
		return client.request("POST", "/api/session/" ~ id ~ "/fork", toJson(ForkRequest(before)))
			.then((response) => jsonParse!NativeSessionResponse(response.responseBody).data.id);
	}

	return resolve().then(() {
		if (boundary.kind == HistoryBoundaryKind.user || !boundary.anchor.length)
			return fork(boundary.anchor);
		return fetchSessionRecords(client, id).then((OwnedJSONFragment[] records) {
			enforce(boundary.anchor.startsWith("through:"), "Invalid OpenCode turn boundary");
			foreach (index, record; records)
				if (idleMessageId(record.json) == boundary.anchor["through:".length .. $])
					return fork(index + 1 == records.length ? null
						: readJsonDiscriminator(records[index + 1].json, "id"));
			throw new Exception("OpenCode could not find the fork turn boundary");
		});
	});
}

private Promise!T runPassiveOpencodeOperation(T)(ProcessLaunch launch, string operation,
	Promise!T delegate(OpencodeHttpClient) run)
{
	auto result = new Promise!T;
	auto worker = new NativeServer;
	T value;
	bool completed;
	Exception failure;
	worker.onFailure = (reason) { failure = new Exception(reason); worker.close(); };
	worker.onExit = (status) {
		if (failure)
			result.reject(failure);
		else if (!completed || status != 0)
			result.reject(new Exception("OpenCode " ~ operation ~ " worker exited before completion"));
		else
			result.fulfill(value);
	};
	worker.events.onConnected = (string url) {
		resolve().then(() => run(worker.client)).then((T loaded) {
			value = loaded;
			completed = true;
			worker.close();
		}, (Exception error) {
			failure = error;
			worker.close();
		}).ignoreResult();
	};
	try
		worker.start(launch, OpenCodeConfig.init, null);
	catch (Exception error)
		result.reject(error);
	return result;
}

package Promise!string coldForkOpencodeHistory(ProcessLaunch launch, string id, HistoryBoundary boundary)
{
	return runPassiveOpencodeOperation!string(launch, "fork", client => forkOpencodeHistory(client, id, boundary));
}

package Promise!(OwnedJSONFragment[]) coldReadOpencodeRecords(ProcessLaunch launch, string id)
{
	return runPassiveOpencodeOperation!(OwnedJSONFragment[])(launch, "history", client => fetchSessionRecords(client, id));
}

package Promise!string opencodeOneShot(ProcessLaunch launch, ModelSpec spec, string text)
{
	try
		validateOpenCodeModelEffort(spec.model, spec.effort);
	catch (Exception error)
		return reject!string(error);

	auto result = new Promise!string;
	auto worker = new NativeServer;
	string sessionPath;
	OpencodeSessionFold fold;
	string answer;
	Exception failure;
	bool deleting;
	void finish(Exception error = null)
	{
		if (deleting)
			return;
		deleting = true;
		failure = error;
		if (sessionPath.length && worker.lease.alive)
			resolve().then(() => worker.client.request("DELETE", sessionPath))
				.then((response) { worker.close(); }).except((Exception cleanupError) {
					if (failure is null)
						failure = cleanupError;
					worker.close();
				}).ignoreResult();
		else
			worker.close();
	}
	worker.onFailure = (reason) { finish(new Exception(reason)); };
	worker.onExit = (status) {
		if (failure)
			result.reject(failure);
		else if (!deleting || status != 0)
			result.reject(new Exception("OpenCode one-shot exited before completion"));
		else
			result.fulfill(answer);
	};
	string createdId;
	worker.events.onEvent = (raw) {
		resolve().then({
			if (deleting)
				return;
			auto event = decodeEventScope(raw);
			if (fold is null && event.type == "session.created")
			{
				auto id = decodeSessionCreatedEvent(raw).data.sessionID;
				enforce(!createdId.length || createdId == id,
					"OpenCode received session.created for another one-shot session");
				createdId = id;
				return;
			}
			enforce(fold !is null, "OpenCode one-shot event before session creation: " ~ raw);
			try
				requireEventSession(event, fold);
			catch (Exception error)
				throw new Exception(error.msg ~ ": " ~ raw);
			enforce(!requiresNativeReply(event.type), "OpenCode one-shot cannot answer native request: " ~ raw);
			foreach (row; fold.fold(raw))
			{
				auto kind = translatedEventHead(row.translated).type;
				enforce(kind != "agent/unrecognized", "Unrecognized OpenCode one-shot event: " ~ raw);
				if (kind != "turn/result")
					continue;
				auto terminal = translatedEventAs!TurnResultEvent(row.translated);
				enforce(oneShotSucceeded(terminal), "OpenCode one-shot execution ended: " ~ terminal.subtype);
				fetchSessionHistory(worker.client, fold.sessionId).then((OpencodeReplay replay) {
					foreach (entry; replay.rows)
						if (translatedEventHead(entry.translated).type == "turn/result")
							answer = translatedEventAs!TurnResultEvent(entry.translated).result;
					finish();
				}).except(&finish).ignoreResult();
			}
		}).except(&finish).ignoreResult();
	};
	worker.events.onConnected = (string) {
		resolve().then({
			CreateSession create;
			create.location.directory = launch.workDir;
			create.agent = "cydo-oneshot";
			if (spec.model.length)
				create.model = nativeModel(spec.model, spec.effort);
			return worker.client.postJson!NativeSessionResponse("/api/session", create);
		}).then((NativeSessionResponse response) {
			sessionPath = "/api/session/" ~ response.data.id;
			enforce(!createdId.length || createdId == response.data.id,
				"OpenCode one-shot session.created did not match the created session");
			fold = new OpencodeSessionFold(response.data.id);
			auto prompt = userPrompt([ContentBlock("text", text)], MessageSource.harness);
			return worker.client.request("POST", sessionPath ~ "/prompt", toJson(prompt));
		}).except(&finish).ignoreResult();
	};
	try
		worker.start(launch, OpenCodeConfig(agents: ["cydo-oneshot": OneShotAgent.init]));
	catch (Exception error)
		result.reject(error);
	return result;
}

package mixin template OpencodeRouteIo()
{
	import core.lifetime : move;
	import ae.utils.vec : Vec;

	private string[string] permissions_;
	private ToolAdmissionCancellation[string] permitting_;
	private ToolAdmission toolAdmission_;
	private void delegate(string) withdraw_;
	private Promise!string delegate(PermissionPrompt, PermissionEscalation) requestPermission_;
	private ToolCallRuling delegate(ToolPermissionRequest) preTool_;

	private class Submission
	{
		Prompt prompt;
		string correlation;
		Exception delegate() decide;
		Promise!AgentSubmissionReceipt receipt;
		SessionOutput.Barrier barrier;
		bool echoSeen;
	}
	private Vec!Submission queued_;
	private Submission posted_;

	private Promise!AgentSubmissionReceipt queueSubmission(const(ContentBlock)[] content,
		string correlation, Exception delegate() decide, MessageSource source)
	{
		auto submission = new Submission;
		submission.receipt = new Promise!AgentSubmissionReceipt;
		submission.prompt = userPrompt(content, source, routeCorrelation(correlation));
		submission.correlation = correlation;
		submission.decide = decide;
		readiness_.wait({
			queued_ ~= submission;
			output_.whenIdle(onLeaseIdle);
		}, (Exception error) { submission.receipt.reject(error); });
		return submission.receipt;
	}

	private void observeEcho(ref const EventScopeEnvelope event)
	{
		if (posted_ && event.type == "session.inbox.enqueued"
			&& readJsonDiscriminator(event.data.json, "inboxID") == posted_.prompt.id)
			posted_.echoSeen = true;
	}

	private void dispatchSubmission()
	{
		auto submission = posted_ = queued_.front;
		queued_.popFront();
		submission.barrier = new SessionOutput.Barrier;
		output_.hold(submission.barrier);
		resolve().then(() => client.request("POST", path ~ "/prompt", toJson(submission.prompt)))
			.then((response) {
				try
				{
					enforce(response.status == 200, "OpenCode prompt admission expected HTTP 200");
					auto admission = jsonParse!InboxAdmission(response.responseBody).data;
					enforce(admission.id == submission.prompt.id && admission.sessionID == id_
						&& admission.type == "user", "OpenCode returned a mismatched prompt admission");
					validateInboxDelivery(admission.delivery);
					jsonParse!InboxUserPayload(admission.payload.json);
				}
				catch (Exception error)
				{
					settleSubmission(submission, error, true);
					return;
				}
				settleSubmission(submission, null, false);
			}, (Exception error) {
				settleSubmission(submission, error, !cast(OpencodeHttpException) error || submission.echoSeen);
			}).ignoreResult();
	}

	private void settleSubmission(Submission submission, Exception refusal, bool lost)
	{
		if (posted_ !is submission)
			return;
		posted_ = null;
		auto id = submission.prompt.id;
		if (lost)
			fail(refusal.msg);
		if (!refusal)
		{
			try
				refusal = submission.decide();
			catch (Exception error)
				refusal = error;
			fold_.expectEcho(id, refusal ? null : submission.correlation);
		}
		else if (submission.echoSeen)
			fold_.expectEcho(id, null);
		else
			fold_.forbidEcho(id);
		if (refusal)
			submission.receipt.reject(refusal);
		else
			submission.receipt.fulfill(AgentSubmissionReceipt.appServerAccepted);
		output_.commit(submission.barrier);
		output_.whenIdle(onLeaseIdle);
	}

	private void rejectQueued(Exception reason)
	{
		auto queued = move(queued_);
		foreach (submission; queued[])
			submission.receipt.reject(reason);
	}

	private void askPermission(const ref PermissionAskedData request, string raw)
	{
		if (!permissionsAttached)
			return;
		enforce(!request.source.isNull, "OpenCode permission has no tool source");
		auto callId = request.source.get.id;
		auto id = request.id;
		auto tool = fold_.openTool(callId);
		enforce(tool !is null, "OpenCode permission refers to an unknown tool " ~ callId);
		auto ruling = preTool_(ToolPermissionRequest(callId, tool.name, JSONFragment(tool.input.json)));
		const cydoTool = tool.toolServer == "cydo";
		void reply(bool allow)
		{
			resolve().then({
				if (id !in permissions_)
					return resolve();
				if (!allow || cydoTool || toolAdmission_ is null)
					return sendPermissionReply(id, allow);
				auto cancellation = new ToolAdmissionCancellation;
				permitting_[id] = cancellation;
				return admitTool(ToolAdmissionRequest(callId, null, cancellation)).then({
					if (id !in permissions_)
						return resolve();
					permitting_.remove(id);
					if (inputClosed || !cancellation.maySend())
					{
						cancellation.cancel();
						return sendPermissionReply(id, false);
					}
					return sendPermissionReply(id, true);
				}, (Exception) {
					permitting_.remove(id);
					return id in permissions_ ? sendPermissionReply(id, false) : resolve();
				});
			}).except((Exception error) {
				if (isStaleSettlement!PermissionNotFound(error, 404, "PermissionNotFoundError", id))
					withdrawPermission(id);
				else
					failRequest(error, raw);
			}).ignoreResult();
		}
		permissions_[id] = callId;
		final switch (ruling.decision)
		{
		case ToolCallDecision.allow:
			reply(true);
			break;
		case ToolCallDecision.deny:
			reply(false);
			break;
		case ToolCallDecision.ask:
		case ToolCallDecision.classifier:
			auto prompt = PermissionPrompt(callId, tool.name, tool.input,
				request.message, tool.toolServer, tool.toolSource, allowForSession: false, denyReason: false);
			resolve().then(() => id in permissions_
				? requestPermission_(prompt, PermissionEscalation.policyAsk) : resolve(cast(string) null))
				.then((decisionJson) {
					@JSONPartial static struct Decision { string behavior; }
					if (id in permissions_)
						reply(jsonParse!Decision(decisionJson).behavior == "allow");
				}).except((Exception error) { if (id in permissions_) failRequest(error, raw); }).ignoreResult();
			break;
		}
	}

	private Promise!void sendPermissionReply(string id, bool allow)
	{
		struct Reply { string decision; }
		return client.request("POST", path ~ "/permission/" ~ id ~ "/reply",
			toJson(Reply(allow ? "once" : "reject"))).then((HttpJsonResponse) {});
	}

	private void withdrawPermission(string id)
	{
		if (auto callId = id in permissions_)
		{
			auto toolUseId = *callId;
			permissions_.remove(id);
			if (auto admitting = id in permitting_)
			{
				auto request = *admitting;
				permitting_.remove(id);
				request.cancel();
			}
			if (withdraw_)
				withdraw_(toolUseId);
		}
	}

	@property void onToolPermissionRequest(Promise!string delegate(PermissionPrompt, PermissionEscalation) callback)
	{
		requestPermission_ = callback;
	}
	@property void onToolPermissionRequestWithdrawn(void delegate(string) callback) { withdraw_ = callback; }
	@property void onPreToolUse(ToolCallRuling delegate(ToolPermissionRequest) callback) { preTool_ = callback; }
	@property void onToolAdmission(ToolAdmission callback) { toolAdmission_ = callback; }
	Promise!void admitTool(ToolAdmissionRequest request)
	{
		return toolAdmission_ is null ? resolve() : toolAdmission_(request);
	}

	private void markGatedStart(ref TranslatedEvent row)
	{
		if (translatedEventHead(row.translated).type == "item/started")
		{
			auto item = translatedEventAs!ItemStartedEvent(row.translated);
			row.toolStartRequiresAdmission = item.item_type == "tool_use"
				&& item.tool_server != "cydo" && item.name != "cd";
		}
	}
}

@JSONPartial private struct ContextUsageResponse
{
	@JSONPartial struct Window
	{
		@JSONRequired int measured, limit;
		@JSONOptional int compactionTrigger;
	}

	@JSONPartial struct Usage
	{
		@JSONRequired long throughSeq;
		@JSONRequired Window window;
	}

	@JSONRequired Usage data;
}

private McpStatusReply parseMcpStatus(string raw)
{
	@JSONPartial static struct Status
	{
		@JSONRequired string status;
		@JSONOptional string error;
	}
	@JSONPartial static struct Row
	{
		@JSONRequired string name;
		@JSONRequired Status status;
	}
	@JSONPartial static struct Response
	{
		@JSONRequired Row[] data;
	}
	McpStatusReply reply;
	reply.source = OwnedJSONFragment(raw);
	foreach (row; jsonParse!Response(raw).data)
	{
		McpServerState state;
		with (McpServerState)
			switch (row.status.status)
			{
				case "connected": state = connected; break;
				case "pending": state = pending; break;
				case "failed": state = failed; break;
				case "needs_auth": state = needs_auth; break;
				case "disabled": state = disabled; break;
				default: state = unknown; break;
			}
		reply.servers ~= McpServerStatus(name: row.name, state: state, native_status: row.status.status,
			error: row.status.error, reserved: row.name == cydoMcpName);
	}
	return reply;
}

final class OpencodeSession : McpStatusSession, NativeHistoryMutationSession, DeferredProcessSession, PermissionPromptSession, ReceiptDecisionSession, LiveSwitchSession, ToolAdmissionSession, AgentDialogSession
{
	mixin OpenedModelReport;

	mixin OpencodeRouteIo;
	private @property OpencodeHttpClient client() { return server_.client; }
	private @property auto onLeaseIdle() { return &onOutputIdle; }
	private @property bool permissionsAttached() { return true; }
	private static string routeCorrelation(string) { return null; }

	private NativeServer server_;
	private OpencodeSessionFold fold_;
	private OpencodeChild[string] children_;
	private bool[string] forkedSessions_;
	private struct OpencodeRevert
	{
		string messageID;
		OwnedJSONFragment[] kept;
		bool committed;
		Promise!void folded;
		void delegate() transcriptChanged;
		Promise!void delegate() refreshInbox;
	}
	private import std.traits : FieldNameTuple;
	static foreach (field; FieldNameTuple!OpencodeRevert)
		static if (field != "folded" && field != "transcriptChanged" && field != "refreshInbox")
			static assert(isOwnedJson!(typeof(__traits(getMember, OpencodeRevert, field))));
	private OpencodeRevert[string] revertInFlight_;
	private void delegate() nativeIdleChanged_;
	private bool lastNativeIdle_, lastNativeTreeIdle_;
	private bool[string] unroutedShells_;
	private OpencodeRunHost runHost_;
	private bool delegate(ref ResourceDiscovery) resourceDiscovered_;
	private SessionOutput output_;
	private SessionOutput.Barrier pauseOutput_;
	private SessionEnding ending_;
	private LiveSwitchStateObserver state_;
	private ReadinessQueue readiness_;
	private string id_, createdId_, instructions_, failure_, version_;
	private string directory_;
	private void delegate() mcpStatusChanged_;
	// Init and the transcript at open or at the last committed root revert.
	private TranslatedEvent[] openingHistory_;
	private ModelRef model_;
	private ModelSpec freshDefault_;
	private bool awaitingFreshDefaultStep_;
	private void delegate() workerSpawned_, abandoned_, reaped_, heldReaped_;
	private void delegate(int) exited_;
	private void delegate(string) started_, persisted_, stderr_;
	private bool opening_ = true;
	private bool switching_;
	private bool draining_;
	private bool interruptPending_;
	private struct PendingForm
	{
		string directory;
		string raw;
		bool duringTool;
		bool shown;
		bool replying;
		bool cancelling;
	}
	private PendingForm[string] forms_;
	private bool formsEnding_;
	private bool[string][string] runningTools_;
	private void delegate(AgentDialog) dialogRequested_;
	private void delegate(string) dialogSettled_;
	private void delegate(string, string) dialogRejected_;

	private bool closing_;
	private bool eofStarted_, eofObserved_;
	private string eofIdleId_;
	private bool[string] foldedIdleIds_;
	private string[] openingFrames_;
	private bool terminated_;
	private ulong contextUsageEpoch_;
	private long contextUsageThroughSeq_;

	private Promise!void leaseExited_;

	package @property Promise!void leaseExited() { return leaseExited_; }

	private this()
	{
		output_ = new SessionOutput;
		output_.onQueueSettled = () => state_.update(inputState, modelChangeAdmissible());
		server_ = new NativeServer;
		runHost_ = new OpencodeRunHost(&interruptSession);
		leaseExited_ = new Promise!void;
	}

	this(int tid, string resumeId, ProcessLaunch launch, SessionConfig config,
		Promise!string delegate(ProcessLaunch) versionFor)
	{
		this();
		directory_ = launch.workDir;
		server_.onFailure = &fail;
		server_.onExit = &processExited;
		server_.lease.onStderr = (line) { if (stderr_) stderr_(line); };
		server_.lease.onUnexpectedStdout = &unexpectedStdout;
		server_.events.onEvent = &receiveEvent;
		server_.events.onConnected = (string) { openSession(resumeId, launch.workDir, config); };
		onNextTick(socketManager, {
			if (ending_.begun)
				return;
			try
			{
				auto overlay = buildPath(launch.nativeHistoryProfile.root, "opencode", "cydo");
				mkdirRecurse(overlay);
				auto instructions = buildPath(overlay, randomUUID().toString() ~ ".txt");
				writeInstructions(instructions, config.appendSystemPrompt);
				instructions_ = instructions;
				server_.start(launch, sessionConfig(tid, config, instructions_), subscribedEventTypes ~ mcpStatusChangedEvent);
				process.onReaped = { if (reaped_) reaped_(); };
				process.onHeldReaped = { if (heldReaped_) heldReaped_(); };
				process.onStateChanged = &announceState;
				announceState();
				process.whenLaunchSettled(&announceState);
				if (workerSpawned_)
					workerSpawned_();
				versionFor(launch).then((actual) {
					version_ = actual;
					// The package version probe has no position in the native stream.
					if (actual != opencodeTestedVersion && !ending_.begun)
						output_.publish(TranslatedEvent(toJson(AgentNoticeEvent(
							severity: TaskDiagnosticSeverity.warning, subject: "Untested OpenCode version",
							body: "CyDo tested OpenCode " ~ opencodeTestedVersion ~ ". Running " ~ actual ~ ".")),
							toJson(actual)));
				}, (Exception error) { if (!closing_ && stderr_) stderr_(error.msg); }).ignoreResult();
			}
			catch (Exception error)
				fail(error.msg);
		});
	}

	private void unexpectedStdout(string line)
	{
		output_.sequence({
			output_.publish(TranslatedEvent(makeUnrecognizedEvent("Unexpected OpenCode server stdout"), line));
		});
	}

	private @property AgentProcess process() { return server_.lease.process; }
	private @property string path() const { return "/api/session/" ~ id_; }

	private void openSession(string resumeId, string directory, SessionConfig config)
	{
		CreateSession create;
		resolve().then({
			create.location.directory = directory;
			validateOpenCodeModelEffort(config.model, config.effort);
			if (config.model.length)
				create.model = nativeModel(config.model, config.effort);
			return resumeId.length
				? server_.client.request("GET", "/api/session/" ~ resumeId)
				: server_.client.request("POST", "/api/session", toJson(create));
		}).then((response) {
			auto raw = response.responseBody;
			auto data = jsonParse!NativeSessionResponse(raw).data;
			data.model = normalizeNativeModel(data.model);
			if (ending_.begun)
				return resolve();
			// An omitted selection on resume keeps the saved native model.
			auto selection = create.model.get(ModelRef.init);
			const changesModel = resumeId.length && selection.id.length && selection != data.model;
			auto modelRequest = ModelRequest(selection);
			auto selected = changesModel
				? server_.client.request("POST", "/api/session/" ~ data.id ~ "/model",
					toJson(modelRequest)).then((HttpJsonResponse reply) {
						data.model = selection;
						raw = toJson(ModelChangeSource(modelRequest, reply.status));
					})
				: resolve();
			return selected.then({
				// Take the replay before any resumed submission can reach OpenCode.
				auto modelCut = data.model.id.length ? null : data.revert.messageID;
				return resumeId.length ? fetchSessionHistory(server_.client, data.id, modelCut: modelCut)
					: resolve(OpencodeReplay.init);
			}).then((OpencodeReplay replay) {
				if (ending_.begun)
					return resolve();
				if (changesModel && normalizeNativeModel(replay.lastModel) == normalizeNativeModel(selection)
					&& readJsonDiscriminator(replay.lastModelSource, "type") == "model-switched")
					raw = replay.lastModelSource;
				enforce(!createdId_.length || createdId_ == data.id,
					"OpenCode session.created did not match the created session");
				auto inbox = resumeId.length ? server_.client.request("GET", "/api/session/" ~ data.id ~ "/inbox")
					: resolve(HttpJsonResponse.init);
				return inbox.then((inboxResponse) {
					if (ending_.begun)
						return resolve();
					auto resources = resumeId.length
						? fetchChildResources(server_.client, data.id) : resolve(cast(ResourceDiscovery[]) null);
					return resources.then((ResourceDiscovery[] children) {
						OwnedJSONFragment[][string] childInboxes;
						string[string] childWindows;
						bool[string] childSteps;
						auto seeded = resolve();
						Promise!void seedChild(Promise!void previous, string childId)
						{
							return previous.then(() => server_.client.requestJson!InboxResponse("GET",
								"/api/session/" ~ childId ~ "/inbox")).then((snapshot) {
								childInboxes[childId] = snapshot.data;
								return fetchLastRecordId(server_.client, childId);
							}).then((watermark) {
								childWindows[childId] = watermark;
								return fetchStepSinceIdle(server_.client, childId);
							}).then((stepSinceIdle) { childSteps[childId] = stepSinceIdle; });
						}
						foreach (child; children)
							seeded = seedChild(seeded, child.resource.id);
						return seeded.then({
							if (ending_.begun)
								return resolve();
							return finishOpening(data, raw, directory, config, replay, inboxResponse.responseBody, children, childInboxes, childWindows, childSteps, resumeId.length != 0);
						});
					});
				});
			});
		}).except((Exception error) { failRequest(error); }).ignoreResult();
	}

	private Promise!void finishOpening(NativeSession data, string raw, string directory, SessionConfig config,
		OpencodeReplay replay, string inboxRaw, ResourceDiscovery[] children,
		OwnedJSONFragment[][string] childInboxes, string[string] childWindows, bool[string] childSteps = null, bool resumed = false)
	{
		// CyDo owns the session (docs/assumptions.md). The stdio server
		// does not resume executions at boot, so opening is quiescent.
		foreach (rawFrame; openingFrames_)
		{
			auto frame = decodeEventScope(rawFrame);
			auto type = frame.type;
			if (executionTerminal(type) || type == "session.inbox.delivered"
				|| type == "session.synthetic" || (type == "session.instructions.updated"
					&& !jsonParse!InstructionsUpdatedData(frame.data.json).text.isNull)
				|| type == "session.skill.activated" || type == "session.retry.scheduled"
				|| type.startsWith("session.step.")
				|| type.startsWith("session.text.") || type.startsWith("session.reasoning.")
				|| type.startsWith("session.tool.") || type.startsWith("session.compaction."))
			{
				auto id = eventSessionId(frame);
				enforce(id != data.id && id !in childWindows,
					"OpenCode session changed while CyDo was opening it: " ~ id ~ " (" ~ type ~ ")");
			}
		}
		id_ = data.id;
		model_ = normalizeNativeModel(data.model);
		if (resumed && !model_.id.length && replay.lastModel.id.length)
		{
			model_ = normalizeNativeModel(replay.lastModel);
			raw = bundleRawJson([raw, replay.lastModelSource]);
		}
		fold_ = new OpencodeSessionFold(id_);
		fold_.seedStepSinceIdle(replay.stepSinceIdle);
		fold_.onProtocolFailure = &fail;
		if (inboxRaw.length)
			fold_.seedInbox(jsonParse!InboxResponse(inboxRaw).data);
		fold_.onPermissionAsked = &askPermission;
		fold_.onPermissionReplied = (const ref PermissionRepliedData permission, string) {
			withdrawPermission(permission.requestID);
		};
		fold_.onFormCreated = &handleMcpForm;
		fold_.onFormSettled = &settleForm;
		auto init = TranslatedEvent(toJson(SessionInitEvent(session_id: id_,
			model: model_.id.length ? model_.providerID ~ "/" ~ model_.id : null, cwd: directory, agent_version: version_,
			permission_mode: permissionMode(config.permissions.policy), agent: "opencode", agent_name: config.agentName)),
			raw);
		// Native model-switched records need session/init even in replay.
		openingHistory_ = [init] ~ replay.rows;
		announceState();
		seedFoldedIdleIds();
		if (started_)
			started_(id_);
		if (persisted_)
			persisted_(id_);
		output_.sequence({
			output_.publish(init);
			foreach (ref child; children)
				discoverChild(child, child.parentId.length ? child.parentId : id_,
					childWindows[child.resource.id], childInboxes.get(child.resource.id, null), childSteps[child.resource.id]);
		});
		foreach (frame; openingFrames_)
			receiveEvent(frame);
		openingFrames_ = null;
		if (ending_.begun)
			return resolve();
		if (!resumed && !config.model.length)
		{
			if (model_.id.length)
				freshDefault_ = ModelSpec(ModelSpecFields(model_.providerID ~ "/" ~ model_.id, model_.variant));
			else
				awaitingFreshDefaultStep_ = true;
		}
		reportOpenedModel((resumed || config.model.length) && model_.id.length
			? model_.providerID ~ "/" ~ model_.id : null, model_.variant);
		opening_ = false;
		readiness_.open();
		announceState();
		notifyNativeIdle();
		output_.whenIdle(&onOutputIdle);
		return resolve();
	}

	private void requestContextUsage()
	{
		if (closing_ || ending_.begun || server_.client is null || server_.client.closed)
			return;

		const epoch = ++contextUsageEpoch_;
		server_.client.contextUsage(id_).then((response) {
			acceptContextUsage(epoch, response.responseBody);
		}).except((Exception error) {
			if (closing_ || ending_.begun)
				return;
			auto httpError = cast(OpencodeHttpException) error;
			output_.publish(TranslatedEvent(toJson(ProcessStderrEvent(
				text: "OpenCode context usage failed: " ~ error.msg)),
				httpError is null ? null : httpError.responseBody));
		}).ignoreResult();
	}

	private void acceptContextUsage(ulong epoch, string raw)
	{
		if (closing_ || ending_.begun || contextUsageEpoch_ != epoch)
			return;
		auto usage = jsonParse!ContextUsageResponse(raw).data;
		if (usage.throughSeq < contextUsageThroughSeq_)
			return;
		contextUsageThroughSeq_ = usage.throughSeq;
		SessionContextUsageEvent event;
		if (usage.window.measured > 0)
			event.used_tokens = usage.window.measured;
		if (usage.window.limit > 0)
			event.context_window = usage.window.limit;
		if (usage.window.compactionTrigger > 0)
			event.auto_compact_tokens = usage.window.compactionTrigger;
		output_.publish(TranslatedEvent(toJson(event), raw));
	}

	@property string reservedMcpServerName() { return cydoMcpName; }
	@property string mcpTogglePersistence() { return null; }
	@property void onMcpStatusChanged(void delegate() callback) { mcpStatusChanged_ = callback; }

	Promise!McpStatusReply mcpStatus()
	{
		import std.uri : encodeComponent;

		auto result = new Promise!McpStatusReply;
		readiness_.wait({
			client.request("GET", "/api/mcp?location[directory]=" ~ encodeComponent(directory_))
				.then((HttpJsonResponse response) => parseMcpStatus(response.responseBody))
				.then((McpStatusReply reply) { result.fulfill(reply); },
					(Exception error) { result.reject(error); }).ignoreResult();
		}, (Exception error) { result.reject(error); });
		return result;
	}

	Promise!void mcpReconnect(string name) { assert(false); }
	Promise!void mcpToggle(string name, bool enabled) { assert(false); }

	private void seedFoldedIdleIds()
	{
		foldedIdleIds_ = null;
		foreach_reverse (ref row; openingHistory_)
			if (translatedEventHead(row.translated).type == "turn/result")
			{
				foldedIdleIds_[idleMessageId(row.raw)] = true;
				break;
			}
	}

	Promise!void whenHistoryReady()
	{
		auto ready = new Promise!void;
		readiness_.wait(() { ready.fulfill(); }, (Exception error) { ready.reject(error); });
		return ready;
	}

	@property string nativeSessionId() { return id_; }

	Promise!string forkNative(string sessionId, HistoryBoundary boundary)
	{
		return forkOpencodeHistory(client, sessionId, boundary);
	}

	Promise!(OwnedJSONFragment[]) readNativeRecords(string sessionId)
	{
		return resolve().then(() => fetchSessionRecords(client, sessionId));
	}

	Promise!void revertNative(string sessionId, HistoryBoundary boundary, bool files,
		string confirmedCut, void delegate() dispatched)
	{
		static struct StageRequest { string messageID; bool files; }

		assert(sessionId !in revertInFlight_);
		revertInFlight_[sessionId] = OpencodeRevert(transcriptChanged: dispatched);
		state_.update(inputState, modelChangeAdmissible());
		void release()
		{
			revertInFlight_.remove(sessionId);
			state_.update(inputState, modelChangeAdmissible());
			if (!revertInFlight_.length)
				onNextTick(socketManager, { output_.whenIdle(&onOutputIdle); });
		}

		return readNativeRecords(sessionId).then((OwnedJSONFragment[] records) {
			auto cut = selectOpencodeUndoCut(records, boundary);
			enforce(nativeHistoryTreeIdle, "Undo needs the OpenCode session and its subagents idle");
			enforce(opencodeCutDigest(cut) == confirmedCut, opencodeUndoScopeChanged);
			auto entry = sessionId in revertInFlight_;
			entry.messageID = cut.messageId;
			entry.kept = cut.kept;
			auto path = "/api/session/" ~ sessionId ~ "/revert";
			return client.request("POST", path ~ "/stage", toJson(StageRequest(cut.messageId, files)));
		}).then((response) => client.request("POST", "/api/session/" ~ sessionId ~ "/revert/commit"))
			.then((response) {
				enforce(response.status == 204, "OpenCode revert commit expected HTTP 204");
				auto entry = sessionId in revertInFlight_;
				if (entry.committed)
					return resolve();
				if (closing_)
					throw new OpencodeHttpClosed;
				return entry.folded = new Promise!void;
			}).then({
				auto refresh = revertInFlight_[sessionId].refreshInbox;
				if (refresh is null)
					release();
				else
				{
					// The cut is durable. Keep dispatch held until the inbox is
					// synchronized or the lease is lost, independently of undo.
					resolve().then(refresh).then(&release, (Exception error) {
						scope (exit) release();
						failRequest(error);
					}).ignoreResult();
				}
			}, (Exception error) {
				release();
				throw error;
			});
	}

	private void foldRevert(string id, OpencodeChild* child, const ref EventScopeEnvelope event, string raw)
	{
		auto entry = id in revertInFlight_;
		enforce(entry !is null, "OpenCode " ~ event.type ~ " without a CyDo revert in flight for " ~ id);
		switch (event.type)
		{
		case "session.revert.staged":
			auto stage = decodeSessionRevertStagedEvent(raw);
			enforce(stage.revert.messageID == entry.messageID, "OpenCode staged a different revert boundary");
			return;
		case "session.revert.committed":
			auto commit = jsonParse!SessionRevertCommittedData(event.data.json);
			enforce(!entry.committed && commit.to == entry.messageID, "OpenCode committed an unexpected revert boundary");
			if (child)
			{
				enforce(child.route !is null, "OpenCode reverted a child without an attached route");
				auto kept = entry.kept;
				child.route.restartWindowAfterRevert(kept.length ? readJsonDiscriminator(kept[$ - 1].json, "id") : null);
			}
			else
			{
				assert(translatedEventHead(openingHistory_[0].translated).type == "session/init");
				openingHistory_ = [openingHistory_[0]] ~ new OpencodeHistoryTranslator().translateRecords(entry.kept);
				seedFoldedIdleIds();
			}
			auto targetFold = child ? child.fold : fold_;
			auto parked = targetFold.pendingInboxIds;
			// The message and inbox APIs omit the sequence numbers used to prune
			// the inbox at the cut. Check only entries pending at the committed fold.
			if (parked.length)
				entry.refreshInbox = () => client.request("GET", "/api/session/" ~ id ~ "/inbox").then((response) {
					// The owned HTTP responseBody backs this synchronous inbox scan.
					targetFold.dropRevertedInboxEntries(parked, jsonParse!InboxScanResponse(response.responseBody).data);
				});
			entry.committed = true;
			if (entry.transcriptChanged)
				entry.transcriptChanged();
			if (entry.folded)
				entry.folded.fulfill();
			return;
		case "session.revert.cleared":
			throw new Exception("OpenCode cleared a CyDo revert");
		default:
			assert(0, "Unexpected OpenCode revert event type");
		}
	}

	private bool nativeWorkerIdle()
	{
		return !opening_ && !inputClosed && !closing_ && !switching_ && !interruptPending_
			&& !posted_ && !queued_.length && !permissions_.length
			&& !fold_.inExecution;
	}

	@property bool nativeHistoryIdle() { return nativeWorkerIdle && !fold_.hasOutstandingAdmissions; }

	@property bool nativeHistoryTreeIdle()
	{
		if (!nativeHistoryIdle || backgroundWork.length)
			return false;
		foreach (ref child; children_)
			if ((child.fold && (child.fold.inExecution || child.fold.hasOutstandingAdmissions))
				|| (child.route && !child.route.localSubmissionsIdle))
				return false;
		return true;
	}

	@property bool preservesPreUndoHistory() { return true; }
	@property void onNativeHistoryIdleChanged(void delegate() callback) { nativeIdleChanged_ = callback; }
	@property void onNativeUndoScopeChanged(void delegate() callback) {}

	private void notifyNativeIdle()
	{
		const idle = nativeHistoryIdle;
		const treeIdle = nativeHistoryTreeIdle;
		if (idle != lastNativeIdle_ || treeIdle != lastNativeTreeIdle_)
		{
			lastNativeIdle_ = idle;
			lastNativeTreeIdle_ = treeIdle;
			// A send barrier can read refusal reasons before the ordered
			// history-operations notification reaches its sink.
			state_.republish();
			if (nativeIdleChanged_)
				output_.afterHeld(nativeIdleChanged_);
		}
		foreach (ref child; children_)
			if (child.route)
				child.route.notifyNativeIdle(treeIdle);
	}

	private void receiveEvent(string raw)
	{
		EventScopeEnvelope event;
		try
		{
			event = decodeEventScope(raw);
			if (event.type == mcpStatusChangedEvent)
			{
				@JSONPartial static struct Scope { @JSONRequired LocationRef location; }
				if (jsonParse!Scope(raw).location.directory == directory_ && mcpStatusChanged_)
					mcpStatusChanged_();
				return;
			}
			if (!fold_ && event.type != "session.created")
			{
				openingFrames_ ~= raw;
				return;
			}
			if (event.type == "session.inbox.enqueued")
			{
				auto id = eventSessionId(event);
				if (id == id_)
					observeEcho(event);
				else if (auto child = id in children_)
					if (child.route)
						child.route.observeAdmission(event);
			}
		}
		catch (Exception error)
		{
			output_.sequence({
				output_.publish(TranslatedEvent(makeUnrecognizedEvent(error.msg), raw));
				fail(error.msg);
				if (draining_)
					output_.whenIdle(&onOutputIdle);
			});
			return;
		}
		output_.sequence({ handleEvent(raw, event); });
	}

	private void handleEvent(string raw, EventScopeEnvelope event)
	{
		const backgroundChanged = event.type.startsWith("shell.")
			|| event.type == "experimental.job.updated" || event.type == "session.execution.started"
			|| executionTerminal(event.type);
		scope (exit)
		{
			if (backgroundChanged)
				state_.announce(inputState, modelChangeAdmissible());
			notifyNativeIdle();
			if (draining_)
				output_.whenIdle(&onOutputIdle);
		}
		auto fold = fold_;
		OpencodeChild* child;
		string childId;
		try
		{
			if (event.type == "session.forked")
			{
				auto fork = decodeSessionForkedEvent(raw);
				if (fork.sessionID in forkedSessions_)
					return;
				enforce(fork.parentID == id_ || fork.parentID in children_,
					"OpenCode session.forked belongs to unknown parent " ~ fork.parentID);
				forkedSessions_[fork.sessionID] = true;
				return;
			}
			if (event.type == "session.created")
			{
				auto created = decodeSessionCreatedEvent(raw).data;
				if (created.sessionID in forkedSessions_)
					return;
				if (fold_ is null)
				{
					enforce(!created.parentID.length && (!createdId_.length || createdId_ == created.sessionID),
						"OpenCode received session.created for another session while opening");
					createdId_ = created.sessionID;
					return;
				}
				if (created.sessionID != id_)
				{
					auto discovery = ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, created.sessionID),
						created.parentID == id_ ? null : created.parentID, created.title, discoverySource: raw);
					discoverChild(discovery, created.parentID, "");
					return;
				}
			}
			if (event.type == "shell.exited" || event.type == "shell.deleted")
			{
				auto shell = readJsonDiscriminator(event.data.json, "id");
				if (shell in unroutedShells_)
				{
					if (event.type == "shell.deleted")
						unroutedShells_.remove(shell);
					return;
				}
				if (!fold_.ownsShell(shell))
				{
					foreach (ref candidate; children_)
						if (candidate.fold && candidate.fold.ownsShell(shell))
						{
							child = &candidate;
							break;
						}
					enforce(child !is null, "OpenCode " ~ event.type ~ " belongs to unknown shell " ~ shell);
				}
			}
			else
			{
				auto id = eventSessionId(event);
				if (id in forkedSessions_)
					return;
				if (id.length && id != id_ && !(id == "global" && event.type.startsWith("form.")))
				{
					child = id in children_;
					childId = id;
					enforce(child !is null, "OpenCode " ~ event.type ~ " belongs to unknown session " ~ id);
				}
				if (event.type.startsWith("session.revert."))
				{
					foldRevert(id, child, event, raw);
					return;
				}
				trackFormToolActivity(event, id);
				if (child)
				{
					if (!child.route && event.type == "shell.created")
						unroutedShells_[jsonParse!ShellCreatedData(event.data.json).info.id] = true;
					if (!child.route)
						child.windowStart.nullify();
					if (child.ignored)
						return;
				}
			}
			if (child)
				fold = child.fold;
			if (executionTerminal(event.type))
				enforce(event.id.startsWith("evt_"), "Invalid OpenCode terminal event ID");
		}
		catch (Exception error)
		{
			output_.publish(TranslatedEvent(makeUnrecognizedEvent(error.msg), raw));
			if (event.type == "session.forked" || event.type.startsWith("session.revert."))
				fail(error.msg ~ " — " ~ raw);
			else if (fold_ && requiresNativeReply(event.type))
				fail("Cannot answer OpenCode " ~ event.type ~ ": " ~ error.msg ~ " — " ~ raw);
			else if (fold && inboxLifecycleEvent(event.type) && (draining_ || fold.awaitingEcho
				|| fold.inExecution || fold.hasPendingInbox))
				fail(error.msg);
			return;
		}
		if (child)
		{
			auto route = child.route;
			const wasExecuting = route && fold.inExecution;
			auto rows = route ? fold.fold(raw) : null;
			if (event.type == "session.execution.started")
				runHost_.update(childId, NativeRunView(running: true), &notifyNativeIdle);
			else if (executionTerminal(event.type))
				runHost_.update(childId, NativeRunView(outcome: event.type == "session.execution.failed"
					? NativeRunOutcome.failed : NativeRunOutcome.completed), &notifyNativeIdle);
			else
				notifyNativeIdle();
			// Discovery can allocate a row without an attached route, such
			// as during the owner's last execution. History owns those rows.
			if (route)
			{
				auto recordId = rows.length ? childRecordId(event, child.compactionId) : null;
				foreach (row; rows)
					route.publish(row, recordId);
				if (wasExecuting && !fold.inExecution)
					route.executionEnded();
			}
			return;
		}
		auto wasExecuting = fold.inExecution;
		auto rows = fold.fold(raw);
		if (awaitingFreshDefaultStep_ && !switching_ && event.type == "session.step.started")
		{
			auto model = normalizeNativeModel(fold.stepModel);
			if (model.id.length)
			{
				freshDefault_ = ModelSpec(ModelSpecFields(model.providerID ~ "/" ~ model.id, model.variant));
				awaitingFreshDefaultStep_ = false;
			}
		}
		if (rows.length && id_ in revertInFlight_)
		{
			fail("OpenCode root produced output during a CyDo revert — " ~ raw);
			return;
		}

		notifyNativeIdle();
		foreach (row; rows)
		{
			markGatedStart(row);
			output_.publish(row);
		}
		if (executionTerminal(event.type))
		{
			// Native message-updater projects terminals under SessionMessage.ID.fromEvent.
			// Shutdown interruption deliberately has no idle record and cannot be an EOF target.
			foldedIdleIds_["msg_" ~ event.id[4 .. $]] = true;
		}
		if (wasExecuting && !fold_.inExecution)
		{
			foreach (request; permissions_.keys)
				withdrawPermission(request);
			if (abandoned_)
				abandoned_();

		}
		if (rows.length && (executionTerminal(event.type)
			|| (event.type == "session.compaction.ended" && !wasExecuting)))
			requestContextUsage();
		state_.update(inputState, modelChangeAdmissible());
	}

	private void discoverChild(ref ResourceDiscovery discovery, string parentId, string windowStart, OwnedJSONFragment[] inbox = null, bool stepSinceIdle = false)
	{
		auto parent = parentId in children_;
		enforce(parentId == id_ || parent !is null, "OpenCode child has unknown parent " ~ parentId);
		auto id = discovery.resource.id;
		if (auto existing = id in children_)
		{
			enforce(existing.parentId == parentId, "OpenCode child changed parent: " ~ id);
			return;
		}
		const ignoredParent = parent && parent.ignored;
		children_[id] = OpencodeChild(parentId, discovery.title, inbox: inbox, windowStart: Nullable!string(windowStart), stepSinceIdle: stepSinceIdle);
		if (ignoredParent || !resourceDiscovered_ || !resourceDiscovered_(discovery))
			children_[id].ignored = true;
	}

	AgentSession attachResource(ResourceDiscovery identity)
	{
		if (identity.resource.kind != TaskResourceKind.opencode_session)
			return null;
		auto child = identity.resource.id in children_;
		if (!child || child.ignored)
			return null;
		assert(child.route is null);
		enforce(!child.windowStart.isNull, "OpenCode child route must attach where its window starts");
		auto fold = child.fold = new OpencodeSessionFold(identity.resource.id, true);
		fold.onProtocolFailure = &fail;
		fold.seedStepSinceIdle(child.stepSinceIdle);
		fold.seedInbox(child.inbox);
		child.inbox = null;
		auto route = new OpencodeChildRoute(fold, child.windowStart.get, output_, () => client, () => inputClosed,
			&interruptSession, &fail, &onOutputIdle, leaseExited_);
		fold.onFormCreated = (const ref FormCreatedData form, string directory, string raw) {
			cancelForm(form, directory, raw, route);
		};
		route.bindNativeHistory(this);
		child.route = route;
		child.windowStart.nullify();
		return route;
	}

	@property NativeRunHost resourceRunHost() { return runHost_; }
	@property void onResourceHistoryStale(void delegate() callback) {}
	@property void onResourceDiscovered(bool delegate(ref ResourceDiscovery) callback) { resourceDiscovered_ = callback; }
	@property void onResourceRows(void delegate(TaskResource, string[]) callback) {}

	/// Child rows also read the owner's liveness and input state.
	private void announceState()
	{
		state_.announce(inputState, modelChangeAdmissible());
		foreach (ref child; children_)
			if (child.route)
				child.route.announceState();
	}

	private void closeChildInput(EndingCause cause, string reason)
	{
		foreach (ref child; children_)
			if (child.route)
				child.route.closeInput(cause, reason);
	}

	@property InputState inputState()
	{
		if (inputClosed)
			return InputState.busy;
		if (opening_)
			return InputState.starting;
		return switching_ ? InputState.busy : InputState.ready;
	}

	@property InputState publishedInputState() { return state_.published; }
	@property bool modelChangeReady() { return state_.checked(modelChangeAdmissible()); }
	@property void onModelChangeReady(void delegate() callback) { state_.onModelChangeReady = callback; }

	@property void onPublishedStateChanged(void delegate() callback) { state_.bind(inputState, modelChangeAdmissible(), callback); }

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		return sendWithReceiptDecision(content, correlationId, isContextBootstrap, () => null, source);
	}

	Promise!AgentSubmissionReceipt sendWithReceiptDecision(const(ContentBlock)[] content,
		string correlationId, bool isContextBootstrap, Exception delegate() decideReceipt,
		MessageSource source = MessageSource.user)
	{
		return queueSubmission(content, correlationId, decideReceipt, source);
	}

	private void onOutputIdle()
	{
		// Publish queued work before dispatch installs the admission barrier.
		notifyNativeIdle();
		if (draining_)
			advanceDrain();
		else if (!ending_.begun && !closing_ && !opening_ && !posted_ && !switching_ && !revertInFlight_.length)
		{
			if (queued_.length)
				dispatchSubmission();
			else
				foreach (ref child; children_)
					if (child.route && child.route.dispatchNext())
						break;
		}
	}


	void invalidatePendingSubmittedMessages() {}
	@property ImageInputCapability imageInputCapability() { return ImageInputCapability.accepts; }

	private bool modelChangeAdmissible()
	{
		return nativeWorkerIdle && !fold_.hasRunnableAdmissions && !revertInFlight_.length && !output_.hasHeldOutput;
	}

	ModelSpec canonicalDesired(ModelSpec desired)
	{
		if (desired.effort == "default")
			desired.effort = "";
		if (!desired.model.length)
			desired.model = freshDefault_.model;
		if (!desired.effort.length && desired.model == freshDefault_.model)
			desired.effort = freshDefault_.effort;
		return desired;
	}

	Promise!ModelSpec setModel(ModelChange change)
	{
		assert(modelChangeReady, "OpenCode model changes require an open, idle session");

		auto selection = change.model.get("");
		auto effort = change.effort.get("");
		auto currentModel = model_;
		if (!currentModel.id.length && freshDefault_.model.length)
			currentModel = nativeModel(freshDefault_.model, freshDefault_.effort);
		if (!change.model.isNull && !selection.length && model_.id.length)
			return reject!ModelSpec(new Exception("Model can't be cleared on a running task. Start a new task to use the default model."));
		if (!selection.length && !effort.length && (change.effort.isNull || !currentModel.id.length))
			return resolve(runningModel());
		try
			validateOpenCodeModelEffort(selection.length ? selection : currentModel.id, effort);
		catch (Exception error)
			return reject!ModelSpec(error);

		ModelRequest request;
		switching_ = true;
		announceState();
		notifyNativeIdle();
		return resolve().then({
			request.model = selection.length ? nativeModel(selection, effort) : currentModel;
			// An effort-only clear selects the current model's default variant.
			if (selection.length || !change.effort.isNull)
				request.model.variant = effort.length ? effort : "default";
			return server_.client.request("POST", path ~ "/model", toJson(request));
		}).then((HttpJsonResponse response) {
			// OpenCode 2.5.1 returns 204, so the accepted request is our model state.
			model_ = normalizeNativeModel(request.model);
			if (!change.model.isNull && model_.id.length)
				awaitingFreshDefaultStep_ = false;
			// This HTTP model response has no position in the native stream.
			output_.publish(TranslatedEvent(toJson(SessionMetadataEvent(
				model: model_.providerID ~ "/" ~ model_.id)), toJson(ModelChangeSource(request, response.status))));
			switching_ = false;
			announceState();
			notifyNativeIdle();
			output_.whenIdle(&onOutputIdle);
			if (!change.model.isNull)
				change.model = model_.providerID ~ "/" ~ model_.id;
			change.effort = model_.variant;
			return modelApplied(change);
		}, delegate ModelSpec(Exception error) {
			switching_ = false;
			announceState();
			notifyNativeIdle();
			output_.whenIdle(&onOutputIdle);
			throw error;
		});
	}

	private void advanceDrain()
	{
		if (posted_ || switching_ || interruptPending_ || closing_ || fold_.awaitingEcho)
			return;
		if (eofObserved_)
		{
			// A later background execution can be running when the captured terminal folds.
			if (!eofIdleId_.length || eofIdleId_ in foldedIdleIds_)
				closeLease();
			return;
		}
		if (eofStarted_ || fold_.inExecution)
			return;

		// In pinned OpenCode 2.5.1 the experimental wait fences the coordinator,
		// not SSE. The newest projected idle message identifies the terminal
		// that the live stream still needs to deliver. A wake that completes
		// between wait and lookup can supply that idle message. Its terminal
		// already exists natively, so the stream only has to catch up.
		eofStarted_ = true;
		resolve().then(() => server_.waitForIdle(id_))
			.then(() => fetchLatestIdleMessage(server_.waitClient, id_)).then((idleId) {
				eofIdleId_ = idleId;
				eofObserved_ = true;
				output_.whenIdle(&onOutputIdle);
			}).except((Exception error) { failRequest(error); }).ignoreResult();
	}

	void interrupt()
	{
		if (!inputClosed && !opening_ && !interruptPending_)
			interruptRoot();
	}

	private Promise!void interruptSession(string id)
	{
		struct InterruptResponse { @JSONRequired bool interrupted; }
		return resolve().then(() => server_.client.request("POST", "/api/session/" ~ id ~ "/interrupt"))
			.then((response) {
				enforce(response.status == 200, "OpenCode interrupt expected HTTP 200");
				jsonParse!InterruptResponse(response.responseBody);
			});
	}

	private void interruptRoot()
	{
		interruptPending_ = true;
		auto openForms = forms_.keys;
		auto interrupt = interruptSession(id_);
		foreach (id; openForms)
			expireDialog(id);
		announceState();
		notifyNativeIdle();
		interrupt.then({
			interruptPending_ = false;
			announceState();
			output_.whenIdle(&onOutputIdle);
		}).except((Exception error) {
			interruptPending_ = false;
			failRequest(error);
			announceState();
		}).ignoreResult();
	}

	void end(EndMode mode)
	{
		if (frozen)
			process.setFrozen(false);
		releasePauseOutput();
		cancelDialogsForEnd();
		if (ending_.begin(EndingCause.requested))
		{
			announceState();
			auto reason = new Exception("OpenCode session input is closed");
			readiness_.close(reason);
			rejectQueued(reason);
			output_.sequence({ closeChildInput(EndingCause.requested, null); ending_.notify(null); });
		}
		if (mode == EndMode.terminate && !terminated_)
		{
			terminated_ = true;
			if (canKill)
				process.terminate();
		}
		if (mode == EndMode.terminate || opening_)
		{
			draining_ = false;
			closeLease();
		}
		else if (!closing_)
		{
			draining_ = true;
			output_.whenIdle(&onOutputIdle);
		}
		notifyNativeIdle();
	}

	private void cancelRevertWaits()
	{
		foreach (ref revert; revertInFlight_)
			if (revert.folded && !revert.committed)
			{
				auto folded = revert.folded;
				revert.folded = null;
				folded.reject(new OpencodeHttpClosed);
			}
	}

	private void closeLease()
	{
		if (closing_)
			return;
		closing_ = true;
		cancelRevertWaits();
		server_.close();
		if (!process && !server_.client)
			onNextTick(socketManager, { processExited(0); });
	}

	private void failRequest(Exception error, string raw = null)
	{
		if (!cast(OpencodeHttpClosed) error)
			fail(raw.length ? error.msg ~ " — " ~ raw : error.msg);
	}


	private void fail(string reason)
	{
		if (closing_)
			return;
		draining_ = false;
		if (ending_.begin(opening_ ? EndingCause.startupFailed : EndingCause.lost))
		{
			if (opening_)
				failure_ = reason;
			announceState();
			auto error = new Exception(reason);
			readiness_.close(error);
			rejectQueued(error);
			output_.sequence({ closeChildInput(ending_.cause, reason); ending_.notify(reason); });
		}
		else if (ending_.cause == EndingCause.requested)
			output_.sequence({
				if (ending_.handler)
					ending_.handler(EndingCause.lost, reason);
			});
		closeLease();
	}

	private void processExited(int status)
	{
		closing_ = true;
		draining_ = false;
		auto reason = new Exception("OpenCode process exited");
		const notifyEnding = ending_.begin(EndingCause.exited);
		announceState();
		if (notifyEnding)
		{
			readiness_.close(reason);
		}
		rejectQueued(reason);
		output_.sequence({
			cancelRevertWaits();
			if (instructions_.length)
			{
				try
					remove(instructions_);
				catch (Exception error)
				{
					if (stderr_)
						stderr_(error.msg);
				}
				instructions_ = null;
			}
			foreach (request; permissions_.keys)
				withdrawPermission(request);
			if (notifyEnding)
				ending_.notify(null);
			foreach (id; forms_.keys)
				settleForm(id, null);
			runHost_.hostGone();
			foreach (ref child; children_)
				if (child.route)
					child.route.end(EndMode.finishTurn);
			if (exited_)
				exited_(status);
			leaseExited_.fulfill();
		});
	}

	@property void onDialogRequested(void delegate(AgentDialog) handler) { dialogRequested_ = handler; }
	@property void onDialogSettled(void delegate(string id) handler) { dialogSettled_ = handler; }
	@property void onDialogRejected(void delegate(string id, string message) handler) { dialogRejected_ = handler; }

	void respondDialog(string id, AgentDialogOutcome outcome)
	{
		auto pending = id in forms_;
		if (!pending || pending.cancelling)
			return;
		if (outcome.result == AgentDialogResult.cancelled)
		{
			pending.cancelling = true;
			sendFormAnswer(id, pending.directory, null);
			return;
		}
		if (pending.replying)
			return;
		pending.replying = true;
		assert(outcome.result == AgentDialogResult.confirmed || outcome.result == AgentDialogResult.submitted);
		static struct Reply { JSONFragment answer; }
		auto answer = outcome.result == AgentDialogResult.confirmed
			? JSONFragment(`{"elicitation":true}`) : JSONFragment(outcome.content.json);
		sendFormAnswer(id, pending.directory, toJson(Reply(answer)));
	}

	void expireDialog(string id)
	{
		respondDialog(id, AgentDialogOutcome(AgentDialogResult.cancelled));
	}

	void cancelDialogsForEnd()
	{
		formsEnding_ = true;
		foreach (id; forms_.keys)
			expireDialog(id);
	}

	private void handleMcpForm(const ref FormCreatedData data, string directory, string raw)
	{
		const form = data.form;
		if (form.sessionID != "global" || extractMetadataString(form.metadata, "kind") != "mcp-elicitation")
		{
			cancelForm(data, directory, raw, null);
			return;
		}

		@JSONPartial static struct Metadata
		{
			string server;
			string message;
		}
		auto metadata = jsonParse!Metadata(form.metadata.json);

		AgentDialog dialog;
		dialog.id = form.id;
		dialog.server = metadata.server;
		dialog.message = metadata.message;
		try
		{
			if (form.fields.length == 1 && readJsonDiscriminator(form.fields[0].json, "type") == "external")
			{
				dialog.kind = AgentDialogKind.url;
				dialog.url = checkedElicitationUrl(jsonParse!FormExternalFieldDto(form.fields[0].json).url);
			}
			else
			{
				dialog.kind = AgentDialogKind.form;
				foreach (ref field; form.fields)
					dialog.fields ~= mcpFormField(field);
			}
		}
		catch (ElicitationUnsupported error)
		{
			cancelForm(data, directory, raw, null, error.msg);
			return;
		}

		const show = dialogRequested_ !is null && !formsEnding_;
		forms_[dialog.id] = PendingForm(directory, raw, runningTools_.length != 0, show);
		if (show)
		{
			output_.publishInAction(TranslatedEvent(toJson(AgentDialogSourceEvent(dialog_id: dialog.id, open: true)), raw));
			dialogRequested_(dialog);
		}
		else
			expireDialog(dialog.id);
	}

	private void settleForm(string id, string raw)
	{
		auto pending = id in forms_;
		if (!pending)
			return;
		const shown = pending.shown;
		forms_.remove(id);
		if (shown)
		{
			if (raw.length)
				output_.publishInAction(TranslatedEvent(toJson(AgentDialogSourceEvent(dialog_id: id, open: false)), raw));
			if (dialogSettled_)
				dialogSettled_(id);
		}
	}

	private void sendFormAnswer(string id, string directory, string body)
	{
		const path = "/api/session/global/form/" ~ id;
		resolve().then(() => server_.client.request(body.length ? "POST" : "DELETE",
			body.length ? path ~ "/reply" : path, body, directory))
			.then((HttpJsonResponse) {})
			.except((Exception error) {
				output_.sequence({
					auto pending = id in forms_;
					if (!pending)
						return;
					if (isStaleSettlement!FormAlreadySettled(error, 409, "FormAlreadySettledError", id))
					{
						settleForm(id, (cast(OpencodeHttpException) error).responseBody);
						return;
					}
					auto http = cast(OpencodeHttpException) error;
					if (body.length && http && http.statusCode == 400)
					{
						@JSONPartial static struct Refusal { @JSONRequired string message; }
						pending.replying = false;
						if (!pending.cancelling && dialogRejected_)
							dialogRejected_(id, jsonParse!Refusal(http.responseBody).message);
						return;
					}
					failRequest(error, pending.raw);
				});
			}).ignoreResult();
	}

	private void trackFormToolActivity(ref const EventScopeEnvelope event, string sessionId)
	{
		auto type = event.type;
		if (type == "session.tool.called")
			runningTools_[sessionId][readJsonDiscriminator(event.data.json, "id")] = true;
		else if (type == "session.tool.success" || type == "session.tool.failed")
		{
			if (auto calls = sessionId in runningTools_)
			{
				(*calls).remove(readJsonDiscriminator(event.data.json, "id"));
				if (!calls.length)
					runningTools_.remove(sessionId);
			}
		}
		else if (executionTerminal(type))
			runningTools_.remove(sessionId);
		else
			return;

		if (!runningTools_.length)
			foreach (id, ref pending; forms_)
				if (pending.duringTool)
					expireDialog(id);
	}

	private void cancelForm(const ref FormCreatedData form, string directory, string raw, OpencodeChildRoute route, string reason = null)
	{
		auto cancelPath = formCancelPath(form);
		auto formId = form.form.id;
		auto title = form.form.title;
		// Global forms are scoped to the event's location. Session forms
		// are routed using their session ID.
		auto globalDirectory = form.form.sessionID == "global" ? directory : null;
		resolve().then(() => server_.client.request("DELETE", cancelPath, null, globalDirectory))
			.then((HttpJsonResponse) {
				output_.sequence({
					auto row = TranslatedEvent(toJson(AgentNoticeEvent(severity: TaskDiagnosticSeverity.warning,
						subject: reason.length ? "Unsupported MCP request" : "Unsupported OpenCode form cancelled",
						body: reason.length ? reason : title)), raw);
					row.retainAcrossReload = reason.length != 0;
					if (route)
						route.publish(row);
					else
						output_.publish(row);
				});
			}).except((Exception error) {
				if (!isStaleSettlement!FormAlreadySettled(error, 409, "FormAlreadySettledError", formId))
					failRequest(error, raw);
			}).ignoreResult();
	}


	Promise!DriverHistory readHistory(string id, HistoryTarget target = HistoryTarget.init,
		const(bool[string]) delegate() liveIds = null)
	{
		auto result = new Promise!DriverHistory;
		void read()
		{
			enforce(id == id_, "OpenCode live history must belong to its leased session");
			if (target.isSession)
				output_.sequence({
					if (client.closed)
					{
						result.reject(new OpencodeHttpClosed);
						return;
					}
					ResourceDiscovery[] resources;
					foreach (childId, ref child; children_)
						if (!child.ignored)
							resources ~= ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, childId),
								child.parentId == id_ ? null : child.parentId, child.title);
					result.fulfill(DriverHistory(openingHistory_, resources: resources));
				});
			else
				output_.sequence({
					resolve().then(() => fetchSessionHistory(client, target.id, 200, true))
						.then((OpencodeReplay replay) { result.fulfill(DriverHistory(replay.rows)); },
							(Exception error) {
								if (isMissingSession(error, target.id))
									result.fulfill(DriverHistory(missingResource: true));
								else
									result.reject(error);
							}).ignoreResult();
				});
		}
		if (!target.isSession && inputClosed && fold_)
			read();
		else
			readiness_.wait(&read, (Exception error) { result.reject(error); });
		return result;
	}

	void signalScopeKill() { process.signalScopeKill(); }
	bool kill()
	{
		if (!process)
			return false;
		auto killed = process.kill();
		releasePauseOutput();
		return killed;
	}
	@property bool canKill() const { return server_.lease.alive; }
	@property string pauseUnavailable() const
	{
		return fold_ ? server_.lease.process.pauseUnavailable : "Task is starting";
	}
	@property bool frozen() const { return server_.lease.alive && server_.lease.process.frozen; }
	void setFrozen(bool frozen)
	{
		process.setFrozen(frozen);
		if (frozen)
		{
			pauseOutput_ = new SessionOutput.Barrier;
			output_.hold(pauseOutput_);
		}
		else
			releasePauseOutput();
	}

	private void releasePauseOutput()
	{
		if (pauseOutput_)
		{
			output_.commit(pauseOutput_);
			pauseOutput_ = null;
		}
	}

	@property void onHeldReaped(void delegate() callback) { heldReaped_ = callback; }
	@property void onReaped(void delegate() callback) { reaped_ = callback; }
	@property string killScope() const { return "process"; }
	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }
	@property void onWorkerSpawned(void delegate() callback) { workerSpawned_ = callback; }
	@property void onNativeSessionStarted(void delegate(string) callback) { started_ = callback; }
	@property void onNativeSessionPersisted(void delegate(string) callback)
	{
		persisted_ = callback;
		if (id_.length && callback)
			callback(id_);
	}
	@property void onOutput(void delegate(TranslatedEvent) callback) { output_.sink = callback; }
	@property void onStderr(void delegate(string) callback) { stderr_ = callback; }
	@property bool startupSettled() { return !opening_; }
	@property string startupFailure() { return failure_; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure() { return process ? process.execFailure : Nullable!ExecFailure.init; }
	@property Nullable!MemoryKill memoryKill() { return process ? process.memoryKill : Nullable!MemoryKill.init; }
	@property void onExit(void delegate(int) callback) { exited_ = callback; }
	@property void onToolCallsAbandoned(void delegate() callback) { abandoned_ = callback; }
	@property bool alive() { return server_.lease.alive; }
	@property bool toolCallsSurviveStdinClose() { return true; }
	@property bool inputClosed() { return ending_.begun; }
	@property bool backgroundWorkObservable() { return true; }
	@property bool toolCallWaitUnbounded() { return true; }
	@property const(BackgroundWork)[] backgroundWork()
	{
		auto running = fold_ ? fold_.backgroundWork() : null;
		foreach (id, ref child; children_)
		{
			if (runHost_.isRunning(id))
				running ~= BackgroundWork(id, child.title);
			if (child.fold)
				running ~= child.fold.backgroundWork();
		}
		return running;
	}

}

@("OpenCode generates ordered permissions and exposes the CyDo MCP tools directly")
unittest
{
	SessionConfig config;
	auto generated = sessionConfig(42, config, "/tmp/instructions");
	assert(generated.permissions == [
		PermissionRule("*", "*", "ask"),
		PermissionRule("mcp__cydo__*", "*", "allow"),
		PermissionRule("question", "*", "deny"),
		PermissionRule("subagent", "*", "deny"),
	]);
	auto decoded = jsonParse!OpenCodeConfig(toJson(generated));
	assert(decoded.instructions == ["/tmp/instructions"]);
	assert(decoded.permissions == generated.permissions);
	assert(!decoded.mcp.servers["mcp__cydo_"].codemode);
	assert(decoded.mcp.servers["mcp__cydo_"].timeout.execution == int.max);
	assert(decoded.policies == [PermissionRule("experimental.permission.save", "*", "deny")]);
	assert(decoded.update == "disable");

	config.allowNativeSubagents = true;
	assert(sessionConfig(42, config, "/tmp/instructions").permissions == generated.permissions[0 .. $ - 1]);
}

@("OpenCode maps MCP status rows and preserves the native reply")
unittest
{
	// GET /api/mcp captured from the pinned OpenCode 2.5.1 binary.
	enum raw = `{"location":{"directory":"/tmp/cydo-task-68964/tmp5d79ee9q"},"data":[{"name":"broken","status":{"status":"failed","error":"NotFound: ChildProcess.spawn (/no-such-executable )"}},{"name":"off","status":{"status":"disabled"}}]}`;
	auto reply = parseMcpStatus(raw);
	assert(reply.source.json == raw);
	assert(reply.servers == [
		McpServerStatus("broken", McpServerState.failed, "failed",
			"NotFound: ChildProcess.spawn (/no-such-executable )"),
		McpServerStatus("off", McpServerState.disabled, "disabled"),
	]);

	enum extra = `{"location":{"directory":"/work"},"data":[`
		~ `{"name":"mcp__cydo_","status":{"status":"connected"}},`
		~ `{"name":"starting","status":{"status":"pending"}},`
		~ `{"name":"remote","status":{"status":"needs_auth","error":"Authorization required"}},`
		~ `{"name":"future","status":{"status":"unrecognized"}}]}`;
	assert(parseMcpStatus(extra).servers == [
		McpServerStatus("mcp__cydo_", McpServerState.connected, "connected", reserved: true),
		McpServerStatus("starting", McpServerState.pending, "pending"),
		McpServerStatus("remote", McpServerState.needs_auth, "needs_auth", "Authorization required"),
		McpServerStatus("future", McpServerState.unknown, "unrecognized"),
	]);
}

@("OpenCode queues MCP status until ready and rejects it if startup fails")
unittest
{
	auto session = new OpencodeSession;
	session.directory_ = "/work with spaces";
	enum raw = `{"location":{"directory":"/work with spaces"},"data":[]}`;
	int requests;
	auto fixture = LoopbackFixture.start((request, conn) {
		assert(request.method == "GET");
		assert(request.resource == "/api/mcp?location[directory]=%2Fwork%20with%20spaces");
		assert(request.headers["Authorization"] == basicAuthHeader("test"));
		++requests;
		auto response = new HttpResponse;
		jsonResponse(response, raw);
		conn.sendResponse(response);
	});
	scope (exit) fixture.stop();
	auto guard = HangGuard("OpenCode MCP status waits for readiness", { session.server_.close(); fixture.stop(); });
	bool completed;
	session.mcpStatus().then((McpStatusReply reply) {
		assert(reply.source.json == raw && requests == 1);
		completed = true;
		guard.cancel();
		session.server_.close();
		fixture.stop();
	}).ignoreResult();
	drainNextTicks();
	assert(requests == 0 && !completed);
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	session.readiness_.open();
	socketManager.loop();
	guard.assertNotFired();
	assert(completed);

	auto failed = new OpencodeSession;
	bool rejected;
	failed.mcpStatus().then((McpStatusReply) { assert(false); }, (Exception error) {
		assert(error.msg == "OpenCode worker failed to start");
		rejected = true;
	}).ignoreResult();
	failed.fail("OpenCode worker failed to start");
	drainNextTicks();
	assert(rejected);
}

@("OpenCode MCP status events invalidate only the owner at the event location")
unittest
{
	// Location-scoped SSE event captured from the pinned OpenCode 2.5.1 binary.
	enum raw = `{"id":"evt_28f7e70a7001mnHXS2VsnRehKw","created":1797703757992,"type":"mcp.status.changed","location":{"directory":"/tmp/cydo-task-68964/tmp5d79ee9q"},"data":{"server":"broken"}}`;
	auto owner = new OpencodeSession;
	owner.directory_ = "/tmp/cydo-task-68964/tmp5d79ee9q";
	owner.id_ = "root";
	owner.fold_ = new OpencodeSessionFold("root");
	owner.children_["child"] = OpencodeChild("root", "Child", windowStart: Nullable!string("evt_child"));
	auto child = owner.attachResource(ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, "child")));
	assert(child !is null);
	assert(cast(McpStatusSession) child is null);

	auto other = new OpencodeSession;
	other.directory_ = "/other";
	int ownerChanges, otherChanges;
	TranslatedEvent[] rows;
	owner.onOutput = (row) { rows ~= row; };
	child.onOutput = (row) { rows ~= row; };
	other.onOutput = (row) { rows ~= row; };
	owner.onMcpStatusChanged = { ++ownerChanges; };
	other.onMcpStatusChanged = { ++otherChanges; };

	owner.receiveEvent(raw);
	other.receiveEvent(raw);

	assert(ownerChanges == 1 && otherChanges == 0);
	assert(rows.length == 0);
}

@("OpenCode parses prefixed semver output")
unittest
{
	import std.exception : assertThrown;
	assert(parseVersion("opencode v2.5.1\n") == "2.5.1");
	assert(parseVersion("opencode v2.5.1-alpha.1+test") == "2.5.1-alpha.1+test");
	assertThrown!Exception(parseVersion("2.5.1"));
}


@("OpenCode maps recorded context usage and drops stale replies")
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;
	import std.array : array;

	// Response bodies from the pinned 2.5.1 probe, before a turn, after a
	// turn, and after manual compaction.
	auto bodies = jsonlRows(import("opencode/context-usage.ndjson")).array;
	auto session = new OpencodeSession;
	TranslatedEvent[] rows;
	session.onOutput = (row) { rows ~= row; };

	foreach (index, body; bodies)
	{
		session.acceptContextUsage(++session.contextUsageEpoch_, body);
		assert(rows.length == index + 1 && rows[$ - 1].raw == body);
		auto event = translatedEventAs!SessionContextUsageEvent(rows[$ - 1].translated);
		assert(index == 1 ? event.used_tokens.get == 10 : event.used_tokens.isNull);
		assert(index == 0 ? event.context_window.isNull : event.context_window.get == 200_000);
		assert(index == 0 ? event.auto_compact_tokens.isNull : event.auto_compact_tokens.get == 170_000);
	}

	session.acceptContextUsage(session.contextUsageEpoch_ - 1, bodies[2]);
	session.acceptContextUsage(session.contextUsageEpoch_, bodies[1]);
	assert(rows.length == 3);
}

@("OpenCode model refs split provider and model and reject malformed selections")
unittest
{
	import std.exception : assertThrown;
	assert(nativeModel("anthropic/claude", "high") == ModelRef("anthropic", "claude", "high"));
	foreach (invalid; ["missing-separator", "/only-model", "only-provider/"])
		assertThrown!Exception(nativeModel(invalid, null));
}

@("OpenCode validates scope and shell ownership before folding live events")
unittest
{
	auto session = new OpencodeSession;
	session.id_ = "root";
	session.fold_ = new OpencodeSessionFold("root");
	TranslatedEvent[] rows;
	session.onOutput = (row) { rows ~= row; };

	foreach (type, data; [
		"session.execution.started": `{"sessionID":"other"}`,
		"form.cancelled": `{"sessionID":"other"}`,
		"experimental.job.updated": `{"info":{"sessionID":"other"}}`,
		"shell.created": `{"info":{"id":"foreign","metadata":{"sessionID":"other"}}}`,
		"shell.exited": `{"id":"foreign","status":"exited","exit":0}`,
		"shell.deleted": `{"id":"foreign"}`,
	])
	{
		auto raw = `{"id":"evt_1","created":1,"type":` ~ toJson(type) ~ `,"data":` ~ data ~ "}";
		auto count = rows.length;
		session.receiveEvent(raw);
		assert(rows.length == count + 1 && rows[$ - 1].raw == raw);
		assert(translatedEventHead(rows[$ - 1].translated).type == "agent/unrecognized");
	}
	assert(!session.fold_.inExecution && !session.fold_.ownsShell("foreign"));

	enum shellCreated = `{"id":"evt_2","created":2,"type":"shell.created","data":`
		~ `{"info":{"id":"own","status":"running","command":"echo hi","cwd":"/work","shell":"sh",`
		~ `"file":"/tmp/result","metadata":{"sessionID":"root"},"time":{"started":1}}}}`;
	auto count = rows.length;
	session.receiveEvent(shellCreated);
	assert(session.fold_.ownsShell("own") && rows.length == count);
	session.receiveEvent(`{"id":"evt_3","created":3,"type":"shell.exited","data":{"id":"own","status":"exited","exit":0}}`);
	session.receiveEvent(`{"id":"evt_4","created":4,"type":"shell.deleted","data":{"id":"own"}}`);
	assert(rows.length == count);
}

@("OpenCode cancels a global MCP form at its event location")
unittest
{
	auto session = testSession();
	session.fold_.onFormCreated = (const ref FormCreatedData form, string directory, string raw) {
			session.cancelForm(form, directory, raw, null);
		};
	enum raw = `{"id":"evt_f","created":1,"type":"form.created","location":{"directory":"/moved/root with spaces"},`
		~ `"data":{"form":{"id":"form_1","sessionID":"global","title":"mcp__cydo__verifier is requesting input",`
		~ `"metadata":{"kind":"mcp-elicitation","server":"mcp__cydo__verifier","message":"Verifier form request"},`
		~ `"fields":[{"key":"name","title":"name","required":true,"type":"string"}]}}}`;
	int deletes, notices;
	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode global form at a moved location", { session.server_.close(); fixture.stop(); });
	scope (exit) fixture.stop();
	fixture = LoopbackFixture.start((request, conn) {
		assert(request.method == "DELETE" && request.resource == "/api/session/global/form/form_1");
		assert(request.headers["x-opencode-directory"] == "%2Fmoved%2Froot%20with%20spaces");
		++deletes;
		auto response = new HttpResponse;
		response.status = HttpStatusCode.NoContent;
		conn.sendResponse(response);
	});
	session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	session.onOutput = (row) {
		assert(translatedEventHead(row.translated).type == "agent/notice", row.translated);
		assert(row.raw == raw && deletes == 1);
		++notices;
		session.end(EndMode.terminate);
	};
	session.receiveEvent(raw);
	socketManager.loop();
	guard.assertNotFired();
	assert(deletes == 1 && notices == 1 && session.closing_ && session.server_.client.closed);
}

@("OpenCode cancels unsupported plugin forms without ending the session")
unittest
{
	// Original form.created frames captured by POST /api/session/<id>/form on OpenCode 2.5.1.
	static struct TestForm { string raw, id, title; }
	foreach (form; [
		TestForm(
			`{"id":"evt_2a8d33eff0025mW0BF24I6HdzD","created":1798128746239,"type":"form.created","location":{"directory":"/tmp/cydo-task-72390/oc-forms-BAyjDT/ws"},"data":{"form":{"id":"frm_2a8d33eff001xV003FTLe4WKkB","sessionID":"ses_d572cc199ffewPJlHqiBvxUnHN","title":"Plugin form","metadata":{"kind":"plugin-form","message":{"label":"Plugin message"}},"fields":[{"key":"answer","title":"Answer","type":"string"}]}}}`,
			"frm_2a8d33eff001xV003FTLe4WKkB", "Plugin form"),
		TestForm(
			`{"id":"evt_2a8d340b6002tRo8f2gqq2XPSJ","created":1798128746678,"type":"form.created","location":{"directory":"/tmp/cydo-task-72390/oc-forms-BAyjDT/ws"},"data":{"form":{"id":"frm_2a8d340b6001iL7Y5WJq3xvQTp","sessionID":"ses_d572cc199ffewPJlHqiBvxUnHN","title":"Non-string form kind","metadata":{"kind":{"plugin":true},"message":{"label":"Plugin message"}},"fields":[{"key":"answer","title":"Answer","type":"string"}]}}}`,
			"frm_2a8d340b6001iL7Y5WJq3xvQTp", "Non-string form kind"),
		TestForm(
			`{"id":"evt_2a8d34108001byqxQLcIL1JS95","created":1798128746760,"type":"form.created","location":{"directory":"/tmp/cydo-task-72390/oc-forms-BAyjDT/ws"},"data":{"form":{"id":"frm_2a8d34107001VktboSzaxul8qY","sessionID":"ses_d572cc199ffewPJlHqiBvxUnHN","title":"Form with no metadata","fields":[{"key":"answer","title":"Answer","type":"string"}]}}}`,
			"frm_2a8d34107001VktboSzaxul8qY", "Form with no metadata"),
		TestForm(
			`{"id":"evt_2a8f3f6bc002yNR3ExgVpMRGLQ","created":1798130890428,"type":"form.created","location":{"directory":"/tmp/cydo-test-workspace"},"data":{"form":{"id":"frm_2a8f3f6bc001gfS8ohnpQeCTkb","sessionID":"ses_d570c0c06ffe9vZM83wI5whN6o","title":"Session plugin at Dismiss","metadata":{"kind":"mcp-elicitation","server":"fx","message":"Plugin form click witness"},"fields":[{"key":"answer","title":"Native answer","type":"string"}]}}}`,
			"frm_2a8f3f6bc001gfS8ohnpQeCTkb", "Session plugin at Dismiss"),
	])
	{
		auto event = decodeEventScope(form.raw);
		auto sessionId = eventSessionId(event);
		auto session = testSession();
		session.id_ = sessionId;
		session.fold_ = new OpencodeSessionFold(sessionId);
		session.fold_.onProtocolFailure = &session.fail;
		session.fold_.onFormCreated = &session.handleMcpForm;
		session.onDialogRequested = (AgentDialog dialog) { assert(false, dialog.id); };
		session.onEnding = (cause, reason) { assert(cause != EndingCause.lost, reason); };

		int deletes, notices;
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode unsupported plugin form", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		fixture = LoopbackFixture.start((request, conn) {
			assert(request.method == "DELETE" && request.resource == "/api/session/" ~ sessionId ~ "/form/" ~ form.id);
			++deletes;
			auto response = new HttpResponse;
			response.status = HttpStatusCode.NoContent;
			conn.sendResponse(response);
		});
		session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.onOutput = (row) {
			assert(translatedEventHead(row.translated).type == "agent/notice", row.translated);
			auto notice = translatedEventAs!AgentNoticeEvent(row.translated);
			assert(notice.severity == TaskDiagnosticSeverity.warning);
			assert(notice.subject == "Unsupported OpenCode form cancelled" && notice.body == form.title);
			assert(row.raw == form.raw && deletes == 1);
			assert(!session.closing_ && !session.server_.client.closed);
			++notices;
			session.end(EndMode.terminate);
		};
		session.receiveEvent(form.raw);
		socketManager.loop();
		guard.assertNotFired();
		assert(deletes == 1 && notices == 1);
	}
}

version (unittest)
{
	// form.created from the pinned OpenCode elicitation probe.
	private enum testMcpFormId = "frm_2a2866661001BuCCNDY95VKTpE";
	private enum testMcpForm = `{"id":"evt_2a2866661002F0ZwRtsHRk2vr0","created":1798023046753,"type":"form.created",`
		~ `"location":{"directory":"/tmp/nix-shell.JRhhLV/oc-forms-v1b5rv/ws"},"data":{"form":{"id":"` ~ testMcpFormId
		~ `","sessionID":"global","title":"forms is requesting input","metadata":{"kind":"mcp-elicitation",`
		~ `"server":"forms","message":"Simple form message"},`
		~ `"fields":[{"key":"field","title":"Field title","required":true,"type":"string"}]}}}`;
}

@("OpenCode keeps a form open while an unrouted child runs a tool")
unittest
{
	import std.string : splitLines;

	auto frames = import("opencode/child-approve.sse.ndjson").splitLines;
	auto root = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	string childCreated, toolCalled, executionEnded;
	string child;
	foreach (raw; frames[2 .. $])
	{
		auto event = decodeEventScope(raw);
		if (event.type == "session.created")
		{
			childCreated = raw;
			child = eventSessionId(event);
		}
		if (!child.length || eventSessionId(event) != child)
			continue;
		if (event.type == "session.tool.called")
			toolCalled = raw;
		if (event.type == "session.execution.succeeded")
		{
			executionEnded = raw;
			break;
		}
	}
	assert(childCreated.length && toolCalled.length && executionEnded.length);

	enum id = testMcpFormId;

	foreach (ignored; [false, true])
	{
		auto session = testSession();
		session.id_ = root;
		session.fold_ = new OpencodeSessionFold(root);
		session.fold_.onFormCreated = &session.handleMcpForm;
		session.onResourceDiscovered = (ref ResourceDiscovery) => !ignored;
		int shown, deletes, settled;
		session.onDialogRequested = (AgentDialog dialog) {
			assert(dialog.id == id);
			++shown;
		};
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode unrouted child elicitation", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		session.onDialogSettled = (string dialogId) {
			assert(dialogId == id);
			++settled;
			guard.cancel();
			session.server_.close();
			fixture.stop();
		};
		fixture = LoopbackFixture.start((request, conn) {
			assert(request.method == "DELETE" && request.resource == "/api/session/global/form/" ~ id);
			++deletes;
			auto response = new HttpResponse;
			jsonResponse(response, `{"_tag":"FormAlreadySettledError","id":"` ~ id ~ `","message":"Already settled"}`);
			response.status = HttpStatusCode.Conflict;
			conn.sendResponse(response);
		});
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");

		session.receiveEvent(childCreated);
		assert(session.children_[child].route is null && session.children_[child].ignored == ignored);
		session.receiveEvent(toolCalled);
		session.receiveEvent(testMcpForm);
		assert(shown == 1 && (id in session.forms_) && !session.forms_[id].cancelling);

		// The execution terminal must clear activity even if no tool terminal arrived.
		session.receiveEvent(executionEnded);
		assert(session.forms_[id].cancelling);
		socketManager.loop();
		guard.assertNotFired();
		assert(deletes == 1 && settled == 1 && id !in session.forms_);
	}
}

@("OpenCode interrupts before cancelling forms already open")
unittest
{
	// Form and DELETE response recorded from a native 2.5.1 interrupt.
	enum priorId = "frm_2a9119ea1001r1T3RoJd7Sarta";
	enum priorForm = `{"id":"evt_2a9119ea1002tBbJSU6bBgvIcw","created":1798132833953,"type":"form.created","location":{"directory":"/tmp/cydo-task-72390/oc-forms-4uUmoI/ws"},"data":{"form":{"id":"frm_2a9119ea1001r1T3RoJd7Sarta","sessionID":"global","title":"forms is requesting input","metadata":{"kind":"mcp-elicitation","server":"forms","message":"Simple form message"},"fields":[{"key":"field","title":"Field title","required":true,"type":"string"}]}}}`;
	enum alreadySettled = `{"_tag":"FormAlreadySettledError","id":"frm_2a9119ea1001r1T3RoJd7Sarta","message":"Form already settled: frm_2a9119ea1001r1T3RoJd7Sarta"}`;

	auto session = testSession();
	session.fold_.onFormCreated = &session.handleMcpForm;
	string[] shown, requests;
	int settled;
	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode form cancellation after interrupt", { session.server_.close(); fixture.stop(); });
	scope (exit) fixture.stop();
	session.onDialogRequested = (AgentDialog dialog) {
		shown ~= dialog.id;
	};
	session.onDialogSettled = (string id) {
		assert(id == priorId && (priorId !in session.forms_));
		assert(!session.interruptPending_);
		assert(shown == [priorId, testMcpFormId]);
		assert((testMcpFormId in session.forms_) && !session.forms_[testMcpFormId].cancelling);
		++settled;
		guard.cancel();
		session.server_.close();
		fixture.stop();
	};
	fixture = LoopbackFixture.start((request, conn) {
		requests ~= request.method;
		auto response = new HttpResponse;
		if (requests.length == 1)
		{
			assert(request.method == "POST" && request.resource == testSessionPath ~ "/interrupt");
			assert(session.interruptPending_);
			session.receiveEvent(testMcpForm);
			assert(shown == [priorId, testMcpFormId]);
			jsonResponse(response, `{"interrupted":true}`);
		}
		else
		{
			assert(requests.length == 2 && request.method == "DELETE"
				&& request.resource == "/api/session/global/form/" ~ priorId);
			jsonResponse(response, alreadySettled);
			response.status = HttpStatusCode.Conflict;
		}
		conn.sendResponse(response);
	});
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");

	session.receiveEvent(priorForm);
	session.interrupt();
	socketManager.loop();
	guard.assertNotFired();
	assert(requests == ["POST", "DELETE"] && settled == 1);
}

@("OpenCode one-shot fetches a successful terminal answer only")
unittest
{
	assert(oneShotSucceeded(TurnResultEvent(subtype: "success", end_reason: TurnEndReason.completed)));
	assert(!oneShotSucceeded(TurnResultEvent(subtype: "interrupted", end_reason: TurnEndReason.interrupted)));
	assert(!oneShotSucceeded(TurnResultEvent(subtype: "error", is_error: true)));
}

@("OpenCode repeated End waits for a late accepted receipt and the running turn")
unittest
{
	auto session = testSession();
	bool accepted;
	int terminals, echoes, waits;
	session.onOutput = (row) {
		auto kind = translatedEventHead(row.translated).type;
		assert(kind != "agent/unrecognized", row.translated);
		if (kind == "turn/result")
			++terminals;
		if (kind == "item/started")
		{
			++echoes;
			assert(accepted && translatedEventAs!ItemStartedEvent(row.translated).correlation_id == "nonce");
		}
	};

	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode admission drain", { session.server_.close(); fixture.stop(); });
	scope (exit) fixture.stop();
	fixture = LoopbackFixture.start((request, conn) {
		auto response = new HttpResponse;
		if (request.resource == testSessionPath ~ "/prompt")
		{
			auto id = jsonParse!Prompt(cast(string) request.data[].joinData().toGC()).id;
			session.end(EndMode.finishTurn);
			session.end(EndMode.finishTurn);
			assert(!session.server_.client.closed);
			inboxFrame(session, "enqueued", id);
			setAdmissionResponse(response, id);
		}
		else if (isTestIdleLookup(request))
			jsonResponse(response, completedMessagePage);
		else
		{
			assert(request.method == "POST" && request.resource == testWaitPath && ++waits == 1);
			assert(accepted && echoes == 1 && terminals == 1);
			response.status = HttpStatusCode.NoContent;
		}
		conn.sendResponse(response);
	});
	session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	execution(session, "started");
	session.sendWithReceiptDecision([ContentBlock("text", "hello")], "nonce", false, {
		assert(session.ending_.begun && session.output_.hasHeldOutput);
		return null;
	}).then((AgentSubmissionReceipt receipt) {
		assert(receipt == AgentSubmissionReceipt.appServerAccepted);
		accepted = true;
		execution(session, "succeeded");
	}).ignoreResult();
	socketManager.loop();
	guard.assertNotFired();
	assert(session.closing_ && session.server_.client.closed && waits == 1);
}

version (unittest)
{
	import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
	import ae.net.http.server : HttpServerConnection;
	import ae.sys.data : Data;
	import ae.sys.dataset : DataVec, joinData;
	import cydo.foundation.testing : HangGuard, drainNextTicks;
	import std.string : representation;

	private enum testSessionPath = "/api/session/root";
	private enum testWaitPath = "/api/experimental/session/root/wait";

	private void jsonResponse(HttpResponse response, string body)
	{
		response.status = HttpStatusCode.OK;
		response.headers["Content-Type"] = "application/json";
		response.data = DataVec(Data(body.representation));
	}

	private string inboxRecord(string id, string type, string text)
	{
		return `{"id":` ~ toJson(id) ~ `,"sessionID":"root","time":{"created":1},"type":` ~ toJson(type)
			~ `,"delivery":"steer","payload":{"text":` ~ toJson(text) ~ "}}";
	}

	private void setAdmissionResponse(HttpResponse response, string id)
	{
		jsonResponse(response, `{"data":` ~ inboxRecord(id, "user", "hello") ~ "}");
	}

	// GET /message?limit=200&order=desc responses from OpenCode 2.5.1:
	// empty before admission, then a completed or interrupted execution.
	private enum emptyMessagePage = `{"data":[],"cursor":{"previous":null,"next":null}}`;
	private enum completedMessagePage = `{"data":[{"id":"msg_284cc2887001vksLRPfenWolkH","time":{"created":1797524301959},"type":"idle","outcome":"succeeded"},{"id":"msg_284cc2862001Ov92O2th74WeAF","time":{"created":1797524301929,"firstToken":1797524301948,"streamed":1797524301954,"completed":1797524301955},"type":"assistant","agent":"build","model":{"id":"claude-sonnet-4-6","providerID":"anthropic","variant":"default"},"content":[{"type":"text","text":"verification-eof-fence"}],"finish":"stop","rawFinish":"end_turn","cost":0.00036,"tokens":{"input":10,"output":22,"reasoning":0,"cache":{"read":0,"write":0}}},{"id":"msg_284cc2655001n6rJZuHqJJQl61","time":{"created":1797524301908},"text":"reply with \"verification-eof-fence\"","type":"user"}],"cursor":{"previous":"eyJpZCI6Im1zZ18yODRjYzI4ODcwMDF2a3NMUlBmZW5Xb2xrSCIsIm9yZGVyIjoiZGVzYyIsImRpcmVjdGlvbiI6InByZXZpb3VzIn0","next":"eyJpZCI6Im1zZ18yODRjYzI2NTUwMDFuNnJKWnVIcUpKUWw2MSIsIm9yZGVyIjoiZGVzYyIsImRpcmVjdGlvbiI6Im5leHQifQ"}}`;
	private enum interruptedMessagePage = `{"data":[{"id":"msg_284cd85cf001njIEUq5HZv9xIj","time":{"created":1797524391375},"type":"idle","outcome":"interrupted"},{"id":"msg_284cd83c3001fdHzgLo4Npgfyv","time":{"created":1797524391341},"text":"reply with \"verification-eof-fence\"","type":"user"}],"cursor":{"previous":"eyJpZCI6Im1zZ18yODRjZDg1Y2YwMDFuaklFVXE1SFp2OXhJaiIsIm9yZGVyIjoiZGVzYyIsImRpcmVjdGlvbiI6InByZXZpb3VzIn0","next":"eyJpZCI6Im1zZ18yODRjZDgzYzMwMDFmZEh6Z0xvNE5wZ2Z5diIsIm9yZGVyIjoiZGVzYyIsImRpcmVjdGlvbiI6Im5leHQifQ"}}`;
	private enum completedEventId = "evt_284cc2887001vksLRPfenWolkH";
	private enum interruptedEventId = "evt_284cd85cf001njIEUq5HZv9xIj";

	private enum emptyContextUsage = `{"data":{"throughSeq":0,"window":{"measured":0,"limit":0}}}`;

	private bool isTestContextUsage(HttpRequest request, string id = "root")
	{
		return request.method == "GET" && request.resource == "/api/experimental/session/" ~ id ~ "/context/usage";
	}

	private bool isTestIdleLookup(HttpRequest request)
	{
		return request.method == "GET" && request.resource == testSessionPath ~ "/message?limit=200&order=desc";
	}

	private string frameJson(string type, string data, long seq)
	{
		auto id = type == "session.execution.interrupted" ? interruptedEventId : completedEventId;
		return `{"id":` ~ toJson(id) ~ `,"created":1,"type":` ~ toJson(type)
			~ `,"durable":{"aggregateID":"root","seq":` ~ seq.to!string ~ `,"version":1},"data":` ~ data ~ "}";
	}

	private void frame(OpencodeSession session, string type, string data, long seq = 1)
	{
		session.receiveEvent(frameJson(type, data, seq));
	}

	private void execution(OpencodeSession session, string phase)
	{
		frame(session, "session.execution." ~ phase, phase == "interrupted"
			? `{"sessionID":"root","reason":"user"}` : `{"sessionID":"root"}`);
	}

	private void inboxFrame(OpencodeSession session, string phase, string id, string type = "user")
	{
		auto data = `{"sessionID":"root","inboxID":` ~ toJson(id);
		if (phase == "enqueued")
			data ~= `,"item":{"type":` ~ toJson(type) ~ `,"delivery":"steer","payload":{"text":"hello"}}`;
		frame(session, "session.inbox." ~ phase, data ~ "}");
	}

	private OpencodeSession testSession()
	{
		auto session = new OpencodeSession;
		session.id_ = "root";
		session.fold_ = new OpencodeSessionFold("root");
		session.fold_.onProtocolFailure = &session.fail;
		session.opening_ = false;
		session.reportOpenedModel(null, null);
		session.readiness_.open();
		session.onPublishedStateChanged = null;
		return session;
	}
}

version (linux) version (unittest)
private void assertOpencodeLeaseEnvironment(bool isolated, bool bubblewrap = false)
{
	import cydo.foundation.platform.process : resolveSpawnExecutable;
	import cydo.foundation.testing : TestDir;
	import std.conv : octal;
	import std.file : readText, setAttributes, write;

	auto scratch = TestDir("opencode-lease-env");
	auto passwordFile = buildPath(scratch.path, "password");
	auto configFile = buildPath(scratch.path, "config");
	enum stalePassword = "configured stale password";
	auto executable = buildPath(scratch.path, "lease-probe");
	write(executable, "#!" ~ resolveSpawnExecutable("sh") ~ " -e\n" ~ q"SH
		umask 077
		printf '%s' "${OPENCODE_PASSWORD-}" > password
		printf '%s' "${OPENCODE_CONFIG_CONTENT-}" > config
		printf '%s' "${OPENCODE_DISABLE_AUTOUPDATE-}" > autoupdate
		IFS= read -r readiness < readiness
		printf '%s\n' "$readiness"
		while IFS= read -r line; do :; done
SH");
	setAttributes(executable, octal!700);

	LinuxLaunchRecipe recipe;
	if (bubblewrap)
		recipe.bwrapArgs = [resolveSpawnExecutable("bwrap"), "--dev-bind", "/", "/"];
	auto launch = testLaunch(executable: executable,
		spec: ProcessSpec(cwd: scratch.path, replaceEnvironment: isolated, env: [
		"OPENCODE_PASSWORD": stalePassword,
		"OPENCODE_CONFIG_CONTENT": "{}",
		"OPENCODE_DISABLE_AUTOUPDATE": "0",
	]), recipe: recipe, isolation: !isolated ? LaunchIsolation.windowsNative
		: bubblewrap ? LaunchIsolation.bubblewrap : LaunchIsolation.disabledByConfig).launch;

	string previousPassword;
	foreach (instruction; ["first lease = session instructions", "second lease = session instructions"])
	{
		string childPassword;
		auto fixture = LoopbackFixture.start((request, conn) {
			childPassword = readText(passwordFile);
			auto response = new HttpResponse;
			response.status = childPassword.length && request.headers.get("Authorization", "") == basicAuthHeader(childPassword)
				? HttpStatusCode.NoContent : HttpStatusCode.Unauthorized;
			conn.sendResponse(response);
		});
		scope (exit) fixture.stop();
		write(buildPath(scratch.path, "readiness"), toJson(["url": fixture.baseUrl]) ~ "\n");

		auto config = OpenCodeConfig(instructions: [instruction]);
		auto worker = new NativeServer;
		auto guard = HangGuard("OpenCode lease environment", { worker.lease.kill(); fixture.stop(); });
		scope (exit) guard.cancel();
		string failure;
		bool authorized;
		int[] exits;
		worker.onFailure = (reason) { failure = reason; worker.close(); };
		worker.onExit = (status) { exits ~= status; fixture.stop(); guard.cancel(); };
		worker.events.onConnected = (string) {
			worker.client.request("GET", "/").then((response) {
				authorized = response.status == 204;
				worker.close();
			}, (error) { worker.onFailure(error.msg); }).ignoreResult();
		};
		worker.start(launch, config, null);
		socketManager.loop();
		guard.assertNotFired();
		assert(failure is null, failure);
		assert(authorized && exits == [0]);
		assert(childPassword != stalePassword && childPassword != previousPassword,
			"Expected a fresh password in the child");
		assert(readText(configFile) == toJson(config), "Expected this lease's configuration in the child");
		assert(readText(buildPath(scratch.path, "autoupdate")) == "1",
			"Expected the lease to disable autoupdate in the child");
		previousPassword = childPassword;
	}
}

version (linux)
@("OpenCode's direct and env-isolated children receive fresh lease credentials and config")
unittest
{
	assertOpencodeLeaseEnvironment(false);
	assertOpencodeLeaseEnvironment(true);
}

version (linux)
@("OpenCode's Bubblewrap child receives fresh lease credentials and config")
unittest
{
	import cydo.foundation.testing : externalTestsEnabled;

	if (externalTestsEnabled("OpenCode lease environment in real bwrap"))
		assertOpencodeLeaseEnvironment(true, true);
}

@("OpenCode delivers the terminal while the shell is active before folding a held background wake")
unittest // D1
{
	auto session = testSession();
	auto hold = new SessionOutput.Barrier;
	session.output_.hold(hold);
	string[] interesting;
	session.onOutput = (row) {
		auto type = translatedEventHead(row.translated).type;
		assert(type != "agent/unrecognized", row.translated);
		if (type == "turn/result")
		{
			interesting ~= type;
			assert(session.backgroundWork.length == 1 && session.backgroundWork[0].id == "sh");
		}
		if (type == "item/started" && translatedEventAs!ItemStartedEvent(row.translated).is_synthetic)
			interesting ~= "synthetic";
		if (type == "turn/working")
		{
			if (interesting.length)
				assert(!session.backgroundWork.length);
			interesting ~= type;
		}
	};
	execution(session, "started");
	frame(session, "session.tool.input.started", `{"sessionID":"root","assistantMessageID":"m1","id":"tool","name":"shell"}`);
	frame(session, "session.tool.called", `{"sessionID":"root","assistantMessageID":"m1","id":"tool","input":{"command":"echo hello"},"executed":false}`);
	session.receiveEvent(`{"id":"evt","created":1,"type":"session.tool.success","durable":{"aggregateID":"root","seq":1,"version":2},"data":{"sessionID":"root","assistantMessageID":"m1","id":"tool","content":[{"type":"text","text":"running"}],"metadata":{"status":"running","shellID":"sh"},"executed":false}}`);
	execution(session, "succeeded");
	session.receiveEvent(`{"id":"evt","created":2,"type":"shell.exited","data":{"id":"sh","status":"exited","exit":0}}`);
	inboxFrame(session, "enqueued", "synthetic", "synthetic");
	session.receiveEvent(`{"id":"evt","created":3,"type":"experimental.job.updated","data":{"info":{"kind":"shell","id":"job","sessionID":"root","status":"completed","time":{"started":1,"completed":2},"shellID":"sh","command":"echo hello"}}}`);
	execution(session, "started");
	inboxFrame(session, "delivered", "synthetic");
	session.output_.commit(hold);
	drainNextTicks();
	assert(interesting == ["turn/working", "turn/result", "synthetic", "turn/working"], toJson(interesting));
}

version (linux) version (unittest)
{
	private OpencodeSession readyOwnerWithChildRoutes(out AgentSession[2] children)
	{
		auto session = testSession();
		session.onResourceDiscovered = (ref ResourceDiscovery discovered) => true;
		foreach (i, id; ["a", "b", "unattached"])
		{
			auto identity = ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, id), null, id);
			session.discoverChild(identity, "root", "");
			if (i < children.length)
				children[i] = session.attachResource(identity);
		}
		return session;
	}

	package(cydo) enum OpencodeFixtureClosure { leaseExit, failure, end }

	package(cydo) void runOpencodeClosureFixture(OpencodeFixtureClosure closure,
		void delegate(AgentSession owner, AgentSession[2] children, void delegate() close) ready)
	{
		import cydo.foundation.platform.process : resolveSpawnExecutable;
		import cydo.foundation.testing : TestDir;
		import std.conv : octal;
		import std.file : setAttributes, write;

		auto scratch = TestDir("opencode-catalog-closure");
		auto executable = buildPath(scratch.path, "lease");
		write(executable, "#!" ~ resolveSpawnExecutable("sh") ~ " -e\n" ~
			q"SH
		printf '%s\n' '{"url":"http://127.0.0.1:1"}'
		while IFS= read -r line; do :; done
SH");
		setAttributes(executable, octal!700);

		AgentSession[2] children;
		auto session = readyOwnerWithChildRoutes(children);
		auto server = session.server_;
		auto guard = HangGuard("OpenCode catalog closure", { server.lease.kill(); });
		scope (exit) guard.cancel();

		EndingCause[] endings;
		bool exited;
		session.onEnding = (cause, reason) { endings ~= cause; };
		session.onExit = (status) { exited = true; guard.cancel(); };
		server.onFailure = &session.fail;
		server.onExit = &session.processExited;
		server.events.onConnected = (string) {
			ready(session, children, {
				final switch (closure)
				{
				case OpencodeFixtureClosure.leaseExit: server.lease.close(); break;
				case OpencodeFixtureClosure.failure: session.fail("test transport failure"); break;
				case OpencodeFixtureClosure.end: session.end(EndMode.terminate); break;
				}
			});
		};
		auto launch = testLaunch(executable: executable,
			spec: ProcessSpec(cwd: scratch.path)).launch;
		server.start(launch, OpenCodeConfig.init, null);
		session.process.onStateChanged = &session.announceState;

		socketManager.loop();
		guard.assertNotFired();
		assert(exited);
		final switch (closure)
		{
		case OpencodeFixtureClosure.leaseExit: assert(endings == [EndingCause.exited]); break;
		case OpencodeFixtureClosure.failure: assert(endings == [EndingCause.lost]); break;
		case OpencodeFixtureClosure.end: assert(endings == [EndingCause.requested]); break;
		}
	}
}

version (linux)
@("OpenCode owner and child hooks never hold stale published state across closure and exit")
unittest
{
	import cydo.agent.contract : ResourceLiveState;
	import cydo.agent.drivers.opencode : OpencodeAgent;
	import cydo.foundation.testing : TestDir;
	import cydo.agent.contract : ActionState, ActionSupport;
	import std.algorithm : splitter;

	static struct OwnerRow
	{
		InputState input;
		bool alive, canKill, inputClosed;
		string pauseUnavailable;
	}

	static struct ChildRow
	{
		InputState input;
		bool alive, inputClosed;
		ActionSupport caps;
	}

	auto agent = new OpencodeAgent;
	string[] staleAtExit;
	foreach (switching; [false, true])
	foreach (row; ["end", "fail", "exit", "end-fail", "fail-end"])
	{
		auto scratch = TestDir("opencode-published-exit");
		AgentSession[2] children;
		auto session = readyOwnerWithChildRoutes(children);
		auto lease = session.server_.lease;
		auto guard = HangGuard("OpenCode published lease exit", { lease.kill(); });
		scope (exit) guard.cancel();

		OwnerRow ownerRow(InputState input)
		{
			return OwnerRow(input, session.alive, session.canKill, session.inputClosed, session.pauseUnavailable);
		}

		ChildRow childRow(AgentSession child, InputState input)
		{
			auto caps = agent.capabilities(TaskResourceKind.opencode_session, ResourceLiveState(
				ownerAlive: session.alive, routeAttached: child.alive,
				routeInputOpen: session.alive && !session.inputClosed && child.alive && !child.inputClosed));
			return ChildRow(input, child.alive, child.inputClosed, caps);
		}

		OwnerRow[] ownerSeen;
		ChildRow[][2] childSeen;
		size_t[2] beforeExit;
		EndingCause[] endings;
		bool exited;
		auto hold = new SessionOutput.Barrier;

		void bindChild(size_t i, AgentSession child)
		{
			child.onPublishedStateChanged = { childSeen[i] ~= childRow(child, child.publishedInputState); };
			childSeen[i] ~= childRow(child, child.publishedInputState);
		}

		bool fresh()
		{
			assert(session.publishedInputState == session.inputState);
			bool current = ownerSeen[$ - 1] == ownerRow(session.inputState);
			foreach (i, child; children)
			{
				assert(child.publishedInputState == child.inputState);
				current &= childSeen[i][$ - 1] == childRow(child, child.inputState);
			}
			return current;
		}

		lease.onExit = (status) {
			session.processExited(status);
			assert(!endings.length);
			auto owner = ownerSeen[$ - 1];
			assert(!owner.alive && !owner.canKill && owner.input == InputState.busy);
			bool current = fresh();
			foreach (i, seen; childSeen)
				current &= seen.length > beforeExit[i] && seen[$ - 1].alive && seen[$ - 1].caps.respond != ActionState.available;
			if (!current)
				staleAtExit ~= row ~ (switching ? "/switching" : "/ready");
			session.output_.commit(hold);
		};
		lease.onReady = (string) {
			assert(session.alive && session.canKill);
			session.switching_ = switching;
			session.onPublishedStateChanged = { ownerSeen ~= ownerRow(session.publishedInputState); };
			ownerSeen ~= ownerRow(session.publishedInputState);
			foreach (i, child; children)
				bindChild(i, child);
			assert(fresh());
			assert(session.publishedInputState == (switching ? InputState.busy : InputState.ready));
			if (row == "end" || row == "end-fail")
			{
				execution(session, "started");
				assert(fresh());
			}
			session.output_.hold(hold);
			foreach (step; row.splitter('-'))
			{
				switch (step)
				{
				case "end": session.end(EndMode.finishTurn); break;
				case "fail": session.fail("test transport failure"); break;
				case "exit": lease.close(); break;
				default: assert(false);
				}
				assert(fresh());
			}
			if (row != "exit")
			{
				auto owner = ownerSeen[$ - 1];
				assert(owner.inputClosed && owner.input == InputState.busy && owner.alive && owner.canKill);
				foreach (seen; childSeen)
				{
					auto child = seen[$ - 1];
					assert(child.inputClosed && child.input == InputState.busy && child.alive);
					assert(child.caps.respond == ActionState.available && child.caps.send == ActionState.routeInputClosed
						&& child.caps.draft == ActionState.routeInputClosed);
				}
			}
			foreach (i, seen; childSeen)
				beforeExit[i] = seen.length;
			if (row == "end")
				lease.close();
		};
		session.onEnding = (cause, reason) {
			endings ~= cause;
			assert(session.publishedInputState == InputState.busy);
		};
		session.onExit = (status) {
			assert(status == 0);
			exited = true;
			guard.cancel();
		};
		lease.start(["sh", "-ec", `printf '%s\n' '{"url":"http://127.0.0.1:1"}'; cat >/dev/null`], null, scratch.path);
		socketManager.loop();
		guard.assertNotFired();
		assert(exited && fresh());
		foreach (seen; childSeen)
			assert(!seen[$ - 1].alive);
		switch (row)
		{
		case "end": assert(endings == [EndingCause.requested]); break;
		case "fail", "fail-end": assert(endings == [EndingCause.lost]); break;
		case "exit": assert(endings == [EndingCause.exited]); break;
		case "end-fail": assert(endings == [EndingCause.requested, EndingCause.lost]); break;
		default: assert(false);
		}
	}
	assert(!staleAtExit.length, "Stale child publication at C2: " ~ toJson(staleAtExit));
}

@("OpenCode delivers a held terminal before exit and ending callbacks")
unittest // D2
{
	auto session = testSession();
	string[] order;
	auto hold = new SessionOutput.Barrier;
	session.output_.hold(hold);
	session.onOutput = (row) { order ~= translatedEventHead(row.translated).type; };
	session.onEnding = (cause, reason) {
		assert(cause == EndingCause.exited);
		order ~= "ending";
	};
	session.onExit = (status) {
		assert(status == 0 && !session.fold_.inExecution);
		order ~= "exit";
	};
	execution(session, "started");
	execution(session, "succeeded");
	session.processExited(0);
	session.output_.commit(hold);
	drainNextTicks();
	assert(order == ["turn/working", "turn/result", "ending", "exit"], toJson(order));
}

@("OpenCode receipt settles only on matching HTTP admission and never correlates rejected echoes")
unittest // D3, D11–D15
{
	foreach (index, status; [200, 201, 204, 409, 400, 0, 0])
	{
		auto session = testSession();
		const sendsEcho = status == 200 || status == 400 || index == 5;
		const accepted = status == 200;
		string id;
		bool earlierRow, decided, settled, ending, sawEcho, forbidden;
		auto hold = new SessionOutput.Barrier;
		session.output_.hold(hold);
		session.onOutput = (row) {
			auto kind = translatedEventHead(row.translated).type;
			if (kind == "turn/working")
				earlierRow = true;
			else if (kind == "item/started")
			{
				assert(settled);
				auto item = translatedEventAs!ItemStartedEvent(row.translated);
				assert(item.uuid == id && item.correlation_id == (accepted ? "nonce" : null));
				sawEcho = true;
			}
			else if (kind == "agent/unrecognized")
			{
				assert(status == 409 && row.raw.length);
				forbidden = true;
			}
		};
		session.onEnding = (cause, reason) {
			assert(cause == EndingCause.lost && !accepted);
			ending = true;
		};
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode receipt boundaries", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		fixture = LoopbackFixture.start((request, conn) {
			assert(earlierRow && request.resource == testSessionPath ~ "/prompt");
			id = jsonParse!Prompt(cast(string) request.data[].joinData().toGC()).id;
			if (sendsEcho)
				inboxFrame(session, "enqueued", id);
			assert(!sawEcho);
			if (status == 0)
			{
				session.server_.client.close();
				return;
			}
			auto response = new HttpResponse;
			if (status == 200)
				setAdmissionResponse(response, id);
			else if (status == 201)
			{
				setAdmissionResponse(response, "wrong-id");
				response.status = HttpStatusCode.OK;
			}
			else if (status == 204)
				response.status = HttpStatusCode.NoContent;
			else
			{
				jsonResponse(response, `{"error":"rejected by native server"}`);
				response.status = cast(HttpStatusCode) status;
			}
			conn.sendResponse(response);
		});
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
		execution(session, "started");
		session.sendWithReceiptDecision([ContentBlock("text", "hello")], "nonce", false, {
			assert(accepted && !decided && !ending);
			decided = true;
			return null;
		}).then((AgentSubmissionReceipt) {
			assert(accepted && decided);
			settled = true;
			guard.cancel();
			fixture.stop();
		}, (Exception error) {
			assert(!accepted && !decided);
			settled = true;
			if (status == 409)
			{
				assert(error.msg.canFind("rejected by native server") && !session.inputClosed);
				inboxFrame(session, "enqueued", id);
			}
		}).ignoreResult();
		assert(!earlierRow);
		session.output_.commit(hold);
		socketManager.loop();
		guard.assertNotFired();
		assert(session.closing_ != accepted && session.server_.client.closed != accepted);
		assert(settled && sawEcho == sendsEcho && ending != accepted && forbidden == (status == 409));
	}
}

@("OpenCode process death settles the posted and the queued submission")
unittest
{
	import ae.net.asockets : DisconnectType;

	// The server's socket and its exit status are reported independently.
	foreach (exitFirst; [false, true])
	{
		auto session = testSession();
		size_t rejected, posts;
		bool exited;
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode death with a pending prompt",
			{ session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		session.onExit = (status) {
			assert(status == 137 && rejected == 2);
			exited = true;
			guard.cancel();
			fixture.stop();
		};
		fixture = LoopbackFixture.start((request, conn) {
			assert(++posts == 1 && request.resource == testSessionPath ~ "/prompt");
			assert(rejected == 0);
			if (exitFirst)
				session.processExited(137);
			conn.conn.disconnect("server process died", DisconnectType.error);
			if (!exitFirst)
				onNextTick(socketManager, { session.processExited(137); });
		});
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.server_.lease.onReadyError = (reason) {};
		foreach (text; ["posted", "queued"])
			session.sendMessage([ContentBlock("text", text)])
				.then((AgentSubmissionReceipt) { assert(false, "A dead server accepted a prompt"); },
					(Exception) { ++rejected; }).ignoreResult();
		socketManager.loop();
		guard.assertNotFired();
		assert(posts == 1 && rejected == 2 && exited);
	}
}

@("OpenCode resume seeds parked rows silently and displays them upon native delivery")
unittest
{
	foreach (assistantTail; [false, true])
	foreach (parked; [false, true])
	{
		auto session = new OpencodeSession;
		assert(!session.startupSettled);
		string[] requests, published;
		const inboxJson = `{"data":[` ~ (parked ? inboxRecord("old-user", "user", "hello") : "") ~ "]}";
		session.onOutput = (row) {
			auto kind = translatedEventHead(row.translated).type;
			assert(kind != "agent/unrecognized", row.translated);
			published ~= kind;
			if (kind == "item/started" && translatedEventAs!ItemStartedEvent(row.translated).uuid == "old-user")
				{
				assert(row.raw == inboxRecord("old-user", "user", "hello"));
				auto item = translatedEventAs!ItemStartedEvent(row.translated);
				assert(item.history_boundary.anchor == (assistantTail ? "" : "old-user"),
					"Root snapshot echo boundary must match the opening history tail");
			}
			if (kind == "user_message/consumed")
			{
				auto consumed = translatedEventAs!UserMessageConsumedEvent(row.translated);
				assert(consumed.consumed_as == (parked && consumed.uuid != "old-user" ? "steering" : "turn_start"));
				assert(consumed.correlation_id == (consumed.uuid == "old-user" ? null : "new-nonce"));
			}
		};
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode resume inbox snapshot", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		fixture = LoopbackFixture.start((request, conn) {
			if (request.resource == "/api/session?parentID=root")
			{
				requests ~= request.resource;
				auto response = new HttpResponse;
				jsonResponse(response, emptyMessagePage);
				conn.sendResponse(response);
				return;
			}
			assert(request.resource.startsWith(testSessionPath));
			auto route = request.resource[testSessionPath.length .. $];
			requests ~= route;
			auto response = new HttpResponse;
			switch (route)
			{
			case "":
				jsonResponse(response, `{"data":{"id":"root"}}`);
				break;
			case "/message?limit=200&order=asc":
				if (assistantTail)
				{
					auto page = jsonParse!MessagePage(import("opencode/child-approve.child-0.held.history.json"));
					page.cursor = typeof(page.cursor).init;
					jsonResponse(response, toJson(page));
				}
				else
					jsonResponse(response, emptyMessagePage);
				break;
			case "/inbox":
				assert(request.method == "GET");
				if (parked)
					inboxFrame(session, "enqueued", "old-user"); // The same admission races the snapshot.
				jsonResponse(response, inboxJson);
				break;
			case "/prompt":
				assert(!session.opening_ && published == ["session/init"]);
				auto id = jsonParse!Prompt(cast(string) request.data[].joinData().toGC()).id;
				inboxFrame(session, "enqueued", id);
				execution(session, "started");
				if (parked)
					inboxFrame(session, "delivered", "old-user");
				inboxFrame(session, "delivered", id);
				setAdmissionResponse(response, id);
				break;
			default:
				assert(false, route);
			}
			conn.sendResponse(response);
		});
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.openSession("root", "/work", SessionConfig.init);
		bool accepted;
		session.sendMessage([ContentBlock("text", "new")], "new-nonce").then((AgentSubmissionReceipt) {
			accepted = true;
			guard.cancel();
			fixture.stop();
		}).ignoreResult();
		socketManager.loop();
		guard.assertNotFired();
		assert(session.startupSettled);
		assert(accepted && !session.closing_ && !session.server_.client.closed);
		assert(requests == ["", "/message?limit=200&order=asc", "/inbox", "/api/session?parentID=root", "/prompt"]);
		auto oldDelivery = parked ? ["item/started", "user_message/consumed"] : null;
		assert(published == ["session/init", "item/started", "turn/working"] ~ oldDelivery
			~ ["user_message/consumed"], toJson(published));
		session.processExited(0);
		assert(session.startupSettled);
	}
}

version (Posix) version (unittest)
private ProcessLaunch loopbackHistoryLaunch(string directory, string url,
	NativeHistoryProfile profile = NativeHistoryProfile.init)
{
	import cydo.foundation.platform.process : resolveSpawnExecutable;
	import std.conv : octal;
	import std.file : setAttributes, write;

	auto launch = testLaunch(profile: profile, executable: buildPath(directory, "reader"),
		spec: ProcessSpec(cwd: directory)).launch;
	write(launch.executablePath, "#!" ~ resolveSpawnExecutable("sh") ~ "\n"
		~ "printf '%s\\n' '" ~ toJson(["url": url]) ~ "'\n"
		~ "while IFS= read -r line; do :; done\n");
	setAttributes(launch.executablePath, octal!700);
	return launch;
}

version (Posix)
@("OpenCode history includes a turn resumed during launch lookup exactly once")
unittest
{
	import cydo.agent.drivers.opencode : OpencodeAgent;
	import cydo.agent.drivers.opencode.history : MessagePage;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.algorithm.searching : count;
	import std.string : replace, splitLines;
	import std.uri : encodeComponent;

	enum persistedPage = import("opencode/text.history.json");
	enum recordedPromptId = "msg_fixture_text_1";
	enum promptText = `reply with "hello-opencode"`;
	auto frames = import("opencode/text.sse.ndjson").splitLines;
	auto root = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	auto sessionPath = "/api/session/" ~ root;
	auto messagePath = sessionPath ~ "/message?limit=200";
	auto nextCursor = jsonParse!MessagePage(persistedPage).cursor.next;
	auto dir = TestDir("opencode-history-resume");
	auto agent = new OpencodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir.sub("profile"));
	auto pending = new Promise!DriverHistoryLaunch;
	OpencodeSession owner;
	TranslatedEvent[] buffered;
	string promptId;
	bool[string] reported;
	DriverServedHistoryAgent driver = agent;
	DriverHistory history;
	Exception failure;
	bool loaded;
	size_t launchRequests;
	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode history launch lookup", { owner.server_.close(); fixture.stop(); });
	scope (exit) guard.cancel();

	driver.loadHistory(root, profile, () => owner, () => cast(const(bool[string])) reported, () {
		++launchRequests;
		return pending;
	}).then((DriverHistory result) {
		history = result;
		loaded = true;
		fixture.stop();
		guard.cancel();
	}, (Exception error) {
		failure = error;
		fixture.stop();
		guard.cancel();
	}).ignoreResult();
	drainNextTicks();
	assert(launchRequests == 1 && !loaded && failure is null);

	fixture = LoopbackFixture.start((request, conn) {
		auto response = new HttpResponse;
		if (request.method == "POST")
		{
			assert(request.resource == sessionPath ~ "/prompt");
			auto prompt = jsonParse!Prompt(cast(string) request.data[].joinData().toGC());
			assert(prompt.text == promptText);
			promptId = prompt.id;
			foreach (raw; frames[2 .. $])
				owner.receiveEvent(raw.replace(recordedPromptId, promptId));
			jsonResponse(response, `{"data":{"id":` ~ toJson(promptId) ~ `,"sessionID":` ~ toJson(root)
				~ `,"type":"user","delivery":"steer","time":{"created":1},"payload":{"text":`
				~ toJson(prompt.text) ~ "}}}");
		}
		else
		{
			assert(request.method == "GET");
			if (request.resource == sessionPath)
				jsonResponse(response, `{"data":{"id":` ~ toJson(root) ~ "}}");
			else if (request.resource == sessionPath ~ "/inbox")
				jsonResponse(response, `{"data":[]}`);
			else if (request.resource == "/api/session?parentID=" ~ root
				|| request.resource == messagePath ~ "&cursor=" ~ encodeComponent(nextCursor))
				jsonResponse(response, emptyMessagePage);
			else
			{
				assert(request.resource == messagePath ~ "&order=asc", request.resource);
				jsonResponse(response, promptId.length
					? persistedPage.replace(recordedPromptId, promptId)
					: emptyMessagePage);
			}
		}
		conn.sendResponse(response);
	});
	scope (exit) fixture.stop();

	auto launch = loopbackHistoryLaunch(dir.path, fixture.baseUrl, profile);

	owner = new OpencodeSession;
	scope (exit) owner.server_.close();
	owner.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	owner.onOutput = (row) {
		buffered ~= row;
		if (translatedEventHead(row.translated).type == "turn/result")
		{
			reported[promptId] = true;
			assert(!loaded && failure is null);
			pending.fulfill(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.failIfBusy, launch, SessionConfig.init));
		}
	};
	owner.openSession(root, dir.path, SessionConfig.init);
	owner.sendMessage([ContentBlock("text", promptText)], "resume-nonce").ignoreResult();

	socketManager.loop();
	guard.assertNotFired();
	assert(failure is null, failure ? failure.msg : null);
	assert(loaded);
	bool isResumedPrompt(TranslatedEvent row)
	{
		return translatedEventHead(row.translated).type == "item/started"
			&& translatedEventAs!ItemStartedEvent(row.translated).uuid == promptId;
	}
	assert(buffered.count!isResumedPrompt == 1, "The resumed prompt must have been buffered live");
	auto replayed = history.events.count!isResumedPrompt;
	assert(replayed == 0, "The resumed prompt was buffered live and also replayed " ~ replayed.to!string ~ " time(s)");
}

@("OpenCode EOF waits for delayed SSE until the native idle message has been folded")
unittest
{
	import ae.sys.timing : setTimeout;
	import core.time : msecs;

	foreach (order; ["wait-first", "started-first", "sse-first"])
	{
		auto session = testSession();
		int waits, lookups;
		bool accepted;
		string[] published;
		session.onOutput = (row) {
			auto kind = translatedEventHead(row.translated).type;
			assert(kind != "agent/unrecognized", row.translated);
			published ~= kind;
			if (kind == "turn/result")
				assert(translatedEventAs!TurnResultEvent(row.translated).result == "fenced reply");
		};
		enum root = `{"sessionID":"root"}`;
		auto started = frameJson("session.execution.started", root, 2);
		auto textStart = frameJson("session.text.started",
			`{"sessionID":"root","assistantMessageID":"reply","ordinal":0}`, 3);
		auto textEnd = frameJson("session.text.ended",
			`{"sessionID":"root","assistantMessageID":"reply","ordinal":0,"text":"fenced reply"}`, 4);
		auto terminal = frameJson("session.execution.succeeded", root, 5);
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode EOF catch-up", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		void releaseTerminal()
		{
			if (order == "wait-first")
				session.receiveEvent(started);
			session.receiveEvent(textStart);
			session.receiveEvent(`{"id":"delta","created":2,"type":"session.text.delta","data":{"sessionID":"root","assistantMessageID":"reply","ordinal":0,"delta":"fenced reply"}}`);
			session.receiveEvent(textEnd);
			session.receiveEvent(terminal);
		}
		void releaseAfterSnapshot()
		{
			if (!session.eofObserved_)
			{
				if (!guard.fired())
					setTimeout(&releaseAfterSnapshot, 1.msecs);
				return;
			}
			assert(!session.closing_ && !session.server_.client.closed);
			releaseTerminal();
			assert(session.closing_);
		}
		fixture = LoopbackFixture.start((request, conn) {
			auto response = new HttpResponse;
			if (request.resource == testSessionPath ~ "/prompt")
			{
				auto id = jsonParse!Prompt(cast(string) request.data[].joinData().toGC()).id;
				inboxFrame(session, "enqueued", id);
				setAdmissionResponse(response, id);
			}
			else if (isTestIdleLookup(request))
			{
				assert(++lookups == 1);
				jsonResponse(response, completedMessagePage);
				if (order != "sse-first")
					setTimeout(&releaseAfterSnapshot, 1.msecs);
			}
			else
			{
				assert(request.method == "POST" && request.resource == testWaitPath && ++waits == 1);
				assert(accepted && !session.fold_.inExecution && !session.fold_.awaitingEcho);
				session.end(EndMode.finishTurn);
				if (order != "wait-first")
					session.receiveEvent(started);
				if (order == "sse-first")
				{
					releaseTerminal();
					// A later background wake is outside the completed execution's fence.
					execution(session, "started");
				}
				response.status = HttpStatusCode.NoContent;
			}
			conn.sendResponse(response);
		});
		session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.sendMessage([ContentBlock("text", "hello")], "nonce")
			.then((AgentSubmissionReceipt) {
				accepted = true;
				session.end(EndMode.finishTurn);
				session.end(EndMode.finishTurn);
			}).ignoreResult();
		socketManager.loop();
		guard.assertNotFired();
		assert(session.closing_ && session.server_.client.closed && waits == 1 && lookups == 1);
		assert(published == ["item/started", "turn/working", "item/started", "item/delta", "item/completed", "turn/result"]
			~ (order == "sse-first" ? ["turn/working"] : null), toJson(published));
	}
}

@("OpenCode EOF wait does not block a permission reply needed for native progress")
unittest
{
	enum permissionFrame = `{"id":"evt_permission","created":2,"type":"permission.asked","data":{"id":"ask","sessionID":"root","action":"shell","resources":["echo hello"],"source":{"type":"tool","messageID":"m1","id":"tool"}}}`;
	foreach (dropReply; [false, true])
	foreach (toolName; ["shell", "mcp__cydo__Ask"])
	{
		auto session = testSession();
		session.fold_.onPermissionAsked = &session.askPermission;
		session.onPreToolUse = (request) => ToolCallRuling(ToolCallDecision.ask);
		session.onToolPermissionRequest = (prompt, escalation) {
			assert(!prompt.allowForSession && !prompt.denyReason);
			return resolve(`{"behavior":"allow"}`);
		};
		HttpServerConnection waitConnection;
		int replies, terminals, admissions;
		session.onToolAdmission = (request) {
			assert(request.toolUseId == "tool");
			++admissions;
			return resolve();
		};
		bool lost;
		session.onEnding = (cause, reason) {
			if (cause == EndingCause.lost)
			{
				assert(dropReply && reason.canFind("OpenCode HTTP request failed") && reason.canFind(permissionFrame), reason);
				lost = true;
			}
		};
		session.onOutput = (row) {
			auto kind = translatedEventHead(row.translated).type;
			assert(kind != "agent/unrecognized", row.translated);
			if (kind == "turn/result")
				++terminals;
		};
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode permission reply during EOF wait", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		fixture = LoopbackFixture.start((request, conn) {
			auto response = new HttpResponse;
			if (request.resource == testWaitPath)
			{
				assert(waitConnection is null && request.method == "POST");
				waitConnection = conn;
				frame(session, "session.execution.started", `{"sessionID":"root"}`, 1);
				frame(session, "session.tool.input.started",
					`{"sessionID":"root","assistantMessageID":"m1","id":"tool","name":` ~ toJson(toolName) ~ "}", 2);
				frame(session, "session.tool.called",
					`{"sessionID":"root","assistantMessageID":"m1","id":"tool","input":{"command":"echo hello"},"executed":false}`, 3);
				session.receiveEvent(permissionFrame);
				return;
			}
			if (isTestIdleLookup(request))
				jsonResponse(response, completedMessagePage);
			else
			{
				assert(request.resource == testSessionPath ~ "/permission/ask/reply" && request.method == "POST");
				assert(waitConnection && ++replies == 1 && !session.closing_);
				if (dropReply)
				{
					conn.conn.disconnect("fixture dropped permission reply");
					return;
				}
				frame(session, "session.execution.succeeded", `{"sessionID":"root"}`, 4);
				response.status = HttpStatusCode.NoContent;
				auto waited = new HttpResponse;
				waited.status = HttpStatusCode.NoContent;
				waitConnection.sendResponse(waited);
			}
			conn.sendResponse(response);
		});
		session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.end(EndMode.finishTurn);
		socketManager.loop();
		guard.assertNotFired();
		assert(session.closing_ && session.server_.client.closed && replies == 1 && terminals == (dropReply ? 0 : 1) && lost == dropReply);
		assert(admissions == (toolName == "shell" ? 1 : 0), "CyDo calls must bypass native admission");
	}
}

@("OpenCode admits a native tool only after its policy and user prompt allow it")
unittest
{
	import ae.sys.dataset : joinData;

	enum permissionFrame = `{"id":"evt_permission","created":2,"type":"permission.asked","data":{"id":"ask","sessionID":"root","action":"shell","resources":["echo hello"],"source":{"type":"tool","messageID":"m1","id":"tool"}}}`;
	struct Case { ToolCallDecision policy; string answer; string[] order; string decision; }
	foreach (scenario; [
		Case(ToolCallDecision.deny, null, ["reply"], "reject"),
		Case(ToolCallDecision.ask, "deny", ["prompt", "answer", "reply"], "reject"),
		Case(ToolCallDecision.ask, "allow", ["prompt", "answer", "admit", "reply"], "once"),
		Case(ToolCallDecision.allow, null, ["admit", "reply"], "once"),
	])
	{
		auto session = testSession();
		session.fold_.onPermissionAsked = &session.askPermission;
		session.onPreToolUse = (request) => ToolCallRuling(scenario.policy);
		string[] order;
		string decision;
		auto prompt = new Promise!string;
		session.onToolPermissionRequest = (request, escalation) {
			order ~= "prompt";
			// The user answers on a later tick, after the driver has had a chance to admit.
			onNextTick(socketManager, {
				onNextTick(socketManager, {
					order ~= "answer";
					prompt.fulfill(`{"behavior":"` ~ scenario.answer ~ `"}`);
				});
			});
			return prompt;
		};
		session.onToolAdmission = (request) {
			order ~= "admit";
			return resolve();
		};
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode permission ordering", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		fixture = LoopbackFixture.start((request, conn) {
			@JSONPartial static struct Reply { string decision; }
			assert(request.resource == testSessionPath ~ "/permission/ask/reply");
			decision = jsonParse!Reply(cast(string) request.data[].joinData().toGC()).decision;
			order ~= "reply";
			auto response = new HttpResponse;
			response.status = HttpStatusCode.NoContent;
			conn.sendResponse(response);
			onNextTick(socketManager, {
				guard.cancel();
				session.server_.client.close();
				fixture.stop();
			});
		});
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		frame(session, "session.execution.started", `{"sessionID":"root"}`, 1);
		frame(session, "session.tool.input.started",
			`{"sessionID":"root","assistantMessageID":"m1","id":"tool","name":"shell"}`, 2);
		frame(session, "session.tool.called",
			`{"sessionID":"root","assistantMessageID":"m1","id":"tool","input":{"command":"echo hello"},"executed":false}`, 3);
		session.receiveEvent(permissionFrame);
		socketManager.loop();
		guard.assertNotFired();
		assert(order == scenario.order && decision == scenario.decision,
			scenario.answer ~ " " ~ decision ~ " " ~ order.length.to!string);
	}
}

@("OpenCode accepts stale permission and form settlements for the matching request only")
unittest
{
	enum permissionFrame = `{"id":"evt_permission","created":2,"type":"permission.asked","data":{"id":"per_probe","sessionID":"root","action":"shell","resources":["echo hello"],"source":{"type":"tool","messageID":"m1","id":"tool"}}}`;
	enum formFrame = `{"id":"evt_form","created":2,"type":"form.created","data":{"form":{"id":"frm_probe","sessionID":"global","title":"Probe","fields":[{"key":"name","title":"Name","required":true,"type":"string"}]}}}`;
	// Response bodies captured from the pinned 2.5.1 CLI.
	enum stalePermission = `{"_tag":"PermissionNotFoundError","requestID":"per_probe","message":"Permission request not found: per_probe"}`;
	enum staleForm = `{"_tag":"FormAlreadySettledError","id":"frm_probe","message":"Form already settled: frm_probe"}`;

	foreach (permission; [true, false])
	foreach (stale; [true, false])
	{
		auto session = testSession();
		session.fold_.onPermissionAsked = &session.askPermission;
		session.fold_.onFormCreated = (const ref FormCreatedData form, string directory, string raw) {
			session.cancelForm(form, directory, raw, null);
		};
		session.onPreToolUse = (request) => ToolCallRuling(ToolCallDecision.allow);
		auto raw = permission ? permissionFrame : formFrame;
		int settlements, prompts, terminals;
		bool nativeSettled, lost;
		session.onOutput = (row) {
			auto kind = translatedEventHead(row.translated).type;
			assert(kind != "agent/unrecognized" && kind != "agent/notice", row.translated);
			if (kind == "turn/result" && ++terminals == 2)
				session.end(EndMode.terminate);
		};
		session.onEnding = (cause, reason) {
			if (cause == EndingCause.lost)
			{
				assert(!stale && reason.canFind(raw), reason);
				lost = true;
			}
		};
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode stale native settlement", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		fixture = LoopbackFixture.start((request, conn) {
			auto response = new HttpResponse;
			if (request.resource == testSessionPath ~ "/interrupt")
			{
				assert(request.method == "POST" && !nativeSettled);
				session.receiveEvent(raw);
				// The driver queues the reply behind Interrupt. Native settlement
				// happens before the next request, with its SSE terminal still held.
				onNextTick(socketManager, {
					nativeSettled = true;
					jsonResponse(response, `{"interrupted":true}`);
					conn.sendResponse(response);
				});
				return;
			}
			else if (isTestContextUsage(request))
				jsonResponse(response, emptyContextUsage);
			else if (request.resource == testSessionPath ~ "/prompt")
			{
				assert(stale && ++prompts == 1 && settlements == 1 && !session.closing_);
				auto id = jsonParse!Prompt(cast(string) request.data[].joinData().toGC()).id;
				inboxFrame(session, "enqueued", id);
				execution(session, "started");
				inboxFrame(session, "delivered", id);
				execution(session, "succeeded");
				setAdmissionResponse(response, id);
			}
			else
			{
				assert(nativeSettled && ++settlements == 1 && session.fold_.inExecution);
				if (permission)
				{
					assert(request.method == "POST" && request.resource == testSessionPath ~ "/permission/per_probe/reply");
					jsonResponse(response, stale ? stalePermission
						: `{"_tag":"PermissionNotFoundError","requestID":"per_other","message":"Permission request not found: per_other"}`);
					response.status = HttpStatusCode.NotFound;
				}
				else
				{
					assert(request.method == "DELETE" && request.resource == "/api/session/global/form/frm_probe");
					jsonResponse(response, stale ? staleForm
						: `{"_tag":"FormNotFoundError","id":"frm_probe","message":"Form not found: frm_probe"}`);
					response.status = stale ? HttpStatusCode.Conflict : HttpStatusCode.NotFound;
				}
				if (stale)
				{
					execution(session, "interrupted");
					session.sendMessage([ContentBlock("text", "next turn")], "next").ignoreResult();
				}
			}
			conn.sendResponse(response);
		});
		session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		execution(session, "started");
		frame(session, "session.tool.input.started",
			`{"sessionID":"root","assistantMessageID":"m1","id":"tool","name":"shell"}`);
		frame(session, "session.tool.called",
			`{"sessionID":"root","assistantMessageID":"m1","id":"tool","input":{"command":"echo hello"},"executed":false}`);
		session.interrupt();
		socketManager.loop();
		guard.assertNotFired();
		assert(session.closing_ && session.server_.client.closed && settlements == 1);
		assert(lost == !stale && prompts == (stale ? 1 : 0) && terminals == (stale ? 2 : 0));
	}
}

@("OpenCode loses the lease when it cannot answer a blocking native request")
unittest
{
	foreach (raw; [
		`{"created":2,"type":"permission.asked","data":{"sessionID":"root"}}`,
		`{"id":"evt_ask","created":2,"type":"permission.asked","data":{"id":"ask","sessionID":"other","action":"shell","resources":["echo hello"]}}`,
		`{"id":"evt_form","created":2,"type":"form.created","data":{"form":{"id":"form","sessionID":"other","title":"Elicitation","fields":[]}}}`,
		`{"id":"evt_ask","created":2,"type":"permission.asked","data":{"id":"ask","sessionID":"root","action":"shell","resources":["echo hello"]}}`,
		`{"id":"evt_ask","created":2,"type":"permission.asked","data":{"id":"ask","sessionID":"root","action":"shell","resources":["echo hello"],"source":{"type":"tool","messageID":"m1","id":"missing"}}}`,
		`{"id":"evt_form","created":2,"type":"form.created","data":{"form":{"id":"form","sessionID":"global","title":"Elicitation","fields":[{}]}}}`,
		`{"id":"evt_form","created":2,"type":"form.created","data":{"form":{"id":"form","sessionID":"root","title":"Elicitation","fields":[{}]}}}`,
	])
	{
		auto session = testSession();
		session.fold_.onPermissionAsked = &session.askPermission;
		session.fold_.onFormCreated = (const ref FormCreatedData form, string directory, string raw) { assert(false); };
		string diagnostic, loss;
		int waits;
		session.onOutput = (row) {
			if (translatedEventHead(row.translated).type == "agent/unrecognized")
				diagnostic = row.raw;
		};
		session.onEnding = (cause, reason) {
			if (cause == EndingCause.lost)
				loss = reason;
		};
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode malformed blocking request during EOF", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		fixture = LoopbackFixture.start((request, conn) {
			assert(request.method == "POST" && request.resource == testWaitPath && ++waits == 1);
			execution(session, "started");
			session.receiveEvent(raw);
		});
		session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.end(EndMode.finishTurn);
		socketManager.loop();
		guard.assertNotFired();
		assert(waits == 1 && session.closing_ && session.server_.client.closed);
		assert(diagnostic == raw && loss.canFind(raw), loss);
	}
}

@("OpenCode holds model eligibility from an admission receipt through the execution terminal")
unittest
{
	auto session = testSession();
	string id;
	int prompts, ready;
	bool switched;
	enum change = ModelChange(model: Nullable!string("anthropic/claude"));
	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode model switch after an accepted prompt", { session.server_.close(); fixture.stop(); });
	scope (exit) fixture.stop();
	fixture = LoopbackFixture.start((request, conn) {
		auto response = new HttpResponse;
		if (isTestContextUsage(request))
			jsonResponse(response, emptyContextUsage);
		else if (request.resource == testSessionPath ~ "/prompt")
		{
			assert(request.method == "POST" && ++prompts == 1);
			id = jsonParse!Prompt(cast(string) request.data[].joinData().toGC()).id;
			setAdmissionResponse(response, id);
		}
		else
		{
			assert(request.method == "POST" && request.resource == testSessionPath ~ "/model");
			assert(ready == 1 && !switched);
			response.status = HttpStatusCode.NoContent;
		}
		conn.sendResponse(response);
	});
	session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	assert(session.modelChangeReady);
	session.onModelChangeReady = () { ++ready; };
	auto receipt = session.sendMessage([ContentBlock("text", "hello")], "nonce");
	assert(!session.modelChangeReady);
	receipt.then((AgentSubmissionReceipt accepted) {
		assert(accepted == AgentSubmissionReceipt.appServerAccepted);
		onNextTick(socketManager, {
			assert(!session.modelChangeReady && ready == 0, "HTTP acceptance must hold eligibility before SSE");
			inboxFrame(session, "enqueued", id);
			assert(!session.modelChangeReady && ready == 0, "An admitted prompt must hold eligibility before execution");
			execution(session, "started");
			inboxFrame(session, "delivered", id);
			assert(!session.modelChangeReady && ready == 0);
			execution(session, "succeeded");
			assert(session.modelChangeReady && ready == 1);
			session.setModel(change).then((ModelSpec) {
				switched = true;
				session.end(EndMode.terminate);
			}, (Exception error) { assert(false, error.msg); }).ignoreResult();
		});
	}).ignoreResult();
	socketManager.loop();
	guard.assertNotFired();
	assert(prompts == 1 && switched);
}

@("OpenCode holds model eligibility through the root interrupt reply")
unittest
{
	auto session = testSession();
	int interrupts, ready;
	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode model eligibility after interrupt", { session.server_.close(); fixture.stop(); });
	scope (exit) fixture.stop();
	fixture = LoopbackFixture.start((request, conn) {
		auto response = new HttpResponse;
		if (isTestContextUsage(request))
			jsonResponse(response, emptyContextUsage);
		else
		{
			assert(request.method == "POST" && request.resource == testSessionPath ~ "/interrupt" && ++interrupts == 1);
			execution(session, "interrupted");
			assert(!session.modelChangeReady && ready == 0, "The terminal must leave the outstanding interrupt reserved");
			jsonResponse(response, `{"interrupted":true}`);
		}
		conn.sendResponse(response);
	});
	session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	assert(session.modelChangeReady);
	session.onModelChangeReady = () {
		++ready;
		onNextTick(socketManager, {
			assert(session.modelChangeReady);
			session.end(EndMode.terminate);
		});
	};
	execution(session, "started");
	session.interrupt();
	assert(!session.modelChangeReady);
	socketManager.loop();
	guard.assertNotFired();
	assert(interrupts == 1 && ready == 1);
}

version (linux)
@("OpenCode End thaws the process before releasing paused output")
unittest // D8
{
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : TestDir;
	import std.file : mkdir, readText, write;

	auto session = testSession();
	auto scratch = TestDir("opencode-paused-end");
	enum scopePath = "/test.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/cgroup.freeze", "0");
	write(dir ~ "/cgroup.kill", "0");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");

	auto cleanup = new FixtureProcessCleanup;
	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode thaw before End drain", {
		cleanup.kill();
		session.releasePauseOutput();
		fixture.stop();
	});
	scope (exit) fixture.stop();
	int waits, terminals;
	bool exited;
	fixture = LoopbackFixture.start((request, conn) {
		assert(!session.frozen && readText(dir ~ "/cgroup.freeze") == "0");
		auto response = new HttpResponse;
		if (isTestIdleLookup(request))
			jsonResponse(response, completedMessagePage);
		else
		{
			assert(request.method == "POST" && request.resource == testWaitPath);
			assert(++waits == 1 && terminals == 1);
			response.status = HttpStatusCode.NoContent;
		}
		conn.sendResponse(response);
	});
	session.onOutput = (row) {
		assert(!session.frozen && readText(dir ~ "/cgroup.freeze") == "0");
		switch (translatedEventHead(row.translated).type)
		{
		case "turn/result": ++terminals; break;
		case "user_message/consumed": assert(false, row.translated);
		case "agent/unrecognized": assert(false, row.translated);
		default: break;
		}
	};
	session.server_.lease.onExit = &session.processExited;
	session.onExit = (status) {
		assert(status == 0 && session.closing_ && session.server_.client.closed);
		exited = true;
		guard.cancel();
		fixture.stop();
	};
	session.server_.lease.onReady = (url) {
		session.server_.client = new OpencodeHttpClient(url, "test");
		auto child = session.process;
		attachMemoryScopeFixture(child, scratch.path, scopePath, {
			session.setFrozen(true);
			assert(session.frozen && readText(dir ~ "/cgroup.freeze") == "1");
			child.beforeReadRelease = {
				assert(session.pauseOutput_ !is null && !terminals && !waits);
			};
			execution(session, "started");
			inboxFrame(session, "enqueued", "held", "synthetic");
			session.end(EndMode.finishTurn);
			execution(session, "succeeded");
		});
	};
	auto script = "printf '%s\\n' " ~ "'" ~ (`{"url":` ~ toJson(fixture.baseUrl) ~ "}") ~ "'; cat >/dev/null";
	session.server_.lease.start(["sh", "-ec", script], null, scratch.path);
	cleanup.capture(session.process, false);
	socketManager.loop();
	guard.assertNotFired();
	assert(exited && waits == 1 && terminals == 1);
}

@("OpenCode invalid expected echoes fail the lease with the original frame")
unittest
{
	foreach (item; [
		`{"type":"user","delivery":"steer","payload":{}}`,
		`{"type":"synthetic","delivery":"steer","payload":{"text":"wrong kind"}}`,
		`{"type":"user","delivery":"steer","payload":{"text":"wrong scope"}}`,
	])
	{
		auto session = testSession();
		session.fold_.expectEcho("expected", "nonce");
		string[] rawDiagnostics;
		session.onOutput = (row) {
			assert(translatedEventHead(row.translated).type == "agent/unrecognized");
			rawDiagnostics ~= row.raw;
		};
		auto fixture = LoopbackFixture.start((request, conn) { assert(false, request.resource); });
		scope (exit) fixture.stop();
		auto guard = HangGuard("OpenCode malformed echo drain", { session.server_.close(); fixture.stop(); });
		session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.end(EndMode.cancelTurn);
		assert(!session.closing_);
		auto root = item.canFind("wrong scope") ? "foreign" : "root";
		auto raw = `{"id":"event","created":1,"type":"session.inbox.enqueued","durable":{"aggregateID":"root","seq":1,"version":1},"data":{"sessionID":`
			~ toJson(root) ~ `,"inboxID":"expected","item":` ~ item ~ "}}";
		session.receiveEvent(raw);
		socketManager.loop();
		guard.assertNotFired();
		assert(session.closing_ && session.server_.client.closed && rawDiagnostics == [raw]);
	}
}

@("OpenCode EOF closes an empty lease and preserves any parked steer")
unittest
{
	foreach (parked; [false, true])
	{
		auto session = testSession();
		int waits;
		auto fixture = LoopbackFixture.start((request, conn) {
			auto response = new HttpResponse;
			if (isTestIdleLookup(request))
				jsonResponse(response, parked ? interruptedMessagePage : emptyMessagePage);
			else if (isTestContextUsage(request))
			{
				assert(parked);
				jsonResponse(response, emptyContextUsage);
			}
			else
			{
				assert(request.method == "POST" && request.resource == testWaitPath && ++waits == 1);
				response.status = HttpStatusCode.NoContent;
			}
			conn.sendResponse(response);
		});
		scope (exit) fixture.stop();
		auto guard = HangGuard("OpenCode EOF with parked steer", { session.server_.close(); fixture.stop(); });
		session.server_.lease.onReadyError = (reason) { guard.cancel(); fixture.stop(); };
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		if (parked)
		{
			execution(session, "started");
			inboxFrame(session, "enqueued", "parked");
			execution(session, "interrupted");
		}
		session.end(EndMode.finishTurn);
		socketManager.loop();
		guard.assertNotFired();
		assert(session.closing_ && session.server_.client.closed && waits == 1 && session.fold_.hasPendingInbox == parked);
	}
}

@("OpenCode stdout diagnostics keep their place between held SSE frames")
unittest
{
	auto session = testSession();
	auto barrier = new SessionOutput.Barrier;
	session.output_.hold(barrier);
	string[] output;
	session.onOutput = (row) {
		output ~= translatedEventHead(row.translated).type;
	};
	execution(session, "started");
	session.unexpectedStdout("unexpected");
	execution(session, "succeeded");
	assert(!output.length);
	session.output_.commit(barrier);
	drainNextTicks();
	assert(output == ["turn/working", "agent/unrecognized", "turn/result"]);
}

@("OpenCode learns the implicit model from the first native step only after a fresh opening")
unittest
{
	import std.string : splitLines;

	auto frames = import("opencode/reasoning.sse.ndjson").splitLines;
	auto id = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	auto raw = `{"data":{"id":` ~ toJson(id) ~ "}}";
	auto data = jsonParse!NativeSessionResponse(raw).data;
	auto concrete = ModelSpec(ModelSpecFields("anthropic/claude-sonnet-4-6", ""));
	foreach (resumed; [false, true])
	{
		auto session = new OpencodeSession;
		Nullable!ModelSpec opened;
		session.onOpenedModel = (pair, refusal) { opened = pair; };
		session.finishOpening(data, raw, "/work", SessionConfig.init, OpencodeReplay.init,
			null, null, null, null, null, resumed).ignoreResult();
		drainNextTicks();
		assert(!opened.isNull && opened.get == ModelSpec.init);
		assert(!session.satisfies(concrete, session.runningModel()));

		foreach (frame; frames[2 .. 6])
			session.receiveEvent(frame);
		assert(readJsonDiscriminator(frames[5], "type") == "session.step.started");
		drainNextTicks();
		assert(session.satisfies(ModelSpec.init, concrete) == !resumed);
		assert(session.runningModel() == ModelSpec.init);
		assert(!session.satisfies(ModelSpec(ModelSpecFields(concrete.model, "low")), concrete));
	}
}

@("OpenCode reports the replayed model when the resumed session omits it")
unittest
{
	assertModelLessResume(false);
}

@("OpenCode does not recover an opening model from a staged revert suffix")
unittest
{
	assertModelLessResume(true);
}

version (unittest)
private void assertModelLessResume(bool staged)
{
	auto history = jsonParse!MessagePage(import("opencode/reasoning.history.json"));
	history.cursor = typeof(history.cursor).init;
	// A staged GET returns revert metadata while /message still includes the suffix.
	auto nativeSession = staged
		? `{"data":{"id":"root","revert":{"messageID":"msg_fixture_reasoning_1",`
			~ `"snapshot":"964ba9b322a6c08c9888a49ef3b104f025ee7534","files":[]}}}`
		: `{"data":{"id":"root"}}`;
	auto session = new OpencodeSession;
	auto fixture = LoopbackFixture.start((request, conn) {
		assert(request.method == "GET", request.resource);
		auto response = new HttpResponse;
		switch (request.resource)
		{
		case testSessionPath:
			jsonResponse(response, nativeSession);
			break;
		case testSessionPath ~ "/message?limit=200&order=asc":
			jsonResponse(response, toJson(history));
			break;
		case testSessionPath ~ "/inbox":
			jsonResponse(response, `{"data":[]}`);
			break;
		case "/api/session?parentID=root":
			jsonResponse(response, emptyMessagePage);
			break;
		default:
			assert(false, request.resource);
		}
		conn.sendResponse(response);
	});
	scope (exit) fixture.stop();
	auto guard = HangGuard("OpenCode model-less resume", { session.server_.close(); fixture.stop(); });
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	Nullable!ModelSpec opened;
	Nullable!string initModel;
	session.onOutput = (row) {
		if (translatedEventHead(row.translated).type == "session/init")
			initModel = translatedEventAs!SessionInitEvent(row.translated).model;
	};
	session.onOpenedModel = (pair, refusal) {
		opened = pair;
		guard.cancel();
		session.server_.client.close();
		fixture.stop();
	};
	session.openSession("root", "/work", SessionConfig.init);
	socketManager.loop();
	guard.assertNotFired();
	auto expected = staged ? ModelSpec.init : ModelSpec(ModelSpecFields("anthropic/claude-sonnet-4-6", ""));
	assert(!opened.isNull && opened.get == expected, toJson(opened));
	assert(!initModel.isNull && initModel.get == expected.model, toJson(initModel));
}

@("OpenCode rejects default-model effort on launch, resume, one-shot and live changes")
unittest
{
	enum message = "Select an explicit OpenCode model before changing effort.";
	foreach (resumeId; ["", "root"])
	{
		auto session = new OpencodeSession;
		SessionConfig config;
		config.effort = "high";
		session.openSession(resumeId, "/work", config);
		drainNextTicks();
		assert(session.closing_ && session.startupFailure == message);
	}

	string oneShotFailure, modelFailure;
	opencodeOneShot(ProcessLaunch.init, ModelSpec(ModelSpecFields(null, "high")), "hello")
		.then((string) { assert(false); }, (Exception e) { oneShotFailure = e.msg; }).ignoreResult();
	auto session = testSession();
	session.setModel(ModelChange(effort: Nullable!string("high")))
		.then((ModelSpec) { assert(false); }, (Exception e) { modelFailure = e.msg; }).ignoreResult();
	drainNextTicks();
	assert(oneShotFailure == message && modelFailure == message);
}

@("OpenCode applies and clears live effort on the model learned from a native step")
unittest
{
	import std.string : splitLines;

	auto frames = import("opencode/reasoning.sse.ndjson").splitLines;
	auto id = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	auto raw = `{"data":{"id":` ~ toJson(id) ~ "}}";
	auto session = new OpencodeSession;
	session.finishOpening(jsonParse!NativeSessionResponse(raw).data, raw, "/work",
		SessionConfig.init, OpencodeReplay.init, null, null, null, null, null, false).ignoreResult();
	drainNextTicks();
	assert(session.runningModel() == ModelSpec.init);

	foreach (frame; frames[2 .. $])
		session.receiveEvent(frame);
	drainNextTicks();
	assert(session.modelChangeReady);

	enum provider = "anthropic";
	enum model = "claude-sonnet-4-6";
	string[] variants;
	auto fixture = LoopbackFixture.start((request, conn) {
		assert(request.method == "POST" && request.resource == "/api/session/" ~ id ~ "/model");
		auto body = jsonParse!ModelRequest(cast(string) request.data[].joinData().toGC());
		assert(body.model.providerID == provider && body.model.id == model);
		variants ~= body.model.variant;
		auto response = new HttpResponse;
		response.status = HttpStatusCode.NoContent;
		conn.sendResponse(response);
	});
	scope (exit) fixture.stop();
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	scope (exit) session.server_.client.close();
	auto guard = HangGuard("OpenCode learned model effort changes", { session.server_.client.close(); fixture.stop(); });
	scope (exit) guard.cancel();

	bool finished;
	session.setModel(ModelChange(effort: Nullable!string("high"))).then((ModelSpec applied) {
		assert(applied.effort == "high");
		return session.setModel(ModelChange.init);
	}).then((ModelSpec queried) {
		assert(queried.effort == "high" && variants == ["high"]);
		return session.setModel(ModelChange(effort: Nullable!string("")));
	}).then((ModelSpec cleared) {
		assert(cleared.effort == "");
		return session.setModel(ModelChange.init);
	}).then((ModelSpec queried) {
		assert(queried.effort == "" && variants == ["high", "default"]);
		finished = true;
		guard.cancel();
		session.server_.client.close();
		fixture.stop();
	}).except((Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	guard.assertNotFired();
	assert(finished);
}

@("Recorded OpenCode execution events route child rows and drive run watches")
unittest
{
	import std.algorithm.searching : find;
	import std.string : splitLines;

	struct Fixture
	{
		string wire;
		size_t children;
		NativeRunOutcome childOutcome;
	}
	foreach (fixture; [
		Fixture(import("opencode/child-nested.sse.ndjson"), 2, NativeRunOutcome.completed),
		Fixture(import("opencode/child-provider-failure.sse.ndjson"), 1, NativeRunOutcome.failed),
	])
	{
		auto lines = fixture.wire.splitLines;
		assert(readJsonDiscriminator(lines[0], "type") == "server.connected");
		auto root = decodeSessionCreatedEvent(lines[1]).data.sessionID;
		auto session = testSession();
		session.id_ = root;
		session.fold_ = new OpencodeSessionFold(root);
		struct Child
		{
			ResourceDiscovery discovery;
			TranslatedEvent[] rows;
			NativeRunView view;
		}
		Child[string] children;
		TranslatedEvent[] ownerRows;
		session.onOutput = (row) { ownerRows ~= row; };
		session.onResourceDiscovered = (ref ResourceDiscovery discovery) {
			assert(discovery.resource.kind == TaskResourceKind.opencode_session);
			assert(discovery.discoverySource.length);
			auto id = discovery.resource.id;
			assert(id !in children);
			children[id] = Child(discovery);
			auto route = session.attachResource(discovery);
			assert(route !is null);
			route.onOutput = (row) { children[id].rows ~= row; };
			auto permissions = cast(PermissionPromptSession) route;
			permissions.onPreToolUse = (request) => ToolCallRuling(ToolCallDecision.ask);
			permissions.onToolPermissionRequest = (prompt, escalation) => new Promise!string;
			session.resourceRunHost.watch(id, (view) { children[id].view = view; });
			return true;
		};

		// Replay a real child frame without its discovery to verify that the
		// diagnostic retains the original native source.
		auto undiscovered = lines[2 .. $].find!(raw => readJsonDiscriminator(raw, "type") == "session.execution.started"
			&& readJsonDiscriminator(decodeEventScope(raw).data.json, "sessionID") != root);
		assert(undiscovered.length);
		session.receiveEvent(undiscovered[0]);
		assert(ownerRows.length == 1 && ownerRows[0].raw == undiscovered[0]);
		assert(translatedEventHead(ownerRows[0].translated).type == "agent/unrecognized");
		ownerRows = null;

		UsageInfo[string] pendingUsage;
		UsageInfo[][string] nativeUsage;
		foreach (raw; lines[1 .. $])
		{
			if (!raw.length)
				continue;
			auto frame = decodeEventScope(raw);
			auto id = eventSessionId(frame);
			Nullable!TokenUsageInfo tokens;
			switch (frame.type)
			{
			case "session.execution.started":
				pendingUsage[id] = UsageInfo.init;
				break;
			case "session.step.ended":
				tokens = Nullable!TokenUsageInfo(jsonParse!StepEndedData(frame.data.json).tokens);
				break;
			case "session.step.failed":
				tokens = jsonParse!StepFailedData(frame.data.json).tokens;
				break;
			default:
				break;
			}
			if (!tokens.isNull)
			{
				auto usage = tokens.get;
				pendingUsage[id].input_tokens += cast(int)(usage.input + usage.cache.read + usage.cache.write);
				pendingUsage[id].output_tokens += cast(int)(usage.output + usage.reasoning);
			}
			if (executionTerminal(frame.type))
				nativeUsage[id] ~= pendingUsage[id];
			session.receiveEvent(raw);
			if (auto child = id in children)
			{
				auto running = session.backgroundWork.find!(work => work.id == id).length > 0;
				if (frame.type == "session.execution.started")
					assert(child.view.running && running);
				if (executionTerminal(frame.type))
					assert(!child.view.running && !running && child.view.outcome != NativeRunOutcome.none);
			}
		}
		void assertUsage(string id, TranslatedEvent[] rows)
		{
			UsageInfo[] actual;
			foreach (row; rows)
				if (translatedEventHead(row.translated).type == "turn/result")
					actual ~= translatedEventAs!TurnResultEvent(row.translated).usage;
			assert(actual.length && actual == nativeUsage[id], id);
		}

		assert(children.length == fixture.children);
		size_t directChildren;
		foreach (id, child; children)
		{
			if (child.discovery.parentId.length)
				assert(child.discovery.parentId in children);
			else
				++directChildren;
			assert(child.view.outcome == fixture.childOutcome);
			assertUsage(id, child.rows);
			foreach (row; child.rows)
				assert(row.raw.length && translatedEventHead(row.translated).type != "agent/unrecognized", row.translated);
		}
		assert(directChildren == 1);
		assertUsage(root, ownerRows);
		string subagentCall;
		bool wake;
		foreach (row; ownerRows)
		{
			if (translatedEventHead(row.translated).type != "item/started")
				continue;
			auto item = translatedEventAs!ItemStartedEvent(row.translated);
			if (item.item_type == "tool_use" && item.name == "subagent")
				subagentCall = item.item_id;
			if (item.item_type == "user_message" && item.is_synthetic && item.native_origin == "subagent")
				wake = true;
		}
		assert(subagentCall.length && wake);
		assert(ownerRows.find!((row) {
			auto event = translatedEventHead(row.translated);
			return event.type == "item/result" && event.item_id == subagentCall;
		}).length);
		foreach (row; ownerRows)
		{
			assert(row.raw.length);
			auto event = translatedEventHead(row.translated);
			assert(event.type != "agent/unrecognized", row.translated);
			// A tool result can retain both the progress and terminal frames.
			auto sources = row.raw.startsWith("[")
				? jsonParse!(JSONFragment[])(row.raw) : [JSONFragment(row.raw)];
			foreach (source; sources)
			{
				auto frame = decodeEventScope(source.json.idup);
				assert(eventSessionId(frame) == root, row.translated);
			}
		}
	}
}

@("An accepted OpenCode child without a route reports its run and loads history during owner End")
unittest
{
	import std.algorithm.searching : find;
	import std.string : splitLines;

	auto frames = import("opencode/child-approve.sse.ndjson").splitLines;
	auto root = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	auto session = testSession();
	session.id_ = root;
	session.fold_ = new OpencodeSessionFold(root);
	assert(session.ending_.begin(EndingCause.requested));
	session.readiness_.close(new Exception("OpenCode session input is closed"));

	string child;
	NativeRunView[] seen;
	session.onResourceDiscovered = (ref ResourceDiscovery discovery) {
		assert(session.inputClosed && !discovery.parentId.length);
		child = discovery.resource.id;
		session.resourceRunHost.watch(child, (view) { seen ~= view; });
		return true;
	};
	session.onOutput = (row) {
		assert(translatedEventHead(row.translated).type != "agent/unrecognized", row.translated);
	};

	size_t nextFrame;
	foreach (i, raw; frames[2 .. $])
	{
		session.receiveEvent(raw);
		if (child.length && seen[$ - 1].running)
		{
			nextFrame = i + 3;
			break;
		}
	}
	assert(nextFrame && session.backgroundWork.find!(work => work.id == child).length);
	assert(session.children_[child].route is null && session.children_[child].fold is null);

	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode accepted unrouted child history", { session.server_.close(); fixture.stop(); });
	scope (exit) fixture.stop();
	enum history = import("opencode/child-approve.child-0.history.json");
	@JSONPartial static struct Page { JSONFragment[] data; }
	auto initial = jsonParse!Page(history).data[0];
	size_t snapshots;
	fixture = LoopbackFixture.start((request, conn) {
		auto path = "/api/session/" ~ child ~ "/message?limit=200&";
		auto response = new HttpResponse;
		if (request.resource == path ~ "order=asc")
		{
			if (++snapshots == 1)
			{
				assert(seen[$ - 1].running);
				jsonResponse(response, `{"data":[` ~ initial.json.idup ~ `],"cursor":{}}`);
			}
			else
				jsonResponse(response, history);
		}
		else
		{
			assert(request.resource.startsWith(path ~ "cursor="));
			jsonResponse(response, emptyMessagePage);
		}
		conn.sendResponse(response);
	});
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	bool loaded;
	auto target = HistoryTarget(TaskResourceKind.opencode_session, child);
	session.readHistory(root, target).then((DriverHistory replay) {
		assert(replay.events.length == 1);
		auto item = translatedEventAs!ItemStartedEvent(replay.events[0].translated);
		assert(item.item_type == "user_message" && item.native_origin == "parent_agent");
		foreach (raw; frames[nextFrame .. $])
		{
			auto event = decodeEventScope(raw);
			session.receiveEvent(raw);
			if (event.type == "session.execution.succeeded" && eventSessionId(event) == child)
				break;
		}
		assert(seen == [NativeRunView.init, NativeRunView(running: true),
			NativeRunView(outcome: NativeRunOutcome.completed)]);
		assert(!session.backgroundWork.length);
		return session.readHistory(root, target);
	}).then((DriverHistory replay) {
		auto terminal = replay.events.find!(row => translatedEventHead(row.translated).type == "turn/result");
		assert(terminal.length && translatedEventAs!TurnResultEvent(terminal[0].translated).result.length);
		loaded = true;
		guard.cancel();
		session.server_.close();
		fixture.stop();
	}, (Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	guard.assertNotFired();
	assert(loaded);
}

@("An OpenCode history read queued behind admission rejects when the lease closes")
unittest
{
	auto session = testSession();
	session.server_.client = new OpencodeHttpClient("http://127.0.0.1:1", "test");
	auto identity = ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, "attached"), null, "Attached");
	session.onResourceDiscovered = (ref ResourceDiscovery discovered) => true;
	session.discoverChild(identity, "root", "");
	auto route = cast(OpencodeChildRoute) session.attachResource(identity);
	auto hold = new SessionOutput.Barrier;
	session.output_.hold(hold);
	size_t rejected;
	foreach (target; [HistoryTarget.init, HistoryTarget(TaskResourceKind.opencode_session, "child")])
		session.readHistory("root", target)
			.then((DriverHistory) { assert(false); }, (Exception error) {
				assert(cast(OpencodeHttpClosed) error);
				++rejected;
			}).ignoreResult();
	route.readHistory("attached", null)
		.then((DriverHistory) { assert(false); }, (Exception error) {
			assert(cast(OpencodeHttpClosed) error);
			++rejected;
		}).ignoreResult();
	assert(!rejected);
	session.server_.client.close();
	session.output_.commit(hold);
	drainNextTicks();
	assert(rejected == 3);
}

version (Posix)
@("OpenCode child history requests a fresh cold launch after its attached owner exits")
unittest
{
	import cydo.agent.drivers.opencode : OpencodeAgent;
	import cydo.agent.drivers.opencode.history : MessagePage;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.uri : encodeComponent;

	enum childId = "attached";
	enum persistedPage = import("opencode/child-approve.child-0.history.json");
	auto dir = TestDir("opencode-child-history-retry");
	auto agent = new OpencodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir.sub("profile"));
	auto session = testSession();
	auto messagePath = "/api/session/" ~ childId ~ "/message?limit=200";
	auto nextCursor = jsonParse!MessagePage(persistedPage).cursor.next;
	size_t passiveReads;
	auto fixture = LoopbackFixture.start((request, conn) {
		assert(request.method == "GET");
		auto response = new HttpResponse;
		if (request.resource == messagePath ~ "&order=asc")
		{
			++passiveReads;
			jsonResponse(response, persistedPage);
		}
		else
		{
			assert(request.resource == messagePath ~ "&cursor=" ~ encodeComponent(nextCursor), request.resource);
			jsonResponse(response, emptyMessagePage);
		}
		conn.sendResponse(response);
	});
	scope (exit) fixture.stop();
	auto guard = HangGuard("OpenCode child history retry", { fixture.stop(); });
	scope (exit) guard.cancel();

	auto borrowed = new Promise!DriverHistoryLaunch;
	auto replacement = new Promise!DriverHistoryLaunch;
	OpencodeChildRoute route;
	size_t launchRequests;
	bool settled;
	Exception failure;
	DriverHistory history;
	const(bool[string]) turnIds() { return null; }
	agent.loadHistory("root", profile, () => route, &turnIds, () {
		return ++launchRequests == 1 ? borrowed : replacement;
	}, HistoryTarget(TaskResourceKind.opencode_session, childId)).then((DriverHistory result) {
		history = result;
		settled = true;
		fixture.stop();
		guard.cancel();
	}, (Exception error) {
		failure = error;
		settled = true;
		fixture.stop();
		guard.cancel();
	}).ignoreResult();
	drainNextTicks();
	assert(launchRequests == 1 && !settled);

	// Hold live history behind queued output until the owner's HTTP client closes.
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	auto identity = ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, childId), null, "Attached");
	session.onResourceDiscovered = (ref ResourceDiscovery discovered) => true;
	session.discoverChild(identity, "root", "");
	route = cast(OpencodeChildRoute) session.attachResource(identity);
	session.onExit = (int) { route = null; };
	auto hold = new SessionOutput.Barrier;
	session.output_.hold(hold);

	auto ownerLaunch = testLaunch(profile: profile).launch;
	borrowed.fulfill(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.failIfBusy, ownerLaunch, SessionConfig.init));
	drainNextTicks();
	assert(launchRequests == 1 && !settled);

	session.server_.client.close();
	session.output_.commit(hold);
	drainNextTicks();
	assert(launchRequests == 1 && !settled && !passiveReads,
		"Child history must wait for the owner exit callback before retrying");

	session.processExited(0);
	drainNextTicks();
	assert(route is null && launchRequests == 2 && !settled,
		"Child history must request another launch after the owner exits");

	auto launch = loopbackHistoryLaunch(dir.path, fixture.baseUrl, profile);
	replacement.fulfill(new DriverHistoryLaunch(1, DriverHistoryLockPolicy.failIfBusy, launch, SessionConfig.init));
	socketManager.loop();
	guard.assertNotFired();
	assert(failure is null, failure ? failure.msg : null);
	assert(settled && passiveReads == 1 && !history.missingResource);
	assertChildHistory(history.events, translateChildRecords(jsonParse!MessagePage(persistedPage).data));
}

@("A born-in-window OpenCode child waits for queued output without reading the listing")
unittest
{
	auto output = new SessionOutput;
	auto hold = new SessionOutput.Barrier;
	output.hold(hold);
	bool[string] reported;
	output.sequence({ reported["msg_live"] = true; });
	auto client = new OpencodeHttpClient("http://127.0.0.1:1", "test");
	bool loaded;
	loadOpencodeChildHistory(client, output, "child", () => "", () => reported, () {
		assert("msg_live" in reported);
		return reported;
	}).then((DriverHistory history) {
		assert(!history.events.length);
		loaded = true;
	}, (Exception error) { assert(false, error.msg); }).ignoreResult();
	drainNextTicks();
	assert(!loaded);
	output.commit(hold);
	drainNextTicks();
	assert(loaded);
	client.close();
}

version (unittest)
{
	import cydo.agent.drivers.opencode.history : MessagePage, OpencodeHistoryTranslator, projectAllItems;

	private void receiveRecordedChildFrame(OpencodeSession session, string raw)
	{
		auto frame = decodeEventScope(raw);
		if (frame.type == "session.inbox.enqueued")
			if (auto child = eventSessionId(frame) in session.children_)
			{
				auto echo = jsonParse!InboxEnqueuedData(frame.data.json);
				if (child.fold && echo.item.type == "user")
				{
					auto marker = cydoPromptMetadata(jsonParse!InboxUserPayload(echo.item.payload.json).metadata);
					if (!marker.isNull && marker.get.correlation_id.length)
						child.fold.expectEcho(echo.inboxID, marker.get.correlation_id);
				}
			}
		session.receiveEvent(raw);
	}

	private TranslatedEvent[] translateChildRecords(OwnedJSONFragment[] records)
	{
		return new OpencodeHistoryTranslator(true).translateRecords(records);
	}

	private void assertChildHistory(TranslatedEvent[] actual, TranslatedEvent[] expected)
	{
		foreach (rows; [actual, expected])
			foreach (row; rows)
				assert(row.raw.length && translatedEventHead(row.translated).type != "agent/unrecognized", row.translated);

		auto items = projectAllItems(actual, true);
		foreach (ref item; items)
			item.deltaText = null;
		auto expectedItems = projectAllItems(expected, true);
		assert(expectedItems.canFind!(item => item.itemType == "turn/result"));
		assert(items == expectedItems, toJson(items) ~ " != " ~ toJson(expectedItems));
	}
}

@("OpenCode born-in-window children render each record exactly once at every history cut")
unittest
{
	import std.string : splitLines;

	static foreach (name; ["child-approve", "child-deny", "child-follow-up", "child-interrupt",
		"child-nested", "child-owner-interrupt", "child-provider-failure", "child-instructions"])
	{{
		auto frames = import("opencode/" ~ name ~ ".sse.ndjson").splitLines;
		string[] pages = [import("opencode/" ~ name ~ ".child-0.history.json")];
		static if (name == "child-nested")
			pages ~= import("opencode/child-nested.child-0.child-0.history.json");
		auto fixture = LoopbackFixture.start((request, conn) {
			assert(false, "Unexpected born-in-window history GET: " ~ request.resource);
		});
		scope (exit) fixture.stop();
		foreach (childIndex, page; pages)
		{
			auto records = jsonParse!MessagePage(page).data;
			auto expected = translateChildRecords(records);
			size_t reads;
			for (size_t cut = 2; cut <= frames.length; ++cut)
			{
				auto session = testSession();
				scope (exit) session.server_.close();
				session.id_ = decodeSessionCreatedEvent(frames[1]).data.sessionID;
				session.fold_ = new OpencodeSessionFold(session.id_);
				session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
				OpencodeChildRoute route;
				string childId;
				TranslatedEvent[] rows;
				bool[string] reported;
				size_t discovered;
				session.onResourceDiscovered = (ref ResourceDiscovery identity) {
					auto attached = cast(OpencodeChildRoute) session.attachResource(identity);
					assert(attached);
					attached.onPreToolUse = (request) => ToolCallRuling(ToolCallDecision.ask);
					attached.onToolPermissionRequest = (prompt, escalation) => new Promise!string;
					if (discovered++ == childIndex)
					{
						route = attached;
						childId = identity.resource.id;
						route.onOutput = (row) { rows ~= row; };
						route.onLiveTurn = (id) { reported[id] = true; };
					}
					return true;
				};
				foreach (raw; frames[2 .. cut])
					receiveRecordedChildFrame(session, raw);
				if (route)
				{
					// The message endpoint may already expose any prefix, including all
					// later terminals and an in-progress assistant. This route must
					// ignore the endpoint entirely at each cut.
					++reads;
					bool settled;
					route.readHistory(childId, () => reported).then((DriverHistory history) {
						assert(!history.events.length);
						settled = true;
					}, (Exception error) { assert(false, error.msg); }).ignoreResult();
					drainNextTicks();
					assert(settled);
				}
				foreach (raw; frames[cut .. $])
					receiveRecordedChildFrame(session, raw);
				assertChildHistory(rows, expected);
				static if (name == "child-instructions")
				{
					size_t synthetic;
					foreach (record; records)
						if (readJsonDiscriminator(record.json, "type") == "synthetic")
						{
							assert(readJsonDiscriminator(record.json, "id") in reported);
							++synthetic;
						}
					assert(synthetic == 1);
				}
			}
			assert(reads > 1);
		}
	}}
}

@("OpenCode rediscovered child history ends at its opening watermark or a retired idle boundary")
unittest
{
	import std.algorithm.searching : find;
	import std.string : splitLines;

	enum rootFrames = import("opencode/child-restart.sse.ndjson");
	enum reopenedFrames = import("opencode/child-restart.restarted.sse.ndjson");
	enum listing = import("opencode/child-restart.children.json");
	enum openingPage = import("opencode/child-restart.child-0.opening.history.json");
	enum watermarkPage = import("opencode/child-restart.child-0.watermark.json");
	enum finalPage = import("opencode/child-restart.child-0.history.json");
	auto opening = jsonParse!MessagePage(openingPage).data;
	auto finalRecords = jsonParse!MessagePage(finalPage).data;
	auto watermark = idleMessageId(opening[$ - 1].json);
	assert(watermark.length && watermark == readJsonDiscriminator(jsonParse!MessagePage(watermarkPage).data[0].json, "id"));
	auto expectedOpening = translateChildRecords(opening);
	auto expectedFinal = translateChildRecords(finalRecords);
	auto root = decodeSessionCreatedEvent(rootFrames.splitLines[1]).data.sessionID;
	auto child = decodeSessionCreatedEvent(rootFrames.splitLines[2 .. $].find!(
		raw => readJsonDiscriminator(raw, "type") == "session.created")[0]).data.sessionID;
	auto frames = reopenedFrames.splitLines[1 .. $];
	const childPath = "/api/session/" ~ child;
	const rootPath = "/api/session/" ~ root;
	enum listSuffix = "/message?limit=200&order=asc";

	for (size_t cut = 0; cut <= frames.length; ++cut)
	{
		auto session = new OpencodeSession;
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode child watermark", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		TranslatedEvent[] liveRows;
		bool[string] reported;
		OpencodeChildRoute route;
		session.onResourceDiscovered = (ref ResourceDiscovery identity) {
			assert(identity.resource.id == child && session.children_[child].windowStart.get == watermark);
			route = cast(OpencodeChildRoute) session.attachResource(identity);
			route.onOutput = (row) { liveRows ~= row; };
			route.onLiveTurn = (id) { reported[id] = true; };
			return true;
		};
		bool missingWatermark;
		bool loaded;
		fixture = LoopbackFixture.start((request, conn) {
			auto response = new HttpResponse;
			const path = request.resource;
			if (isTestContextUsage(request, root))
				jsonResponse(response, emptyContextUsage);
			else if (path == rootPath)
				jsonResponse(response, `{"data":{"id":` ~ toJson(root) ~ "}}");
			else if (path == rootPath ~ listSuffix || path == "/api/session?parentID=" ~ child
				|| path.startsWith("/api/session?cursor="))
				jsonResponse(response, emptyMessagePage);
			else if (path == rootPath ~ "/inbox" || path == childPath ~ "/inbox")
				jsonResponse(response, `{"data":[]}`);
			else if (path == "/api/session?parentID=" ~ root)
				jsonResponse(response, listing);
			else if (path == childPath ~ "/message?order=desc&limit=1")
				jsonResponse(response, watermarkPage);
			else if (path == childPath ~ "/message?limit=200&order=desc")
				jsonResponse(response, watermarkPage);
			else if (path == childPath ~ listSuffix)
				jsonResponse(response, missingWatermark ? emptyMessagePage : finalPage);
			else
			{
				assert(path.startsWith(childPath ~ "/message?limit=200&cursor="), path);
				jsonResponse(response, emptyMessagePage);
			}
			conn.sendResponse(response);
		});
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		session.openSession(root, "/work", SessionConfig.init);
		session.readiness_.wait({
			assert(route);
			foreach (raw; frames[0 .. cut])
				receiveRecordedChildFrame(session, raw);
			route.readHistory(child, () => reported).then((DriverHistory history) {
				assertChildHistory(history.events, expectedOpening);
				foreach (raw; frames[cut .. $])
					receiveRecordedChildFrame(session, raw);
				assertChildHistory(history.events ~ liveRows, expectedFinal);
				return route.readHistory(child, null);
			}).then((DriverHistory history) {
				assertChildHistory(history.events, expectedFinal);
				missingWatermark = true;
				return route.readHistory(child, () => reported);
			}).then((DriverHistory) { assert(false, "Missing watermark accepted"); },
				(Exception error) {
					assert(error.msg.canFind("lacks window start record: " ~ watermark), error.msg);
					loaded = true;
					guard.cancel();
					session.server_.close();
					fixture.stop();
				}).ignoreResult();
		}, (Exception error) { assert(false, error.msg); });
		socketManager.loop();
		guard.assertNotFired();
		assert(loaded);
	}
}

@("OpenCode child history rejects a generation reset inside a recorded execution")
unittest
{
	import std.string : splitLines;

	enum listing = import("opencode/child-approve.child-0.history.json");
	enum heldListing = import("opencode/child-approve.child-0.held.history.json");
	auto stored = jsonParse!MessagePage(listing).data;
	auto held = jsonParse!MessagePage(heldListing).data;
	assert(held.length && !idleMessageId(held[$ - 1].json).length);
	auto session = testSession();
	auto frames = import("opencode/child-approve.sse.ndjson").splitLines;
	session.id_ = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	session.fold_ = new OpencodeSessionFold(session.id_);
	OpencodeChildRoute route;
	string childId;
	TranslatedEvent[] rows;
	session.onResourceDiscovered = (ref ResourceDiscovery identity) {
		childId = identity.resource.id;
		route = cast(OpencodeChildRoute) session.attachResource(identity);
		route.onOutput = (row) { rows ~= row; };
		route.onPreToolUse = (request) => ToolCallRuling(ToolCallDecision.ask);
		route.onToolPermissionRequest = (prompt, escalation) => new Promise!string;
		return true;
	};
	size_t cut;
	foreach (i, raw; frames[2 .. $])
	{
		auto frame = decodeEventScope(raw);
		receiveRecordedChildFrame(session, raw);
		if (frame.type == "permission.asked" && eventSessionId(frame) == childId)
		{
			cut = i + 3;
			break;
		}
	}
	assert(cut && route && rows.length);
	auto requests = 0;
	auto fixture = LoopbackFixture.start((request, conn) {
		auto response = new HttpResponse;
		auto path = "/api/session/" ~ childId ~ "/message?limit=200&";
		if (request.resource == path ~ "order=asc")
			jsonResponse(response, ++requests == 1 ? heldListing : listing);
		else
		{
			assert(request.resource.startsWith(path ~ "cursor="), request.resource);
			jsonResponse(response, emptyMessagePage);
		}
		conn.sendResponse(response);
	});
	scope (exit) fixture.stop();
	auto guard = HangGuard("OpenCode child history generation reset", { session.server_.close(); fixture.stop(); });
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	auto before = rows.length;
	bool loaded;
	route.readHistory(childId, null).then(delegate Promise!DriverHistory(DriverHistory) {
		assert(false, "Mid-execution reset accepted");
	},
		(Exception error) {
		assert(error.msg.canFind("follows inside an execution"), error.msg);
		assert(rows.length == before);
		while (cut < frames.length)
		{
			auto raw = frames[cut++];
			receiveRecordedChildFrame(session, raw);
			auto frame = decodeEventScope(raw);
			if (executionTerminal(frame.type) && eventSessionId(frame) == childId)
				break;
		}
		rows = null;
		return route.readHistory(childId, null);
	}).then((DriverHistory history) {
		size_t end;
		while (!idleMessageId(stored[end++].json).length) {}
		assertChildHistory(history.events, translateChildRecords(stored[0 .. end]));
		foreach (raw; frames[cut .. $])
			receiveRecordedChildFrame(session, raw);
		assertChildHistory(history.events ~ rows, translateChildRecords(stored));
		loaded = true;
		guard.cancel();
		session.server_.close();
		fixture.stop();
	}, (Exception error) { assert(false, error.msg); }).ignoreResult();
	socketManager.loop();
	guard.assertNotFired();
	assert(loaded && requests == 2);
}

@("OpenCode rejects attaching a child after receiving an unrouted frame")
unittest
{
	import std.exception : collectException;
	import std.string : splitLines;

	auto session = testSession();
	auto frames = import("opencode/child-approve.sse.ndjson").splitLines;
	session.id_ = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	session.fold_ = new OpencodeSessionFold(session.id_);
	ResourceDiscovery identity;
	bool discovered;
	session.onResourceDiscovered = (ref ResourceDiscovery child) {
		identity = child;
		discovered = true;
		return true;
	};
	foreach (raw; frames[2 .. $])
	{
		auto frame = decodeEventScope(raw);
		session.receiveEvent(raw);
		if (discovered && frame.type != "session.created" && eventSessionId(frame) == identity.resource.id)
			break;
	}
	assert(discovered && session.children_[identity.resource.id].windowStart.isNull);
	auto failure = collectException(session.attachResource(identity));
	assert(failure && failure.msg.canFind("must attach where its window starts"));
}

@("OpenCode rejects record changes buffered during opening")
unittest
{
	import std.algorithm.searching : find;
	import std.exception : collectException;
	import std.string : splitLines;

	auto frames = import("opencode/child-approve.sse.ndjson").splitLines;
	auto root = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	auto child = decodeSessionCreatedEvent(frames[2 .. $].find!(
		raw => readJsonDiscriminator(raw, "type") == "session.created")[0]).data.sessionID;
	foreach (id; [root, child])
	{
		auto session = new OpencodeSession;
		auto terminal = frames.find!((raw) {
			auto frame = decodeEventScope(raw);
			return executionTerminal(frame.type) && eventSessionId(frame) == id;
		});
		assert(terminal.length);
		session.receiveEvent(terminal[0]);
		assert(session.openingFrames_.length == 1);
		auto failure = collectException(session.finishOpening(NativeSession(id: root), "{}", "/work",
			SessionConfig.init, OpencodeReplay.init, null, null, null, [child: "watermark"]));
		assert(failure && failure.msg.canFind("session changed while CyDo was opening it: " ~ id));
		assert(session.fold_ is null && session.opening_);
	}
}

@("OpenCode restart snapshots both siblings and the first sibling's child")
unittest
{
	auto session = new OpencodeSession;
	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode sibling restart", { session.server_.close(); fixture.stop(); });
	scope (exit) fixture.stop();
	string[] discoveries;
	session.onResourceDiscovered = (ref ResourceDiscovery identity) {
		auto id = identity.resource.id;
		discoveries ~= id;
		assert(session.children_[id].windowStart.get == "mark-" ~ id);
		assert(session.attachResource(identity));
		return true;
	};
	string[] walks, inboxes, watermarks;
	fixture = LoopbackFixture.start((request, conn) {
		auto response = new HttpResponse;
		auto path = request.resource;
		if (path == testSessionPath)
			jsonResponse(response, `{"data":{"id":"root"}}`);
		else if (path == testSessionPath ~ "/message?limit=200&order=asc")
			jsonResponse(response, emptyMessagePage);
		else if (path.startsWith("/api/session?parentID="))
		{
			auto parent = path["/api/session?parentID=".length .. $];
			walks ~= parent;
			switch (parent)
			{
			case "root":
				jsonResponse(response, `{"data":[{"id":"first","parentID":"root","title":"First"},`
					~ `{"id":"last","parentID":"root","title":"Last"}],"cursor":{}}`);
				break;
			case "first":
				jsonResponse(response, `{"data":[{"id":"nested","parentID":"first","title":"Nested"}],"cursor":{}}`);
				break;
			case "nested", "last":
				jsonResponse(response, emptyMessagePage);
				break;
			default:
				assert(false, parent);
			}
		}
		else if (path.endsWith("/inbox"))
		{
			inboxes ~= path;
			jsonResponse(response, `{"data":[]}`);
		}
		else if (path.endsWith("/message?limit=200&order=desc"))
			jsonResponse(response, emptyMessagePage);
		else
		{
			enum suffix = "/message?order=desc&limit=1";
			assert(path.endsWith(suffix), path);
			watermarks ~= path;
			auto id = path["/api/session/".length .. $ - suffix.length];
			jsonResponse(response, `{"data":[{"id":` ~ toJson("mark-" ~ id) ~ `}],"cursor":{}}`);
		}
		conn.sendResponse(response);
	});
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	session.openSession("root", "/work", SessionConfig(allowNativeSubagents: true));
	session.readiness_.wait({
		assert(walks == ["root", "first", "nested", "last"], toJson(walks));
		assert(discoveries == ["first", "last", "nested"], toJson(discoveries));
		assert(inboxes == ["/api/session/root/inbox", "/api/session/first/inbox",
			"/api/session/last/inbox", "/api/session/nested/inbox"], toJson(inboxes));
		assert(watermarks == ["/api/session/first/message?order=desc&limit=1",
			"/api/session/last/message?order=desc&limit=1",
			"/api/session/nested/message?order=desc&limit=1"], toJson(watermarks));
		guard.cancel();
		session.server_.close();
		fixture.stop();
	}, (Exception error) { assert(false, error.msg); });
	socketManager.loop();
	guard.assertNotFired();
}

@("OpenCode live root history discovers children only after session.created folds")
unittest
{
	import std.algorithm.searching : find;
	import std.string : splitLines;

	auto session = testSession();
	auto frames = import("opencode/child-approve.sse.ndjson").splitLines;
	session.id_ = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	session.fold_ = new OpencodeSessionFold(session.id_);
	auto creation = frames[2 .. $].find!(raw => readJsonDiscriminator(raw, "type") == "session.created")[0];
	auto child = decodeSessionCreatedEvent(creation).data.sessionID;
	auto fixture = LoopbackFixture.start((request, conn) {
		assert(false, "Live owner history requested native child listing: " ~ request.resource);
	});
	scope (exit) fixture.stop();
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	scope (exit) session.server_.close();
	size_t discovered;
	session.onResourceDiscovered = (ref ResourceDiscovery identity) {
		assert(identity.resource.id == child);
		++discovered;
		return true;
	};
	bool checked;
	session.readHistory(session.id_).then((DriverHistory history) {
		assert(!history.resources.length && !discovered);
		session.receiveEvent(creation);
		return session.readHistory(session.id_);
	}).then((DriverHistory history) {
		assert(discovered == 1 && history.resources.length == 1);
		assert(history.resources[0].resource.id == child);
		checked = true;
	}, (Exception error) { assert(false, error.msg); }).ignoreResult();
	drainNextTicks();
	assert(checked);
}

@("OpenCode drops a known child's fork and its fork notice")
unittest
{
	import std.string : splitLines;

	string forkRaw, noticeRaw, parent, forkId;
	foreach (raw; import("opencode/fork-revert.sse.ndjson").splitLines)
	{
		auto frame = decodeEventScope(raw);
		if (frame.type == "session.forked" && !forkRaw.length)
		{
			forkRaw = raw;
			parent = readJsonDiscriminator(frame.data.json, "parentID");
			forkId = eventSessionId(frame);
		}
		else if (frame.type == "session.inbox.enqueued" && forkRaw.length &&
			eventSessionId(frame) == forkId)
		{
			noticeRaw = raw;
			break;
		}
	}
	assert(parent.length && noticeRaw.length);

	// Use the original recorded fork owner as a known child of this test owner.
	auto session = testSession();
	auto identity = ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, parent), null, "Child");
	session.onResourceDiscovered = (ref ResourceDiscovery discovered) => true;
	session.discoverChild(identity, "root", "");
	session.onResourceDiscovered = (ref ResourceDiscovery discovered) {
		assert(false, "A fork must not be discovered as a child");
		return false;
	};
	TranslatedEvent[] rows;
	session.onOutput = (row) { rows ~= row; };
	session.receiveEvent(forkRaw);
	session.receiveEvent(noticeRaw);
	drainNextTicks();
	assert(!rows.length && !session.closing_);
}

@("OpenCode fails on a fork from an unknown parent and on an unsolicited revert")
unittest
{
	import std.string : splitLines;

	foreach (eventType; ["session.forked", "session.revert.committed"])
	{
		string raw;
		foreach (line; import("opencode/fork-revert.sse.ndjson").splitLines)
			if (decodeEventScope(line).type == eventType)
			{
				raw = line;
				break;
			}
		assert(raw.length, eventType);

		auto session = testSession();
		if (eventType == "session.revert.committed")
		{
			auto frame = decodeEventScope(raw);
			session.id_ = eventSessionId(frame);
			session.fold_ = new OpencodeSessionFold(session.id_);
			session.fold_.onProtocolFailure = &session.fail;
		}
		string failure;
		session.onEnding = (cause, reason) {
			assert(cause == EndingCause.lost);
			failure = reason;
		};
		session.receiveEvent(raw);
		drainNextTicks();
		assert(session.closing_ && failure.canFind(raw), eventType ~ ": " ~ failure);
	}
}

@("OpenCode folds a staged Git revert with file diffs as a control event")
unittest
{
	import std.string : splitLines;

	auto session = testSession();
	TranslatedEvent[] rows;
	session.onOutput = (row) { rows ~= row; };
	foreach (raw; import("opencode/git-write.sse.ndjson").splitLines)
	{
		auto frame = decodeEventScope(raw);
		if (frame.type != "session.revert.staged")
			continue;
		auto data = decodeSessionRevertStagedEvent(raw);
		assert(data.revert.messageID == "msg_fixture_git_2" && data.revert.snapshot.length);
		assert(data.revert.files.length == 2);
		foreach (ref file; data.revert.files)
			assert(file.patch.length && file.deletions == 1);
		assert(data.revert.files.canFind!(file => file.file == "written.txt"
			&& file.status == SessionRevertFileStatus.modified && file.additions == 1));
		session.id_ = data.sessionID;
		session.fold_ = new OpencodeSessionFold(session.id_);
		session.fold_.onProtocolFailure = &session.fail;
		session.revertInFlight_[session.id_] = OpencodeSession.OpencodeRevert(data.revert.messageID);
		session.receiveEvent(raw);
		drainNextTicks();
		assert(!rows.length && !session.closing_);
		return;
	}
	assert(false, "Missing staged Git revert");
}

@("OpenCode rebases the root transcript and idle watermark on a committed revert")
unittest
{
	import std.string : splitLines;

	auto pre = jsonParse!MessagePage(import("opencode/fork-revert.pre-revert.history.json")).data;
	auto after = jsonParse!MessagePage(import("opencode/fork-revert.history.json")).data;
	auto frames = import("opencode/fork-revert.sse.ndjson").splitLines;
	auto stage = frames.find!(raw => readJsonDiscriminator(raw, "type") == "session.revert.staged");
	auto committed = stage[1];
	auto stageFrame = decodeEventScope(stage[0]);
	auto root = eventSessionId(stageFrame);
	auto init = TranslatedEvent(toJson(SessionInitEvent(session_id: root)), null);
	foreach (mode; ["ok", "output", "wrong commit", "duplicate commit", "wrong stage"])
	{
		auto session = testSession();
		session.id_ = root;
		session.fold_ = new OpencodeSessionFold(session.id_);
		session.fold_.onProtocolFailure = &session.fail;
		session.server_.client = new OpencodeHttpClient("http://127.0.0.1:1", "test");
		session.openingHistory_ = [init] ~ new OpencodeHistoryTranslator().translateRecords(pre);
		session.seedFoldedIdleIds();
		session.opening_ = false;
		string failure;
		session.onEnding = (EndingCause, string reason) { failure = reason; };
		auto cut = mode == "wrong stage" ? "wrong" : "msg_fixture_fr_2";
		int commits;
		session.revertInFlight_[session.id_] = OpencodeSession.OpencodeRevert(cut, pre[0 .. 3],
			transcriptChanged: () { ++commits; });
		session.receiveEvent(stage[0]);
		assert(commits == 0);
		if (mode == "wrong commit")
			session.revertInFlight_[session.id_].messageID = "wrong";
		if (mode != "wrong stage")
			session.receiveEvent(committed);
		if (mode == "duplicate commit")
			session.receiveEvent(committed);
		assert(commits == (mode == "ok" || mode == "output" || mode == "duplicate commit"));
		if (mode == "ok")
		{
			bool loaded;
			session.readHistory(session.id_).then((DriverHistory history) {
				assert(history.events == [init] ~ new OpencodeHistoryTranslator().translateRecords(after[0 .. 3]));
				loaded = true;
			}).ignoreResult();
			drainNextTicks();
			assert(loaded);
			assert(session.foldedIdleIds_.keys == ["msg_28f34f0740010NFvj0wNJb8aIh"]);
			session.revertInFlight_.remove(session.id_);
		}
		if (mode == "ok" || mode == "output")
			foreach (raw; stage[2 .. $])
			{
				session.receiveEvent(raw);
				if (failure.length)
				{
					assert(failure.canFind(raw));
					break;
				}
			}
		drainNextTicks();
		if (mode == "ok")
		{
			assert(!failure.length);
			assert(idleMessageId(after[$ - 1].json) in session.foldedIdleIds_);
		}
		else
			assert(failure.canFind(mode == "wrong stage" ? stage[0] : mode == "output"
				? "OpenCode root produced output during a CyDo revert" : committed), failure);
		session.server_.close();
	}
}

@("OpenCode rebases a child history window only when its revert is committed")
unittest
{
	import std.string : splitLines;

	enum page = import("opencode/child-revert.child-0.history.json");
	auto pre = jsonParse!MessagePage(import("opencode/child-revert.child-0.pre-revert.history.json")).data;
	auto frames = import("opencode/child-revert.sse.ndjson").splitLines;
	auto root = decodeSessionCreatedEvent(frames[1]).data.sessionID;
	auto first = readJsonDiscriminator(pre[0].json, "id");
	foreach (resumed; [false, true])
		foreach (committed; [false, true])
		{
			auto session = testSession();
			auto fixture = LoopbackFixture.start((request, conn) {
				auto response = new HttpResponse;
				jsonResponse(response, page);
				conn.sendResponse(response);
			});
			scope (exit) fixture.stop();
			scope (exit) session.server_.close();
			session.id_ = root;
			session.fold_ = new OpencodeSessionFold(root);
			session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
			OpencodeChildRoute route;
			string childId;
			session.onResourceDiscovered = (ref ResourceDiscovery identity) {
				childId = identity.resource.id;
				if (resumed)
					session.children_[childId].windowStart = Nullable!string(idleMessageId(pre[$ - 1].json));
				route = cast(OpencodeChildRoute) session.attachResource(identity);
				route.onPreToolUse = (request) => ToolCallRuling(ToolCallDecision.ask);
				route.onToolPermissionRequest = (prompt, escalation) => new Promise!string;
				return true;
			};
			foreach (raw; frames[2 .. $])
			{
				auto frame = decodeEventScope(raw);
				if (frame.type.startsWith("session.revert."))
				{
					if (!committed || eventSessionId(frame) != childId)
						continue;
					if (frame.type == "session.revert.staged")
						session.revertInFlight_[childId] = OpencodeSession.OpencodeRevert(first);
					session.receiveEvent(raw);
				}
				else if (!resumed || frame.type == "session.created")
					receiveRecordedChildFrame(session, raw);
			}
			assert(route !is null);
			bool settled;
			auto guard = HangGuard("OpenCode child revert window", { session.server_.close(); fixture.stop(); });
			route.readHistory(childId, null).then((DriverHistory history) {
				assert(committed && !history.events.length);
				settled = true;
				guard.cancel();
				session.server_.close();
				fixture.stop();
			}, (Exception error) {
				assert(!committed && error.msg.startsWith(resumed
					? "OpenCode history lacks window start record"
					: "OpenCode previously published record lies outside history prefix"), error.msg);
				settled = true;
				guard.cancel();
				session.server_.close();
				fixture.stop();
			}).ignoreResult();
			socketManager.loop();
			guard.assertNotFired();
			assert(settled);
		}
}

@("OpenCode settles native revert rejections, worker exit, and a committed cut with a parked notice")
unittest
{
	import ae.sys.timing : setTimeout;
	import core.time : msecs;

	foreach (outcome; ["scope changed", "stage rejected", "commit rejected", "worker exited", "parked notice", "inbox worker exited"])
	{
		auto session = testSession();
		enum records = `{"data":[{"type":"user","id":"msg_cut"}],"cursor":{}}`;
		const boundary = HistoryBoundary("msg_cut", HistoryBoundaryKind.user);
		bool changed, settled;
		uint stageRequests, commitRequests, inboxReads, prompts, rejectedPrompts, modelRequests;
		OpencodeChildRoute child;
		if (outcome == "stage rejected")
		{
			session.onResourceDiscovered = (ref ResourceDiscovery) => true;
			auto identity = ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, "child"), null, "Child");
			session.discoverChild(identity, "root", "");
			child = cast(OpencodeChildRoute) session.attachResource(identity);
		}
		const hasParkedNotice = outcome == "parked notice" || outcome == "inbox worker exited";
		if (hasParkedNotice)
		{
			session.openingHistory_ = [TranslatedEvent(toJson(SessionInitEvent(session_id: session.id_)), null)];
			session.fold_.seedInbox([OwnedJSONFragment(inboxRecord("msg_fork_notice", "synthetic", "<fork-notice>"))]);
			assert(session.fold_.hasPendingInbox && session.nativeHistoryTreeIdle);
		}
		LoopbackFixture fixture;
		auto guard = HangGuard("OpenCode revert rejection", { session.server_.close(); fixture.stop(); });
		scope (exit) fixture.stop();
		void finish()
		{
			guard.cancel();
			session.server_.close();
			fixture.stop();
		}
		void submissionRefused(Exception error)
		{
			assert(cast(OpencodeHttpException) error);
			if (++rejectedPrompts == 2)
				finish();
		}

		void finishAfterInbox()
		{
			if (!settled || session.id_ in session.revertInFlight_)
			{
				if (!guard.fired())
					setTimeout(&finishAfterInbox, 1.msecs);
				return;
			}
			assert(session.fold_.hasPendingInbox == (outcome == "inbox worker exited"));
			finish();
		}

		void exitAfterCommitResponse()
		{
			if (!session.revertInFlight_[session.id_].folded)
			{
				if (!guard.fired())
					setTimeout(&exitAfterCommitResponse, 1.msecs);
				return;
			}
			session.client.close();
			session.processExited(1);
		}

		fixture = LoopbackFixture.start((request, conn) {
			auto response = new HttpResponse;
			switch (request.resource)
			{
			case testSessionPath ~ "/message?limit=200&order=asc":
				assert(request.method == "GET");
				jsonResponse(response, outcome == "scope changed"
					? `{"data":[{"type":"user","id":"msg_cut"},{"type":"user","id":"msg_new"}],"cursor":{}}`
					: records);
				break;
			case testSessionPath ~ "/model":
				assert(outcome == "commit rejected" && settled && !session.revertInFlight_.length);
				assert(request.method == "POST" && ++modelRequests == 1);
				response.status = HttpStatusCode.NoContent;
				break;
			case testSessionPath ~ "/revert/stage":
				assert(outcome != "scope changed" && request.method == "POST" && ++stageRequests == 1);
				jsonResponse(response, `{"message":"Session is busy"}`);
				if (outcome == "stage rejected")
				{
					session.sendMessage([ContentBlock("text", "root prompt")]).except(&submissionRefused).ignoreResult();
					child.sendMessage([ContentBlock("text", "child prompt")]).except(&submissionRefused).ignoreResult();
					assert(session.posted_ is null && session.queued_.length == 1 && !child.localSubmissionsIdle);
					response.status = HttpStatusCode.Conflict;
				}
				break;
			case testSessionPath ~ "/prompt":
			case "/api/session/child/prompt":
				assert(request.method == "POST" && !session.revertInFlight_.length);
				++prompts;
				response.status = HttpStatusCode.Conflict;
				break;
			case testSessionPath ~ "/revert/commit":
				assert(request.method == "POST" && ++commitRequests == 1);
				if (outcome == "commit rejected")
				{
					jsonResponse(response, `{"message":"Session is busy"}`);
					response.status = HttpStatusCode.Conflict;
				}
				else
				{
					response.status = HttpStatusCode.NoContent;
					if (outcome == "worker exited")
						setTimeout(&exitAfterCommitResponse, 1.msecs);
					else
					{
						assert(hasParkedNotice);
						frame(session, "session.revert.committed", `{"sessionID":"root","to":"msg_cut"}`);
					}
				}
				break;
			case testSessionPath ~ "/inbox":
				assert(hasParkedNotice && request.method == "GET" && ++inboxReads == 1);
				assert(changed && session.fold_.hasPendingInbox);
				setTimeout(&finishAfterInbox, 1.msecs);
				if (outcome == "inbox worker exited")
				{
					setTimeout({
						assert(settled, "Verified undo must settle before the inbox read finishes");
						session.client.close();
						session.processExited(1);
					}, 1.msecs);
					return;
				}
				jsonResponse(response, `{"data":[]}`);
				break;
			default:
				assert(false, request.resource);
			}
			conn.sendResponse(response);
		});
		session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
		auto confirmed = selectOpencodeUndoCut(jsonParse!MessagePage(records).data, boundary);
		if (outcome == "commit rejected")
		{
			assert(session.modelChangeReady);
			session.onModelChangeReady = () {
				session.onModelChangeReady = null;
				onNextTick(socketManager, {
					assert(session.modelChangeReady);
					session.setModel(ModelChange(model: Nullable!string("provider/replacement")))
						.then((ModelSpec) { finish(); }, (Exception error) { assert(false, error.msg); }).ignoreResult();
				});
			};
		}
		session.revertNative(session.id_, boundary, false, opencodeCutDigest(confirmed),
			() { changed = true; }).then(
			() {
				assert(hasParkedNotice && changed);
				settled = true;
			},
			(Exception error) {
				assert(!changed && session.id_ !in session.revertInFlight_);
				if (outcome == "worker exited")
					assert(cast(OpencodeHttpClosed) error);
				else if (outcome == "scope changed")
					assert(error.msg == opencodeUndoScopeChanged, error.msg);
				else
					assert(error.msg.canFind("Session is busy"), error.msg);
				settled = true;
				if (outcome != "stage rejected" && outcome != "commit rejected")
					finish();
			}).ignoreResult();
		assert(!session.modelChangeReady, "A reserved native revert must hold the model change");
		socketManager.loop();
		guard.assertNotFired();
		assert(settled && stageRequests == (outcome != "scope changed"));
		assert(commitRequests == (outcome != "stage rejected" && outcome != "scope changed"));
		assert(inboxReads == hasParkedNotice);
		assert(modelRequests == (outcome == "commit rejected"));
		assert(prompts == (outcome == "stage rejected" ? 2 : 0) && rejectedPrompts == prompts);
	}
}

@("OpenCode tree idleness covers child prompts before native admission and until execution ends")
unittest
{
	import std.array : replace;

	auto session = testSession();
	OpencodeChildRoute attach(string id)
	{
		auto identity = ResourceDiscovery(TaskResource(TaskResourceKind.opencode_session, id), null, id);
		session.discoverChild(identity, "root", "");
		return cast(OpencodeChildRoute) session.attachResource(identity);
	}
	session.onResourceDiscovered = (ref ResourceDiscovery) => true;
	auto child = attach("child");
	auto sibling = attach("sibling");
	bool[] rootIdle, siblingIdle;
	session.onNativeHistoryIdleChanged = () { rootIdle ~= session.nativeHistoryTreeIdle; };
	bool ownerPublishedTreeIdle;
	bool[bool] publishedAtChildOutput;
	session.onPublishedStateChanged = () { ownerPublishedTreeIdle = session.nativeHistoryTreeIdle; };
	child.onOutput = (TranslatedEvent) {
		assert(ownerPublishedTreeIdle == session.nativeHistoryTreeIdle,
			"Owner readiness must be announced before native child output reaches the send barrier");
		publishedAtChildOutput[ownerPublishedTreeIdle] = true;
	};
	sibling.onNativeHistoryIdleChanged = () { siblingIdle ~= sibling.nativeHistoryTreeIdle; };
	session.notifyNativeIdle();
	assert(rootIdle == [true] && siblingIdle == [true]);

	enum records = `{"data":[{"type":"user","id":"msg_cut"}],"cursor":{}}`;
	const boundary = HistoryBoundary("msg_cut", HistoryBoundaryKind.user);
	auto cut = selectOpencodeUndoCut(jsonParse!MessagePage(records).data, boundary);
	auto confirmed = opencodeCutDigest(cut);
	string submissionId;
	bool accepted, refused;
	LoopbackFixture fixture;
	auto guard = HangGuard("OpenCode child admission tree idleness", { session.server_.close(); fixture.stop(); });
	scope (exit) fixture.stop();
	fixture = LoopbackFixture.start((request, conn) {
		auto response = new HttpResponse;
		if (request.resource == "/api/session/child/prompt")
		{
			assert(!child.localSubmissionsIdle && !session.nativeHistoryTreeIdle && !sibling.nativeHistoryTreeIdle);
			assert(rootIdle == [true, false] && siblingIdle == [true, false]);
			submissionId = jsonParse!Prompt(cast(string) request.data[].joinData().toGC()).id;
			session.revertNative("root", boundary, false, confirmed, () { assert(false); })
				.then(() { assert(false, "Accepted undo during child admission"); }, (Exception error) {
					assert(error.msg == "Undo needs the OpenCode session and its subagents idle", error.msg);
					assert(accepted && !session.nativeHistoryTreeIdle && !sibling.nativeHistoryTreeIdle);
					void childFrame(string name, string fields = null)
					{
						auto raw = frameJson("session." ~ name, `{"sessionID":"child"` ~ fields ~ "}", 1);
						session.receiveEvent(raw.replace(`"aggregateID":"root"`, `"aggregateID":"child"`));
					}
					const inbox = `,"inboxID":` ~ toJson(submissionId);
					childFrame("inbox.enqueued", inbox ~ `,"item":{"type":"user","delivery":"steer","payload":{"text":"hello"}}`);
					assert(!session.nativeHistoryTreeIdle && !sibling.nativeHistoryTreeIdle);
					childFrame("execution.started");
					childFrame("inbox.delivered", inbox);
					assert(!session.nativeHistoryTreeIdle && !sibling.nativeHistoryTreeIdle);
					childFrame("execution.succeeded");
					assert(session.nativeHistoryTreeIdle && sibling.nativeHistoryTreeIdle);
					assert(rootIdle == [true, false, true] && siblingIdle == [true, false, true]);
					refused = true;
					guard.cancel();
					session.server_.close();
					fixture.stop();
				}).ignoreResult();
			jsonResponse(response, `{"data":` ~ inboxRecord(submissionId, "user", "hello").replace(
				`"sessionID":"root"`, `"sessionID":"child"`) ~ "}");
		}
		else
		{
			assert(request.resource == testSessionPath ~ "/message?limit=200&order=asc", request.resource);
			jsonResponse(response, records);
		}
		conn.sendResponse(response);
	});
	session.server_.client = new OpencodeHttpClient(fixture.baseUrl, "test");
	auto hold = new SessionOutput.Barrier;
	session.output_.hold(hold);
	child.sendMessage([ContentBlock("text", "hello")]).then((AgentSubmissionReceipt) {
		assert(child.localSubmissionsIdle && !session.nativeHistoryTreeIdle && !sibling.nativeHistoryTreeIdle);
		accepted = true;
	}).ignoreResult();
	assert(!child.localSubmissionsIdle && !session.nativeHistoryTreeIdle && !sibling.nativeHistoryTreeIdle);
	session.output_.commit(hold);
	socketManager.loop();
	guard.assertNotFired();
	assert(refused && publishedAtChildOutput.get(false, false)
		&& publishedAtChildOutput.get(true, false));
}

@("OpenCode model eligibility waits for execution and held output to settle")
unittest
{
	foreach (holdOutput; [false, true])
	{
		auto session = new OpencodeSession;
		int ready;
		session.onModelChangeReady = () { ++ready; };
		assert(!session.modelChangeReady && ready == 0);

		NativeSession data;
		data.id = "root";
		session.finishOpening(data, "{}", "/work", SessionConfig.init, OpencodeReplay.init, null, null, null, null).ignoreResult();
		drainNextTicks();
		assert(session.modelChangeReady && ready == 1);

		execution(session, "started");
		drainNextTicks();
		assert(!session.modelChangeReady && ready == 1);
		auto barrier = new SessionOutput.Barrier;
		if (holdOutput)
			session.output_.hold(barrier);
		execution(session, "succeeded");
		drainNextTicks();
		if (holdOutput)
		{
			assert(!session.modelChangeReady && ready == 1);
			session.output_.commit(barrier);
			drainNextTicks();
		}
		assert(session.modelChangeReady && ready == 2);
		session.end(EndMode.terminate);
		assert(!session.modelChangeReady && ready == 2);
	}
}
