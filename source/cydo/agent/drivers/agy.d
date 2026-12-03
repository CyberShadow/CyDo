module cydo.agent.drivers.agy;
import cydo.runtime.launch.types : MemoryKill;

import core.time : seconds;

import std.algorithm : startsWith;
import std.array : join;
import std.conv : to;
import std.exception : enforce;
import std.file : attrIsFile, exists, isDir, mkdirRecurse, rmdirRecurse;
import std.format : format;
import std.logger : warningf;
import std.path : baseName, buildPath, dirName;
import std.string : indexOf, strip;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import ae.utils.array : nonNull;
import ae.utils.json : JSONFragment, JSONName, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.jsonrpc : JsonRpcException, JsonRpcResponse;
import ae.utils.promise : Promise, reject, resolve;
import ae.utils.promise.await : async, await;
import ae.utils.time.types : AbsTime;

import cydo.agent.acp;
import cydo.agent.contract : Agent, DiscoveredSession, DriverHistory, DriverHistoryLaunch,
	DriverServedHistoryAgent, HistoryReplay, InterruptedToolCallRepair, NativeSessionMetadataAgent,
	PersistedHistoryBoundary, RewindResult, SessionConfig, SessionMeta, UncorrelatedMcpAgent;
import cydo.agent.process : AgentProcess, ExecFailure, FramingMode, SandboxInitLaunch;
import cydo.agent.session : AgentSession, AgentSubmissionReceipt, BackgroundWork,
	betweenTurnsRejection, EndingCause, EndMode, MessageSource, ModelChange,
	SessionEnding, SubmissionHistoryCancelled;
import cydo.agent.session_output : SessionOutput;
import cydo.foundation.platform.path : existingPathAttributes;
import cydo.foundation.system.framing : isSystemFramed, ParsedSystemFraming,
	stripTaskSystemPromptWrapper, tryParseSystemFraming;
import cydo.foundation.system.known_messages : KnownSystemMessageKind, KnownSystemMessageMatch,
	tryKnownSystemMessageMatch;
import cydo.foundation.text.title : truncateTitle;
import cydo.protocol;
import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.environment : effectiveChildEnvValue;
import cydo.runtime.launch.sandbox : cleanup, cydoBinaryDir, cydoBinaryPath, effectiveEnvValue,
	executableMountPaths, prepareProcessLaunch, resolveExecutablePath;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.types : NativeHistoryProfile, NativeHistoryRule,
	NativeProfileSupportRequirement, ProcessLaunch, ResolvedSandbox;

// ---------------------------------------------------------------------------
// ACP update -> CyDo TranslatedEvent translator (shared by live & session/load)
// ---------------------------------------------------------------------------

package(cydo.agent) final class AgyUpdateTranslator
{
	private string activeItemId_;
	private string activeItemType_;
	private int nextItemSeq_;
	private bool[string] openTools_;
	private string model_;
	private string effort_;
	private bool replayMode_;
	private bool replayHasAssistantOutput_;
	private string turnResultText_;

	this(bool replayMode = false, string initialModel = null, string initialEffort = null)
	{
		replayMode_ = replayMode;
		model_ = initialModel;
		effort_ = initialEffort;
	}

	@property string model() const { return model_; }
	@property string effort() const { return effort_; }
	@property void model(string value) { model_ = value; }
	@property void effort(string value) { effort_ = value; }

	private string nextItemId(string prefix)
	{
		return replayMode_
			? format("replay-%s-%d", prefix, ++nextItemSeq_)
			: format("%s-%d", prefix, ++nextItemSeq_);
	}

	private TranslatedEvent[] closeActiveStreamItem(string rawJson = null)
	{
		if (activeItemId_.length == 0)
			return null;
		ItemCompletedEvent ev;
		ev.item_id = activeItemId_;
		activeItemId_ = null;
		activeItemType_ = null;
		return [TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0)];
	}

	private TranslatedEvent[] appendStreamChunk(string itemType, string deltaType,
		string text, string rawJson)
	{
		if (text.length == 0)
			return null;
		TranslatedEvent[] out_;
		if (activeItemType_ != itemType)
		{
			out_ ~= closeActiveStreamItem();
			activeItemId_ = nextItemId(itemType);
			activeItemType_ = itemType;
			ItemStartedEvent startEv;
			startEv.item_id = activeItemId_;
			startEv.item_type = itemType;
			startEv.is_replay = replayMode_;
			out_ ~= TranslatedEvent(toJson(startEv), rawJson, AbsTime.init, 0);
		}
		if (replayMode_)
			replayHasAssistantOutput_ = true;
		ItemDeltaEvent deltaEv;
		deltaEv.item_id = activeItemId_;
		deltaEv.delta_type = deltaType;
		deltaEv.content = text;
		out_ ~= TranslatedEvent(toJson(deltaEv), rawJson, AbsTime.init, 0);
		return out_;
	}

	/// Reset accumulated assistant text for a new turn.
	void resetTurnText()
	{
		turnResultText_ = null;
	}

	/// Return and clear the final assistant text accumulated during this turn.
	string takeTurnResultText()
	{
		auto text = turnResultText_;
		turnResultText_ = null;
		return text;
	}

	/// Close any open streaming block (called at end of turn or end of replay).
	TranslatedEvent[] flushOpenItems()
	{
		openTools_ = null;
		auto out_ = closeActiveStreamItem();
		if (replayMode_ && replayHasAssistantOutput_)
		{
			replayHasAssistantOutput_ = false;
			TurnResultEvent doneEv;
			doneEv.subtype = "success";
			out_ ~= TranslatedEvent(toJson(doneEv), null, AbsTime.init, 0);
		}
		return out_;
	}

	TranslatedEvent[] translate(JSONFragment rawUpdate)
	{
		auto rawJson = rawUpdate.json;
		auto upd = jsonParse!AcpSessionUpdate(rawJson);

		switch (upd.sessionUpdate)
		{
		case "user_message_chunk":
		{
			auto out_ = flushOpenItems();
			auto item = upd.contentItem();
			if (item.type == "text" && item.text.length > 0)
			{
				ItemStartedEvent ev;
				ev.item_id = nextItemId("user");
				ev.item_type = "user_message";
				ev.text = item.text;
				ev.content = [ContentBlock("text", item.text)];
				ev.is_replay = replayMode_;
				out_ ~= TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0);
			}
			else if (item.type == "image" && item.data.length > 0)
			{
				ItemStartedEvent ev;
				ev.item_id = nextItemId("user");
				ev.item_type = "user_message";
				ev.content = [ContentBlock("image", null, null, null, JSONFragment.init,
					item.data, item.mimeType)];
				ev.is_replay = replayMode_;
				out_ ~= TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0);
			}
			return out_;
		}

		case "agent_message_chunk":
		{
			auto item = upd.contentItem();
			if (item.type == "text" && item.text.length > 0)
				turnResultText_ ~= item.text;
			return appendStreamChunk("text", "text_delta", item.text, rawJson);
		}

		case "agent_thought_chunk":
		{
			auto item = upd.contentItem();
			return appendStreamChunk("thinking", "thinking_delta", item.text, rawJson);
		}

		case "tool_call":
		{
			turnResultText_ = null;
			auto out_ = closeActiveStreamItem();
			auto callId = upd.toolCallId.length > 0 ? upd.toolCallId : nextItemId("tool");
			auto rawName = upd.name.length > 0 ? upd.name : upd.title;
			string name, toolServer, toolSource;
			decomposeToolName(rawName, name, toolServer, toolSource, "_");
			if (toolSource is null)
				decomposeToolName(rawName, name, toolServer, toolSource, "__");

			auto inputFrag = upd.args.json.length > 0 ? upd.args
				: (upd.rawInput.json.length > 0 ? upd.rawInput : JSONFragment("{}"));

			ItemStartedEvent ev;
			ev.item_id = callId;
			ev.item_type = "tool_use";
			ev.name = name;
			ev.tool_server = toolServer;
			ev.tool_source = toolSource;
			ev.input = inputFrag;
			ev.is_replay = replayMode_;
			if (replayMode_)
				replayHasAssistantOutput_ = true;
			out_ ~= TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0);

			if (upd.status == "completed" || upd.status == "failed")
			{
				bool isErr = upd.status == "failed";
				ItemCompletedEvent compEv;
				compEv.item_id = callId;
				compEv.is_error = isErr;
				out_ ~= TranslatedEvent(toJson(compEv), rawJson, AbsTime.init, 0);

				ItemResultEvent resEv;
				resEv.item_id = callId;
				resEv.content = extractToolResultContent(upd);
				resEv.is_error = isErr;
				out_ ~= TranslatedEvent(toJson(resEv), rawJson, AbsTime.init, 0);
			}
			else
				openTools_[callId] = true;
			return out_;
		}

		case "tool_call_update":
		{
			TranslatedEvent[] out_;
			auto callId = upd.toolCallId;
			if (callId.length == 0)
				return null;

			if (upd.status != "completed" && upd.status != "failed")
				return null;

			bool isErr = upd.status == "failed";
			if (callId in openTools_)
			{
				openTools_.remove(callId);
				ItemCompletedEvent compEv;
				compEv.item_id = callId;
				compEv.is_error = isErr;
				out_ ~= TranslatedEvent(toJson(compEv), rawJson, AbsTime.init, 0);
			}

			JSONFragment resultContent = extractToolResultContent(upd);
			ItemResultEvent resEv;
			resEv.item_id = callId;
			resEv.content = resultContent;
			resEv.is_error = isErr;
			out_ ~= TranslatedEvent(toJson(resEv), rawJson, AbsTime.init, 0);
			return out_;
		}

		case "session_info_update":
		{
			if (upd.title.length == 0)
				return null;
			SessionSummaryEvent ev;
			ev.summary = upd.title;
			return [TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0)];
		}

		case "config_option_update":
		{
			string newModel = model_;
			string newEffort = effort_;
			foreach (opt; upd.configOptions)
			{
				if (opt.id == "model" && opt.currentValue.length > 0)
					newModel = opt.currentValue;
				else if (opt.id == "thought_level" && opt.currentValue.length > 0)
					newEffort = opt.currentValue;
			}
			bool changed = newModel != model_ || newEffort != effort_;
			model_ = newModel;
			effort_ = newEffort;
			if (!changed || model_.length == 0)
				return null;
			SessionMetadataEvent ev;
			ev.model = formatModelDisplay(model_, effort_);
			return [TranslatedEvent(toJson(ev), rawJson, AbsTime.init, 0)];
		}

		case "usage_update":
		case "available_commands_update":
		case "current_mode_update":
			return null;

		default:
			return [TranslatedEvent(
				makeUnrecognizedEvent("unknown ACP sessionUpdate: " ~ upd.sessionUpdate),
				rawJson, AbsTime.init, 0)];
		}
	}

	private static JSONFragment extractToolResultContent(const ref AcpSessionUpdate upd)
	{
		auto entries = upd.toolCallContent();
		if (entries.length > 0)
		{
			string combined;
			foreach (ref entry; entries)
			{
				if (entry.content.text.length > 0)
				{
					if (combined.length > 0)
						combined ~= "\n";
					combined ~= entry.content.text;
				}
			}
			if (combined.length > 0)
				return JSONFragment(toJson(combined));
		}
		if (upd.rawOutput.json !is null && upd.rawOutput.json.length > 0)
			return upd.rawOutput;
		return JSONFragment(`""`);
	}
}

private string formatModelDisplay(string model, string effort)
{
	if (model.length == 0)
		return "";
	if (effort.length == 0)
		return model;
	return model ~ "-" ~ effort;
}

private JSONFragment buildAgySystemPromptMeta(string appendSystemPrompt)
{
	if (appendSystemPrompt.length == 0)
		return JSONFragment.init;
	struct SystemPromptMeta { string append; }
	struct AntigravityMeta { SystemPromptMeta systemPrompt; }
	struct MetaEnvelope { AntigravityMeta antigravity; }
	return JSONFragment(toJson(MetaEnvelope(AntigravityMeta(SystemPromptMeta(appendSystemPrompt)))));
}

private AcpMcpServerStdio[] buildAgyMcpServers(int tid, const ref SessionConfig config)
{
	if (config.mcpSocketPath.length == 0)
		return [];
	auto cydoBin = cydoBinaryPath;
	if (cydoBin.length == 0)
		return [];
	return [AcpMcpServerStdio(
		"cydo",
		cydoBin,
		["mcp-server"],
		[
			AcpMcpEnvVar("CYDO_TID", to!string(tid)),
			AcpMcpEnvVar("CYDO_SOCKET", config.mcpSocketPath.nonNull),
			AcpMcpEnvVar("CYDO_TOOL_PLACEHOLDERS", toJson(config.toolPlaceholders)),
			AcpMcpEnvVar("CYDO_INCLUDE_TOOLS",
				config.includeTools is null ? "" : config.includeTools.join(",")),
			AcpMcpEnvVar("CYDO_MCP_ALLOW_EMPTY_CALL_ID", "1"),
		],
	)];
}

private Exception agyStartupError(Exception error)
{
	if (auto authError = cast(AcpAuthenticateFailed) error)
		return new Exception("Sign in to Antigravity with a Google account by running `agy acp --login` in a terminal, then retry. " ~ authError.msg,
			authError);
	return error;
}

private string[] buildAgyAcpCmd(string exe, string geminiDir, string appDataName, bool bypassPermissions)
{
	string[] cmd = [
		exe, "acp", "--stdio", "--worker", "--disable-telemetry",
		"--gemini-dir", geminiDir, "--app-data-dir", appDataName,
	];
	if (bypassPermissions)
		cmd ~= "--dangerously-skip-permissions";
	return cmd;
}

// ---------------------------------------------------------------------------
// AgySession — AgentSession backed by `agy acp`.
// ---------------------------------------------------------------------------

final class AgySession : AgentSession, AcpSessionHandler
{
	private struct QueuedPrompt
	{
		const(ContentBlock)[] content;
		string correlationId;
		Promise!AgentSubmissionReceipt receipt;
	}

	private AcpProcess server_;
	private int tid_;
	private string resumeSessionId_;
	private string sessionId_;
	private ProcessLaunch launch_;
	private string workDir_;
	private SessionConfig config_;
	private AgyUpdateTranslator translator_;
	private AgyUpdateTranslator replayTranslator_;
	private SessionOutput output_;
	private SessionEnding ending_;

	private bool sessionReady_;
	private bool loadingResumedHistory_;
	private bool resumedHistorySettled_;
	private TranslatedEvent[] resumedHistoryEvents_;
	private Promise!DriverHistory resumedHistory_;
	private bool turnInFlight_;
	private bool endingRequested_;
	private bool exited_;
	private int exitStatus_;
	private string startupFailure_;
	private TranslatedEvent startupFailureReport_;
	private Nullable!ExecFailure execFailure_;
	private QueuedPrompt[] pendingPrompts_;

	private void delegate(string) onNativeSessionStarted_;
	private void delegate(string) onNativeSessionPersisted_;
	private string persistedSessionId_;
	private void delegate(string) onStderr_;
	private void delegate(int) onExit_;
	private void delegate() onReaped_;
	private void delegate() onToolCallsAbandoned_;

	this(int tid, string resumeSessionId, ProcessLaunch launch, SessionConfig config)
	{
		tid_ = tid;
		resumeSessionId_ = resumeSessionId;
		launch_ = launch;
		workDir_ = launch.workDir;
		config_ = config;
		translator_ = new AgyUpdateTranslator(false, config.model, config.effort);
		output_ = new SessionOutput;
		if (resumeSessionId_.length > 0)
		{
			replayTranslator_ = new AgyUpdateTranslator(replayMode: true);
			resumedHistory_ = new Promise!DriverHistory;
		}

		auto env = launch.sandbox.env.dup;
		if ("BROWSER" !in env)
			env["BROWSER"] = "false";

		auto exe = launch.executablePath.length > 0 ? launch.executablePath : "agy";
		auto cmd = buildAgyAcpCmd(exe, dirName(launch.nativeHistoryProfile.root),
			baseName(launch.nativeHistoryProfile.root), true);

		AcpStartOptions opts;
		opts.serverLabel = "Antigravity ACP";
		opts.authMethodId = "oauth-personal";
		opts.initializeParams.protocolVersion = 1;
		opts.initializeParams.clientCapabilities = JSONFragment(
			`{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}`);
		opts.initializeParams.clientInfo = AcpClientInfo("cydo", "0.1.0");

		auto initLaunch = SandboxInitLaunch(launch.wrapperPrefix, cmd, launch.bwrapIndex, requireNonInitParent: true);
		server_ = new AcpProcess(initLaunch, env, launch.workDir, format("agy-%d", tid), opts);
		server_.onReady(&onServerReady, &onServerStartupFailed);
	}

	// ---- Lifecycle setup after ACP initialize + authenticate ----

	private void onServerReady()
	{
		if (endingRequested_ || server_.dead)
			return;

		auto mcpServers = buildAgyMcpServers(tid_, config_);
		auto meta = buildAgySystemPromptMeta(config_.appendSystemPrompt);

		Promise!JsonRpcResponse openPromise;
		if (resumeSessionId_.length > 0)
		{
			loadingResumedHistory_ = true;
			server_.registerSession(resumeSessionId_, this);
			AcpSessionLoadParams params;
			params.sessionId = resumeSessionId_;
			params.cwd = workDir_;
			params.mcpServers = mcpServers;
			params._meta = meta;
			openPromise = server_.sendRequest("session/load", toJson(params));
		}
		else
		{
			AcpSessionNewParams params;
			params.cwd = workDir_;
			params.mcpServers = mcpServers;
			params._meta = meta;
			openPromise = server_.sendRequest("session/new", toJson(params));
		}

		openPromise.then((JsonRpcResponse resp) {
			if (resp.isError)
			{
				failSessionStart(resp.error.get.message);
				return;
			}
			auto res = resp.result.deserializeTo!AcpSessionResult();
			sessionId_ = res.sessionId.length > 0 ? res.sessionId : resumeSessionId_;
			if (sessionId_.length == 0)
			{
				failSessionStart("Antigravity ACP returned an empty sessionId");
				return;
			}
			if (loadingResumedHistory_)
			{
				loadingResumedHistory_ = false;
				resumedHistoryEvents_ ~= replayTranslator_.flushOpenItems();
				if (sessionId_ != resumeSessionId_)
				{
					server_.unregisterSession(resumeSessionId_);
					server_.registerSession(sessionId_, this);
				}
				if (resumedHistory_ !is null && !resumedHistorySettled_)
				{
					resumedHistorySettled_ = true;
					resumedHistory_.fulfill(DriverHistory(resumedHistoryEvents_, 0));
				}
			}
			else
				server_.registerSession(sessionId_, this);

			// Seed translator model/effort from ACP response defaults.
			foreach (opt; res.configOptions)
			{
				if (opt.id == "model" && opt.currentValue.length > 0 && translator_.model.length == 0)
					translator_.model = opt.currentValue;
				else if (opt.id == "thought_level" && opt.currentValue.length > 0 && translator_.effort.length == 0)
					translator_.effort = opt.currentValue;
			}

			applyInitialModelAndFinishStart();
		}, (Exception e) {
			failSessionStart(agyStartupError(e).msg);
		}).ignoreResult();
	}

	private void applyInitialModelAndFinishStart()
	{
		Promise!void chain = resolve();
		if (config_.model.length > 0)
		{
			auto modelVal = config_.model;
			chain = chain.then(() => applyConfigOption("model", modelVal));
		}
		if (config_.effort.length > 0)
		{
			auto effortVal = config_.effort;
			chain = chain.then(() => applyConfigOption("thought_level", effortVal));
		}

		chain.then(() {
			finishSessionStart();
		}, (Exception e) {
			failSessionStart(e.msg);
		}).ignoreResult();
	}

	private Promise!void applyConfigOption(string configId, string value)
	{
		return server_.sendRequest("session/set_config_option",
			toJson(AcpSetConfigOptionParams(sessionId_, configId, value)))
		.then((JsonRpcResponse resp) {
			if (resp.isError)
				throw new JsonRpcException(resp.error.get);
			if (configId == "model")
				translator_.model = value;
			else if (configId == "thought_level")
				translator_.effort = value;
		});
	}

	private void finishSessionStart()
	{
		if (exited_ || endingRequested_)
			return;
		sessionReady_ = true;

		SessionInitEvent initEv;
		initEv.session_id = sessionId_;
		initEv.model = formatModelDisplay(translator_.model, translator_.effort);
		initEv.cwd = workDir_;
		initEv.agent = "agy";
		initEv.agent_name = config_.agentName;
		initEv.agent_version = server_.initializeResult.agentInfo.version_;
		initEv.permission_mode = "auto";
		output_.publish(TranslatedEvent(toJson(initEv), null, AbsTime.init, 0));

		if (onNativeSessionStarted_)
			onNativeSessionStarted_(sessionId_);

		// session/new commits the native database before it returns.
		persistedSessionId_ = sessionId_;
		if (onNativeSessionPersisted_)
			onNativeSessionPersisted_(persistedSessionId_);

		drainPendingPrompts();
	}

	private void onServerStartupFailed(Exception e)
	{
		failSessionStart(e.msg);
	}

	private void failSessionStart(string message)
	{
		loadingResumedHistory_ = false;
		if (resumedHistory_ !is null && !resumedHistorySettled_)
		{
			resumedHistorySettled_ = true;
			resumedHistory_.reject(new Exception(message));
		}
		if (startupFailure_.length == 0)
			startupFailure_ = message;
		rejectPendingPrompts(new Exception(message));
		server_.shutdown();
	}

	// ---- AgentSession implementation ----

	Promise!void setModel(ModelChange change)
	{
		if (turnInFlight_)
			return reject!void(new Exception(betweenTurnsRejection));
		if (!sessionReady_ || server_.dead)
			return reject!void(new Exception("Antigravity session is not ready"));

		Promise!void chain = resolve();
		if (!change.model.isNull && change.model.get.length > 0)
		{
			auto m = change.model.get;
			chain = chain.then(() => applyConfigOption("model", m));
		}
		if (!change.effort.isNull && change.effort.get.length > 0)
		{
			auto ef = change.effort.get;
			chain = chain.then(() => applyConfigOption("thought_level", ef));
		}
		return chain.then(() {
			SessionMetadataEvent meta;
			meta.model = formatModelDisplay(translator_.model, translator_.effort);
			output_.publish(TranslatedEvent(toJson(meta), null, AbsTime.init, 0));
		});
	}

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId = null, bool isContextBootstrap = false,
		string nativeSubmissionUuid = null, MessageSource source = MessageSource.harness)
	{
		if (inputClosed)
			return reject!AgentSubmissionReceipt(new Exception("Antigravity session input is closed"));

		auto receipt = new Promise!AgentSubmissionReceipt;
		pendingPrompts_ ~= QueuedPrompt(content.dup, correlationId, receipt);
		if (sessionReady_ && !turnInFlight_)
		{
			import ae.net.asockets : onNextTick, socketManager;
			onNextTick(socketManager, &drainPendingPrompts);
		}
		return receipt;
	}

	private void drainPendingPrompts()
	{
		if (!sessionReady_ || turnInFlight_ || pendingPrompts_.length == 0 || inputClosed)
			return;
		auto next = pendingPrompts_[0];
		pendingPrompts_ = pendingPrompts_[1 .. $];
		dispatchPrompt(next);
	}

	private void dispatchPrompt(QueuedPrompt prompt)
	{
		turnInFlight_ = true;
		translator_.resetTurnText();

		// Hold the user echo and turn/working behind a barrier until the App's
		// submission-acceptance continuation runs on the next tick.
		auto barrier = new SessionOutput.Barrier;
		ItemStartedEvent userEv;
		userEv.item_id = format("user-%s", prompt.correlationId.length ? prompt.correlationId : "msg");
		userEv.item_type = "user_message";
		userEv.text = extractContentText(prompt.content);
		userEv.content = cast(ContentBlock[]) prompt.content;
		userEv.correlation_id = prompt.correlationId;
		output_.publishEcho(barrier, TranslatedEvent(toJson(userEv), null, AbsTime.init, 0));
		output_.publish(TranslatedEvent(toJson(TurnWorkingEvent()), null, AbsTime.init, 0));

		AcpPromptContentBlock[] blocks;
		foreach (ref block; prompt.content)
		{
			if (block.type == "text")
				blocks ~= AcpPromptContentBlock("text", block.text);
			else if (block.type == "image" && block.data.length > 0)
				blocks ~= AcpPromptContentBlock("image", null, block.data, block.media_type);
		}
		if (blocks.length == 0)
			blocks ~= AcpPromptContentBlock("text", "");

		prompt.receipt.fulfill(AgentSubmissionReceipt.appServerAccepted);
		output_.commit(barrier);

		server_.sendRequest("session/prompt",
			toJson(AcpSessionPromptParams(sessionId_, blocks)))
		.then((JsonRpcResponse resp) {
			foreach (ev; translator_.flushOpenItems())
				output_.publish(ev);

			turnInFlight_ = false;
			if (resp.isError)
			{
				TurnResultEvent errEv;
				errEv.subtype = "error";
				errEv.is_error = true;
				errEv.errors = [resp.error.get.message];
				output_.publish(TranslatedEvent(toJson(errEv), resp.error.get.message, AbsTime.init, 0));
			}
			else
			{
				auto pr = resp.result.deserializeTo!AcpPromptResult();
				TurnStopEvent stopEv;
				stopEv.model = formatModelDisplay(translator_.model, translator_.effort);
				stopEv.usage = UsageInfo(pr.usage.inputTokens, pr.usage.outputTokens);
				output_.publish(TranslatedEvent(toJson(stopEv), null, AbsTime.init, 0));

				TurnResultEvent resEv;
				resEv.subtype = pr.stopReason == "cancelled" ? "interrupted" : "success";
				resEv.is_error = false;
				resEv.num_turns = 1;
				resEv.result = translator_.takeTurnResultText();
				resEv.usage = UsageInfo(pr.usage.inputTokens, pr.usage.outputTokens);
				resEv.stop_reason = pr.stopReason;
				resEv.end_reason = pr.stopReason == "cancelled"
					? TurnEndReason.interrupted : TurnEndReason.completed;
				output_.publish(TranslatedEvent(toJson(resEv), null, AbsTime.init, 0));
			}

			if (endingRequested_)
				server_.shutdown();
			else
				drainPendingPrompts();
		}, (Exception e) {
			turnInFlight_ = false;
			if (!exited_)
			{
				TurnResultEvent errEv;
				errEv.subtype = "error";
				errEv.is_error = true;
				errEv.errors = [e.msg];
				output_.publish(TranslatedEvent(toJson(errEv), null, AbsTime.init, 0));
			}
		}).ignoreResult();
	}

	private void rejectPendingPrompts(Exception e)
	{
		auto queued = pendingPrompts_;
		pendingPrompts_ = null;
		foreach (ref p; queued)
			p.receipt.reject(e);
	}

	void invalidatePendingSubmittedMessages()
	{
		rejectPendingPrompts(new SubmissionHistoryCancelled("history lineage changed"));
	}

	@property bool supportsImages() const { return true; }

	void interrupt()
	{
		if (sessionId_.length > 0 && !server_.inputClosed)
			server_.sendNotification("session/cancel", toJson(AcpSessionCancelParams(sessionId_)));
	}

	bool kill()
	{
		endingRequested_ = true;
		rejectPendingPrompts(new Exception("Antigravity session killed"));
		return server_.kill();
	}

	@property bool canKill() const { return server_.canKill; }
	@property void onReaped(void delegate() callback) { onReaped_ = callback; }
	@property string killScope() const { return "process"; }

	void end(EndMode mode)
	{
		endingRequested_ = true;
		rejectPendingPrompts(new Exception("Antigravity session ending"));
		final switch (mode)
		{
		case EndMode.finishTurn:
			if (!turnInFlight_)
				closeAndShutdown();
			break;
		case EndMode.cancelTurn:
			interrupt();
			closeAndShutdown();
			break;
		case EndMode.terminate:
			interrupt();
			server_.terminate();
			break;
		}
	}

	private void closeAndShutdown()
	{
		if (sessionId_.length > 0 && !server_.dead)
		{
			server_.sendRequest("session/close", toJson(AcpSessionCloseParams(sessionId_)))
				.then((JsonRpcResponse) { server_.shutdown(); },
					(Exception) { server_.shutdown(); }).ignoreResult();
		}
		else
			server_.shutdown();
	}

	@property void onEnding(void delegate(EndingCause cause, string reason) callback) { ending_.handler = callback; }
	@property void onNativeSessionStarted(void delegate(string sessionId) callback) { onNativeSessionStarted_ = callback; }
	@property void onOutput(void delegate(TranslatedEvent) dg) { output_.sink = dg; }
	@property void onStderr(void delegate(string line) dg) { onStderr_ = dg; }
	@property string startupFailure() { return startupFailure_; }
	@property TranslatedEvent startupFailureReport() { return startupFailureReport_; }
	@property Nullable!ExecFailure execFailure() { return execFailure_; }
	@property void onNativeSessionPersisted(void delegate(string) callback)
	{
		onNativeSessionPersisted_ = callback;
		if (persistedSessionId_.length && callback)
			callback(persistedSessionId_);
	}
	@property Nullable!MemoryKill memoryKill() { return Nullable!MemoryKill.init; }
	@property void onExit(void delegate(int status) dg) { onExit_ = dg; }
	@property void onToolCallsAbandoned(void delegate() dg) { onToolCallsAbandoned_ = dg; }
	package @property ProcessLaunch launch() { return launch_; }
	package @property Promise!DriverHistory resumedHistory() { return resumedHistory_; }
	@property bool alive() { return !exited_ && !server_.dead; }
	@property bool toolCallsSurviveStdinClose() { return false; }
	@property bool inputClosed() { return endingRequested_ || exited_ || server_.inputClosed; }
	@property const(BackgroundWork)[] backgroundWork() { return null; }

	// ---- AcpSessionHandler implementation ----

	void handleSessionUpdate(JSONFragment rawUpdate)
	{
		if (loadingResumedHistory_)
		{
			resumedHistoryEvents_ ~= replayTranslator_.translate(rawUpdate);
			return;
		}
		if (!sessionReady_)
			return;
		if (!turnInFlight_)
		{
			AcpSessionUpdate probe;
			try
				probe = jsonParse!AcpSessionUpdate(rawUpdate.json);
			catch (Exception)
				return;
			if (probe.sessionUpdate != "session_info_update"
				&& probe.sessionUpdate != "config_option_update")
				return;
		}
		foreach (ev; translator_.translate(rawUpdate))
			output_.publish(ev);
	}

	Promise!AcpPermissionResult handlePermissionRequest(AcpPermissionRequest params)
	{
		// Auto-approve the first allow option when running under CyDo's sandbox.
		foreach (opt; params.options)
		{
			auto optId = opt.optionId.length > 0 ? opt.optionId : opt.optionIdSnake;
			if (optId.length > 0 && (opt.kind == "allow_once" || opt.kind == "allow_always"))
				return resolve(AcpPermissionResult(AcpPermissionOutcome("selected", optId)));
		}
		if (params.options.length > 0)
		{
			auto optId = params.options[0].optionId.length > 0
				? params.options[0].optionId : params.options[0].optionIdSnake;
			if (optId.length > 0)
				return resolve(AcpPermissionResult(AcpPermissionOutcome("selected", optId)));
		}
		return resolve(AcpPermissionResult.cancelled);
	}

	Promise!AcpFsReadTextFileResult handleFsReadTextFile(AcpFsReadTextFileParams)
	{
		return reject!AcpFsReadTextFileResult(new Exception("Host fs/read_text_file is not enabled"));
	}

	Promise!AcpEmptyResult handleFsWriteTextFile(AcpFsWriteTextFileParams)
	{
		return reject!AcpEmptyResult(new Exception("Host fs/write_text_file is not enabled"));
	}

	Promise!AcpTerminalCreateResult handleTerminalCreate(AcpTerminalCreateParams)
	{
		return reject!AcpTerminalCreateResult(new Exception("Host terminal RPCs are not enabled"));
	}

	Promise!AcpTerminalOutputResult handleTerminalOutput(AcpTerminalIdParams)
	{
		return reject!AcpTerminalOutputResult(new Exception("Host terminal RPCs are not enabled"));
	}

	Promise!AcpTerminalExitResult handleTerminalWaitForExit(AcpTerminalIdParams)
	{
		return reject!AcpTerminalExitResult(new Exception("Host terminal RPCs are not enabled"));
	}

	Promise!AcpEmptyResult handleTerminalKill(AcpTerminalIdParams)
	{
		return reject!AcpEmptyResult(new Exception("Host terminal RPCs are not enabled"));
	}

	Promise!AcpEmptyResult handleTerminalRelease(AcpTerminalIdParams)
	{
		return reject!AcpEmptyResult(new Exception("Host terminal RPCs are not enabled"));
	}

	void handleStderr(string line)
	{
		if (onStderr_)
			onStderr_(line);
	}

	void handleServerExit(int status, Exception startupError)
	{
		if (exited_)
			return;
		exited_ = true;
		exitStatus_ = status;
		execFailure_ = server_.execFailure;
		if (startupError !is null && startupFailure_.length == 0)
			startupFailure_ = agyStartupError(startupError).msg;
		loadingResumedHistory_ = false;
		if (resumedHistory_ !is null && !resumedHistorySettled_)
		{
			resumedHistorySettled_ = true;
			resumedHistory_.reject(new Exception(
				startupFailure_.length > 0 ? startupFailure_ : "Antigravity ACP server exited"));
		}
		if (sessionId_.length > 0)
			server_.unregisterSession(sessionId_);
		else if (resumeSessionId_.length > 0)
			server_.unregisterSession(resumeSessionId_);
		rejectPendingPrompts(new Exception("Antigravity ACP server exited"));
		if (onToolCallsAbandoned_)
			onToolCallsAbandoned_();
		if (onExit_)
			onExit_(status);
	}

	void beginEnding(EndingCause cause, string reason)
	{
		if (ending_.begin(cause))
			ending_.notify(reason);
	}

	void notifyReaped()
	{
		if (onReaped_)
			onReaped_();
	}
}

// ---------------------------------------------------------------------------
// Transient `session/load` history reader (DriverServedHistoryAgent).
// ---------------------------------------------------------------------------

private final class AgyHistoryLoadHandler : AcpSessionHandler
{
	AgyUpdateTranslator translator;
	TranslatedEvent[] events;
	void delegate(int, Exception) onDone;

	this()
	{
		translator = new AgyUpdateTranslator(replayMode: true);
	}

	@property bool inputClosed() { return false; }
	void handleSessionUpdate(JSONFragment rawUpdate) { events ~= translator.translate(rawUpdate); }
	Promise!AcpPermissionResult handlePermissionRequest(AcpPermissionRequest) { return resolve(AcpPermissionResult.cancelled); }
	Promise!AcpFsReadTextFileResult handleFsReadTextFile(AcpFsReadTextFileParams) { return reject!AcpFsReadTextFileResult(new Exception("disabled")); }
	Promise!AcpEmptyResult handleFsWriteTextFile(AcpFsWriteTextFileParams) { return reject!AcpEmptyResult(new Exception("disabled")); }
	Promise!AcpTerminalCreateResult handleTerminalCreate(AcpTerminalCreateParams) { return reject!AcpTerminalCreateResult(new Exception("disabled")); }
	Promise!AcpTerminalOutputResult handleTerminalOutput(AcpTerminalIdParams) { return reject!AcpTerminalOutputResult(new Exception("disabled")); }
	Promise!AcpTerminalExitResult handleTerminalWaitForExit(AcpTerminalIdParams) { return reject!AcpTerminalExitResult(new Exception("disabled")); }
	Promise!AcpEmptyResult handleTerminalKill(AcpTerminalIdParams) { return reject!AcpEmptyResult(new Exception("disabled")); }
	Promise!AcpEmptyResult handleTerminalRelease(AcpTerminalIdParams) { return reject!AcpEmptyResult(new Exception("disabled")); }
	void handleStderr(string) {}
	void handleServerExit(int status, Exception startupError)
	{
		if (onDone)
			onDone(status, startupError);
	}
	void beginEnding(EndingCause, string) {}
	void notifyReaped() {}
}

private final class AgyOneShotHandler : AcpSessionHandler
{
	string textBuf;
	void delegate(int, Exception) onDone;

	@property bool inputClosed() { return false; }
	void handleSessionUpdate(JSONFragment rawUpdate)
	{
		AcpSessionUpdate upd;
		try
			upd = jsonParse!AcpSessionUpdate(rawUpdate.json);
		catch (Exception)
			return;
		if (upd.sessionUpdate == "agent_message_chunk")
		{
			auto item = upd.contentItem();
			if (item.type == "text")
				textBuf ~= item.text;
		}
	}
	Promise!AcpPermissionResult handlePermissionRequest(AcpPermissionRequest) { return resolve(AcpPermissionResult.cancelled); }
	Promise!AcpFsReadTextFileResult handleFsReadTextFile(AcpFsReadTextFileParams) { return reject!AcpFsReadTextFileResult(new Exception("disabled")); }
	Promise!AcpEmptyResult handleFsWriteTextFile(AcpFsWriteTextFileParams) { return reject!AcpEmptyResult(new Exception("disabled")); }
	Promise!AcpTerminalCreateResult handleTerminalCreate(AcpTerminalCreateParams) { return reject!AcpTerminalCreateResult(new Exception("disabled")); }
	Promise!AcpTerminalOutputResult handleTerminalOutput(AcpTerminalIdParams) { return reject!AcpTerminalOutputResult(new Exception("disabled")); }
	Promise!AcpTerminalExitResult handleTerminalWaitForExit(AcpTerminalIdParams) { return reject!AcpTerminalExitResult(new Exception("disabled")); }
	Promise!AcpEmptyResult handleTerminalKill(AcpTerminalIdParams) { return reject!AcpEmptyResult(new Exception("disabled")); }
	Promise!AcpEmptyResult handleTerminalRelease(AcpTerminalIdParams) { return reject!AcpEmptyResult(new Exception("disabled")); }
	void handleStderr(string) {}
	void handleServerExit(int status, Exception startupError)
	{
		if (onDone)
			onDone(status, startupError);
	}
	void beginEnding(EndingCause, string) {}
	void notifyReaped() {}
}

// ---------------------------------------------------------------------------
// AgyAgent — Agent + DriverServedHistoryAgent for Google Antigravity (`agy`).
// ---------------------------------------------------------------------------

final class AgyAgent : DriverServedHistoryAgent, NativeSessionMetadataAgent, UncorrelatedMcpAgent
{
	private ModelSpec[string] modelAliases_;
	private string systemKeyword_ = "SYSTEM";

	void configureSandbox(ref SandboxPaths paths, ref string[string] env)
	{
		import std.process : environment;

		auto origin = SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "agy");
		auto exe = resolveExecutablePath(executableName(env), env);
		foreach (mountPath; executableMountPaths(exe))
			paths.require(mountPath, PathAccess.ro, origin);
		if (cydoBinaryDir.length > 0)
			paths.require(cydoBinaryDir, PathAccess.ro, origin);

		void passthrough(string key)
		{
			if (key in env)
				return;
			auto val = environment.get(key, "");
			if (val.length > 0)
				env[key] = val;
		}

		passthrough("PATH");
		passthrough("ANTIGRAVITY_APP_DATA_DIR");
		passthrough("DBUS_SESSION_BUS_ADDRESS");
		passthrough("XDG_CONFIG_HOME");
		passthrough("XDG_DATA_HOME");
		passthrough("XDG_CACHE_HOME");
	}

	@property string gitName() { return "Antigravity"; }
	@property string gitEmail() { return "antigravity@google.com"; }
	@property AgentDriver driver() { return AgentDriver.agy; }

	@property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(
			AgentDriver.agy,
			"ANTIGRAVITY_APP_DATA_DIR",
			".gemini/antigravity-cli",
			[
				NativeProfileSupportRequirement(
					".config/antigravity",
					PathAccess.rw,
					"Antigravity fallback credential and plugin secret storage",
				),
			],
		);
	}

	string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return effectiveChildEnvValue(sandbox, "AGY_ADC_AUTH").value.length
			? "Antigravity requires Google account sign-in. Remove AGY_ADC_AUTH from this agent's environment."
			: null;
	}

	string executableName(string[string] env)
	{
		auto overrideBin = effectiveEnvValue(env, "CYDO_AGY_BIN");
		return overrideBin.length > 0 ? overrideBin : "agy";
	}

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		return new AgySession(tid, resumeSessionId, launch, config);
	}

	string extractResultText(string line)
	{
		auto head = translatedEventHead(line);
		if (head.type != "turn/result")
			return "";
		auto ev = translatedEventAs!TurnResultEvent(line);
		return ev.result;
	}

	string extractAssistantText(string line)
	{
		auto head = translatedEventHead(line);
		if (head.type == "item/delta" && head.delta_type == "text_delta")
			return translatedEventAs!ItemDeltaEvent(line).content;
		if (head.type == "item/started" && head.item_type == "text")
			return translatedEventAs!ItemStartedEvent(line).text;
		return "";
	}

	void setModelAliases(ModelSpec[string] aliases) { modelAliases_ = aliases; }
	void setSystemKeyword(string keyword) { systemKeyword_ = keyword; }

	ModelSpec resolveModelSpec(string modelClass)
	{
		if (auto aliasSpec = modelClass in modelAliases_)
			return *aliasSpec;
		switch (modelClass)
		{
		case "small":  return ModelSpec(ModelSpecFields("gemini-4-hydrogen", "low"));
		case "medium": return ModelSpec(ModelSpecFields("gemini-4-neon", "medium"));
		case "large":  return ModelSpec(ModelSpecFields("gemini-4-neon", "high"));
		default:       return ModelSpec(ModelSpecFields(modelClass, ""));
		}
	}

	// History is driver-served via `session/load` (`DriverServedHistoryAgent`).
	string historyPath(string, const ref NativeHistoryProfile) { return null; }
	void registerHistoryPath(string, string, const ref NativeHistoryProfile) {}
	string createHistoryForkDestination(string, string, const ref NativeHistoryProfile) { return null; }
	HistoryReplay createHistoryReplay() { return HistoryReplay.init; }
	@property string lastMcpConfigPath() { return null; }

	string rewriteSessionId(string line, string, string) { return line; }
	bool[int] inactiveHistoryLines(string, string = null) { return null; }
	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string, int = 0) { return null; }
	InterruptedToolCallRepair repairInterruptedToolCall(string[], string, string) { return null; }
	bool forkIdMatchesLine(string, int, string) { return false; }
	bool[int] historyLinesDependentOn(string, scope bool delegate(int), string = null) { return null; }
	@property bool supportsJsonlMessageEditing() const { return false; }
	bool historyRecordIdMatchesLine(string, int, string) { return false; }
	bool isForkableLine(string) { return false; }
	bool isTurnResult(string translated) { return translatedEventHead(translated).type == "turn/result"; }
	bool isHistoryPrompt(string) { return false; }
	Nullable!AbsTime workRecordTime(string) { return Nullable!AbsTime.init; }

	@property bool needsBash() { return false; }
	@property bool supportsFileRevert() { return false; }
	@property bool supportsLiveModelChange() { return true; }
	@property const(string)[] effortLevels() { return null; }
	@property bool supportsDeveloperPrompt() { return true; }

	RewindResult rewindFiles(string, string, ProcessLaunch)
	{
		return RewindResult(false, "Antigravity does not support file revert");
	}

	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile)
	{
		import std.file : DirEntry, SpanMode, dirEntries, isFile, timeLastModified;

		auto brainDir = buildPath(profile.root, "brain");
		if (!exists(brainDir) || !isDir(brainDir))
			return null;

		DiscoveredSession[] found;
		foreach (DirEntry entry; dirEntries(brainDir, SpanMode.shallow))
		{
			if (!entry.isDir)
				continue;
			auto sid = baseName(entry.name);
			auto fullLog = buildPath(entry.name, ".system_generated", "logs", "transcript_full.jsonl");
			auto logPath = exists(fullLog) && isFile(fullLog) ? fullLog
				: buildPath(entry.name, ".system_generated", "logs", "transcript.jsonl");
			if (!exists(logPath) || !isFile(logPath))
				continue;
			found ~= DiscoveredSession(sid, timeLastModified(logPath).stdTime, logPath);
		}
		return found;
	}

	string[string] readSessionNames(const ref NativeHistoryProfile) { return null; }

	SessionMeta readSessionMeta(const ref DiscoveredSession session)
	{
		import std.stdio : File;

		@JSONPartial
		static struct TranscriptRow
		{
			@JSONOptional string source;
			@JSONOptional string type;
			@JSONOptional string content;
		}

		SessionMeta meta;
		auto f = File(session.exactHistoryPath, "r");
		int linesRead;
		foreach (line; f.byLine())
		{
			if (++linesRead > 50)
				break;
			auto trimmed = strip(cast(string) line.idup);
			if (trimmed.length == 0)
				continue;
			auto row = jsonParse!TranscriptRow(trimmed);
			if (row.type == "USER_INPUT" && row.source == "USER_EXPLICIT" && row.content.length > 0)
			{
				auto text = extractUserRequestBody(row.content);
				if (isSystemFramed(systemKeyword_, text))
				{
					ParsedSystemFraming framing;
					KnownSystemMessageMatch match;
					if (!tryParseSystemFraming(systemKeyword_, text, framing)
						|| !tryKnownSystemMessageMatch(framing.subject, match)
						|| match.kind != KnownSystemMessageKind.sessionStart)
						continue;
					text = stripTaskSystemPromptWrapper(framing.body);
				}
				if (text.length == 0)
					continue;
				meta.title = truncateTitle(text, 80);
				meta.hasMessages = true;
				break;
			}
		}
		return meta;
	}


	Promise!(SessionMeta[string]) listNativeSessionMetadata(ProcessLaunch launch)
	{
		return async({
			auto exe = launch.executablePath.length > 0 ? launch.executablePath : launch.requestedExecutable;
			auto root = launch.nativeHistoryProfile.root;
			auto cmd = buildAgyAcpCmd(exe, dirName(root), baseName(root), false);
			auto env = launch.sandbox.env.dup;
			if ("BROWSER" !in env)
				env["BROWSER"] = "false";

			AcpStartOptions opts;
			opts.serverLabel = "Antigravity ACP (session list)";
			opts.authMethodId = "oauth-personal";
			opts.initializeParams.protocolVersion = 1;
			opts.initializeParams.clientCapabilities = JSONFragment("{}");
			opts.initializeParams.clientInfo = AcpClientInfo("cydo", "0.1.0");
			auto server = new AcpProcess(SandboxInitLaunch(launch.wrapperPrefix, cmd, launch.bwrapIndex, requireNonInitParent: true),
				env, launch.workDir, "agy-list", opts);
			scope (exit)
			{
				server.shutdown();
				server.whenExited().await;
			}
			try
				server.ready().await;
			catch (AcpAuthenticateFailed e)
				throw agyStartupError(e);

			auto reply = server.sendRequest("session/list", toJson(AcpSessionListParams.init)).await;
			if (reply.isError)
				throw new JsonRpcException(reply.error.get);
			auto result = reply.result.deserializeTo!AcpSessionListResult();
			SessionMeta[string] metadata;
			foreach (ref summary; result.sessions)
				metadata[summary.sessionId] = SessionMeta(summary.title.strip, summary.cwd);
			return metadata;
		});
	}

	Promise!string completeOneShot(string prompt, string modelClass, ProcessLaunch launch, string workspace)
	{
		import core.sys.posix.sys.stat : mkdir;
		import std.conv : octal;
		import std.exception : errnoEnforce;
		import std.file : symlink;
		import std.string : toStringz;
		import std.uuid : randomUUID;

		auto result = new Promise!string;
		auto spec = resolveModelSpec(modelClass);
		auto root = launch.nativeHistoryProfile.root;
		auto directory = buildPath(dirName(root), "cydo-disposable-" ~ randomUUID().toString());
		errnoEnforce(mkdir(directory.toStringz, octal!700) == 0, "Cannot create " ~ directory);
		ResolvedSandbox prefixTemps;
		void release()
		{
			cleanup(prefixTemps);
			rmdirRecurse(directory);
		}
		scope (failure) release();

		enum tokenName = "antigravity-oauth-token";
		auto token = buildPath(root, tokenName);
		if (attrIsFile(existingPathAttributes(token, false)))
			symlink(token, buildPath(directory, tokenName));
		auto sandbox = launch.preProfileSandbox;
		sandbox.paths.require(directory, PathAccess.rw,
			SandboxPathOrigin(SandboxPathOriginKind.launchRequirement,
				"agy", "Antigravity one-shot app-data directory"));
		auto workerLaunch = prepareProcessLaunch(sandbox, launch.nativeHistoryRule, launch.nativeHistoryProfile,
			launch.workDir, launch.requestedExecutable, launch.prefixTempDir);
		prefixTemps.tempFiles = workerLaunch.sandbox.tempFiles[sandbox.tempFiles.length .. $];
		auto env = workerLaunch.sandbox.env.dup;
		env["ANTIGRAVITY_APP_DATA_DIR"] = directory;
		auto prefix = workerLaunch.wrapperPrefix;
		if (workerLaunch.sandbox.useBwrap)
		{
			assert(prefix[$ - 1] == "--");
			prefix = prefix[0 .. $ - 1] ~ ["--setenv", "ANTIGRAVITY_APP_DATA_DIR", directory, "--"];
		}
		else
			prefix ~= "ANTIGRAVITY_APP_DATA_DIR=" ~ directory;
		if ("BROWSER" !in env)
			env["BROWSER"] = "false";

		auto exe = workerLaunch.executablePath.length > 0 ? workerLaunch.executablePath : workerLaunch.requestedExecutable;
		auto cmd = buildAgyAcpCmd(exe, dirName(directory), baseName(directory), false);

		AcpStartOptions opts;
		opts.serverLabel = "Antigravity ACP (one-shot)";
		opts.authMethodId = "oauth-personal";
		opts.initializeParams.protocolVersion = 1;
		opts.initializeParams.clientCapabilities = JSONFragment(
			`{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}`);
		opts.initializeParams.clientInfo = AcpClientInfo("cydo", "0.1.0");

		auto server = new AcpProcess(
			SandboxInitLaunch(prefix, cmd, workerLaunch.bwrapIndex, requireNonInitParent: true),
			env, workerLaunch.workDir, "agy-oneshot", opts, &release);

		auto sink = new AgyOneShotHandler;
		string createdSid;
		bool settled;

		void finishFail(Exception e)
		{
			if (settled)
				return;
			settled = true;
			server.shutdown();
			result.reject(e);
		}

		sink.onDone = (int status, Exception startupError) {
			if (createdSid.length > 0)
				server.unregisterSession(createdSid);
			if (!settled)
				finishFail(startupError !is null ? startupError
					: new Exception(format("agy one-shot ACP exited unexpectedly (%d)", status)));
		};

		server.onReady(() {
			AcpSessionNewParams newParams;
			newParams.cwd = launch.workDir;
			server.sendRequest("session/new", toJson(newParams))
			.then((JsonRpcResponse newResp) {
				if (newResp.isError)
					throw new JsonRpcException(newResp.error.get);
				auto sid = newResp.result.deserializeTo!AcpSessionResult().sessionId;
				if (sid.length == 0)
					throw new Exception("Antigravity ACP session/new returned empty sessionId");
				createdSid = sid;

				server.registerSession(sid, sink);

				Promise!void cfg = resolve();
				if (spec.model.length > 0)
				{
					auto m = spec.model;
					cfg = cfg.then(() => server.sendRequest("session/set_config_option",
						toJson(AcpSetConfigOptionParams(sid, "model", m))).then((JsonRpcResponse) {}));
				}
				if (spec.effort.length > 0)
				{
					auto ef = spec.effort;
					cfg = cfg.then(() => server.sendRequest("session/set_config_option",
						toJson(AcpSetConfigOptionParams(sid, "thought_level", ef))).then((JsonRpcResponse) {}));
				}

				return cfg.then(() => server.sendRequest("session/prompt",
					toJson(AcpSessionPromptParams(sid, [AcpPromptContentBlock("text", prompt)]))))
				.then((JsonRpcResponse promptResp) {
					if (promptResp.isError)
						throw new JsonRpcException(promptResp.error.get);
					if (!settled)
					{
						settled = true;
						server.shutdown();
						result.fulfill(strip(sink.textBuf));
					}
				});
			}).then(() {}, (Exception e) {
				finishFail(e);
			}).ignoreResult();
		}, (Exception e) {
			finishFail(e);
		});

		return result;
	}

	Promise!DriverHistory loadHistory(string sessionId,
		const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
		const(bool[string]) delegate() liveTurnIds,
		DriverHistoryLaunch delegate() obtainLaunch)
	{
		auto result = new Promise!DriverHistory;
		ProcessLaunch launch;
		try
		{
			auto owner = currentOwner();
			auto agyOwner = cast(AgySession) owner;
			enforce(owner is null || agyOwner !is null,
				"An Antigravity history belongs to an Antigravity session");
			if (agyOwner !is null)
			{
				if (agyOwner.resumedHistory !is null)
					return agyOwner.resumedHistory;
				launch = agyOwner.launch;
			}
			else
				launch = obtainLaunch().processLaunch;
		}
		catch (Exception e)
		{
			result.reject(e);
			return result;
		}

		auto exe = launch.executablePath.length > 0 ? launch.executablePath : "agy";
		auto env = launch.sandbox.env.dup;
		if ("BROWSER" !in env)
			env["BROWSER"] = "false";

		auto cmd = buildAgyAcpCmd(exe, dirName(launch.nativeHistoryProfile.root),
			baseName(launch.nativeHistoryProfile.root), true);

		AcpStartOptions opts;
		opts.serverLabel = "Antigravity ACP (history)";
		opts.authMethodId = "oauth-personal";
		opts.initializeParams.protocolVersion = 1;
		opts.initializeParams.clientCapabilities = JSONFragment("{}");
		opts.initializeParams.clientInfo = AcpClientInfo("cydo", "0.1.0");

		auto server = new AcpProcess(
			SandboxInitLaunch(launch.wrapperPrefix, cmd, launch.bwrapIndex, requireNonInitParent: true),
			env, launch.workDir, "agy-history", opts);

		auto sink = new AgyHistoryLoadHandler;
		bool settled;

		void finishOk()
		{
			if (settled)
				return;
			settled = true;
			sink.events ~= sink.translator.flushOpenItems();
			server.unregisterSession(sessionId);
			server.shutdown();
			result.fulfill(DriverHistory(sink.events, 0));
		}

		void finishErr(Exception e)
		{
			if (settled)
				return;
			settled = true;
			server.unregisterSession(sessionId);
			server.shutdown();
			result.reject(e);
		}

		sink.onDone = (int status, Exception startupError) {
			if (!settled)
				finishErr(startupError !is null ? startupError
					: new Exception(format("Antigravity ACP exited during history load (status %d)", status)));
		};

		server.registerSession(sessionId, sink);
		server.onReady({
			AcpSessionLoadParams params;
			params.sessionId = sessionId;
			params.cwd = launch.workDir;
			params.mcpServers = [];
			server.sendRequest("session/load", toJson(params)).then((JsonRpcResponse resp) {
				if (resp.isError)
				{
					finishErr(new JsonRpcException(resp.error.get));
					return;
				}
				finishOk();
			}, (Exception e) {
				finishErr(e);
			}).ignoreResult();
		}, &finishErr);

		return result;
	}
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

/// Extract the inner text of `<USER_REQUEST>...</USER_REQUEST>` when present.
private string extractUserRequestBody(string content)
{
	enum openTag = "<USER_REQUEST>";
	enum closeTag = "</USER_REQUEST>";
	auto start = content.indexOf(openTag);
	if (start < 0)
		return strip(content);
	auto bodyStart = start + openTag.length;
	auto end = content.indexOf(closeTag, bodyStart);
	if (end < 0)
		return strip(content[bodyStart .. $]);
	return strip(content[bodyStart .. end]);
}

@("AgyUpdateTranslator translates live ACP chunks, tool calls, and session info")
unittest
{
	auto tr = new AgyUpdateTranslator(false, "gemini-4-neon", "high");

	// Tool call with single-underscore MCP name
	auto evs1 = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"mcp_cydo_Task","args":{"prompt":"hi"},"status":"in_progress","kind":"other"}`));
	assert(evs1.length == 1);
	auto started = translatedEventAs!ItemStartedEvent(evs1[0].translated);
	assert(started.item_type == "tool_use" && started.name == "Task"
		&& started.tool_server == "cydo" && started.tool_source == "mcp");
	assert(evs1[0].raw.length > 0);

	// Tool call completion
	auto evs2 = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","rawOutput":"done"}`));
	assert(evs2.length == 2);
	auto comp = translatedEventAs!ItemCompletedEvent(evs2[0].translated);
	auto res = translatedEventAs!ItemResultEvent(evs2[1].translated);
	assert(comp.item_id == "call_1" && !comp.is_error);
	assert(res.item_id == "call_1" && res.content.json == `"done"`);

	// Streamed text chunks share one item_id until flushed
	auto evs3 = tr.translate(JSONFragment(
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello "}}`));
	auto evs4 = tr.translate(JSONFragment(
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"world"}}`));
	assert(evs3.length == 2 && evs4.length == 1);
	auto d1 = translatedEventAs!ItemDeltaEvent(evs3[1].translated);
	auto d2 = translatedEventAs!ItemDeltaEvent(evs4[0].translated);
	assert(d1.item_id == d2.item_id && d1.content == "hello " && d2.content == "world");

	auto flushed = tr.flushOpenItems();
	assert(flushed.length == 1);
	assert(translatedEventAs!ItemCompletedEvent(flushed[0].translated).item_id == d1.item_id);

	// Session info update -> session/summary
	auto evs5 = tr.translate(JSONFragment(
		`{"sessionUpdate":"session_info_update","title":"Read hello.txt"}`));
	assert(evs5.length == 1);
	assert(translatedEventAs!SessionSummaryEvent(evs5[0].translated).summary == "Read hello.txt");

	// Usage update is recognized (no unrecognized event)
	assert(tr.translate(JSONFragment(
		`{"sessionUpdate":"usage_update","used":9474,"size":1048576}`)).length == 0);

	// Tool result prefers content text over rawOutput object
	auto evs6 = tr.translate(JSONFragment(
		`{"sessionUpdate":"tool_call_update","toolCallId":"call_2","status":"completed","rawOutput":{"output":"raw","exit_code":0},"content":[{"type":"content","content":{"type":"text","text":"clean text"}}]}`));
	assert(evs6.length == 1);
	auto res6 = translatedEventAs!ItemResultEvent(evs6[0].translated);
	assert(res6.item_id == "call_2" && res6.content.json == `"clean text"` && !res6.is_error);

	// Replay translator uses distinct item IDs from live translator
	auto live = new AgyUpdateTranslator(false);
	auto replay = new AgyUpdateTranslator(true);
	auto liveEv = translatedEventAs!ItemStartedEvent(live.translate(JSONFragment(
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}`))[0].translated);
	auto replayEv = translatedEventAs!ItemStartedEvent(replay.translate(JSONFragment(
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}`))[0].translated);
	assert(liveEv.item_id != replayEv.item_id);
}

@("AgyUpdateTranslator replays session/load user_message_chunk with is_replay")
unittest
{
	auto tr = new AgyUpdateTranslator(replayMode: true);
	auto evs = tr.translate(JSONFragment(
		`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Read hello.txt"}}`));
	assert(evs.length == 1);
	auto started = translatedEventAs!ItemStartedEvent(evs[0].translated);
	assert(started.item_type == "user_message" && started.text == "Read hello.txt" && started.is_replay);
	assert(started.content.length == 1 && started.content[0].type == "text"
		&& started.content[0].text == "Read hello.txt");
}

@("AgyAgent resolves model specs and honors aliases")
unittest
{
	auto agent = new AgyAgent;
	assert(agent.driver == AgentDriver.agy);
	assert(agent.supportsLiveModelChange);
	assert(agent.supportsDeveloperPrompt);
	assert(agent.resolveModelSpec("small").model == "gemini-4-hydrogen");
	assert(agent.resolveModelSpec("large").model == "gemini-4-neon");
	assert(agent.resolveModelSpec("claude-opus-5-5").model == "claude-opus-5-5");

	agent.setModelAliases(["large": ModelSpec(ModelSpecFields("claude-opus-5-5", "high"))]);
	auto spec = agent.resolveModelSpec("large");
	assert(spec.model == "claude-opus-5-5" && spec.effort == "high");
}

@("Antigravity discovers native transcripts and uses the first user request as the title")
unittest
{
	import cydo.foundation.testing : TestDir;
	import std.file : write;

	auto dir = TestDir("agy-import");
	auto logs = buildPath(dir.path, "brain", "session", ".system_generated", "logs");
	mkdirRecurse(logs);
	auto fullLog = buildPath(logs, "transcript_full.jsonl");
	auto shortLog = buildPath(logs, "transcript.jsonl");
	write(shortLog, `{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Legacy title"}` ~ "\n");
	auto profile = NativeHistoryProfile(AgentDriver.agy, dir.path, true);
	auto agent = new AgyAgent;
	auto sessions = agent.enumerateAllSessions(profile);
	assert(sessions.length == 1 && sessions[0].exactHistoryPath == shortLog);
	assert(agent.readSessionMeta(sessions[0]).title == "Legacy title");

	write(fullLog, `{"type":"OTHER"}
{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"[SYSTEM: Session start]"}
{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>\n[SYSTEM: Session start: agentic]\n\n[TASK DESCRIPTION]\nInstructions\n\n[END TASK DESCRIPTION]\n\n[TASK PROMPT]\nFirst prompt\n\n[/SYSTEM]\n</USER_REQUEST>"}
{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Later prompt"}
`);
	sessions = agent.enumerateAllSessions(profile);
	assert(sessions.length == 1 && sessions[0].sessionId == "session"
		&& sessions[0].exactHistoryPath == fullLog);
	auto meta = agent.readSessionMeta(sessions[0]);
	assert(meta.hasMessages && meta.title == "First prompt");
}

@("Antigravity is unavailable only when the effective environment requests ADC")
unittest
{
	import cydo.foundation.testing : ScopedEnv;

	auto hostEnv = ScopedEnv(["AGY_ADC_AUTH": "1"]);
	auto agent = new AgyAgent;
	ResolvedSandbox sandbox;
	enum reason = "Antigravity requires Google account sign-in. Remove AGY_ADC_AUTH from this agent's environment.";
	assert(agent.unavailableReason(sandbox) == reason);
	sandbox.isolate_environment = true;
	assert(agent.unavailableReason(sandbox) is null);
	sandbox.env["AGY_ADC_AUTH"] = "1";
	assert(agent.unavailableReason(sandbox) == reason);
	sandbox.env["AGY_ADC_AUTH"] = "";
	foreach (key; ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS",
		"GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_LOCATION"])
		sandbox.env[key] = "fixture";
	assert(agent.unavailableReason(sandbox) is null);
}
