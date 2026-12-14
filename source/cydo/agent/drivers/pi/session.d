module cydo.agent.drivers.pi.session;

import core.lifetime : move;

import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.vec : Vec;
import ae.utils.promise : Promise, reject, resolve;
import cydo.agent.contract : SessionConfig;
import cydo.agent.drivers.pi.rpc;
import cydo.agent.drivers.pi.image_echo : echoMismatch, EchoMismatch;
import cydo.agent.drivers.pi.translate : translateCompaction, translateMessage, turnResult;
import cydo.agent.drivers.pi.tree : extendsLeaf;
import cydo.agent.process : AgentProcess, ExecFailure, ProcessEnding;
import cydo.agent.session;
import cydo.agent.session_output : SessionOutput;
import cydo.protocol;
import cydo.runtime.launch.types : MemoryKill;
import std.algorithm : any, count, countUntil, filter, find, findSplit, map, startsWith;
import std.array : array, join;
import std.conv : to;
import std.exception : enforce;
import std.file : exists;
import std.path : dirName;
import std.typecons : Nullable;
import std.uuid : randomUUID;

private final class PiMessageRewritten : Exception
{
	enum explanation = "Pi rewrote this message (a /skill: or prompt-template command, or an extension input hook). CyDo can't track rewritten messages yet; see docs/PI.md.";
	string raw;

	this(string raw)
	{
		super(explanation);
		this.raw = raw;
	}
}

private struct PiConnection
{
	void delegate(string) send;
	void delegate() closeInput;
	void delegate() terminate;
	bool delegate() inputClosed;
	bool delegate() exited;
	bool delegate() canKill;
	Nullable!ExecFailure delegate() execFailure;
	bool delegate() kill;
	void delegate(void delegate()) onReaped;
	Nullable!MemoryKill delegate() memoryKill;
	string delegate() pauseUnavailable;
	void delegate(bool) setFrozen;
	void delegate() thawForEnd;
	void delegate(void delegate()) whenLaunchSettled;
	bool delegate() frozen;
	void delegate(void delegate()) onHeldReaped;
	void delegate() signalScopeKill;
}

final class PiSession : AgentSession, AbortedToolCallCorrection, ExtensionDialogSession
{
	private PiConnection connection;
	private void delegate() pauseAvailabilityChanged;
	@property void onPauseAvailabilityChanged(void delegate() callback)
	{
		pauseAvailabilityChanged = callback;
	}
	private SessionOutput output;
	private Promise!void ready;
	private AgentProcess delegate() launchDefaultsProbe;
	private class DefaultsProbe
	{
		AgentProcess process;
		Exception failure;
	}
	private DefaultsProbe defaultsProbe;
	private void delegate() finishOwnerExit, reapedHandler;
	private SessionEnding ending;
	private PiMessageRewritten rewriteFailure;
	private EndMode requestedEnd;
	private string startupError, startupStderr;
	private enum Phase { starting, running, retired }
	private Phase phase;
	private string correction;
	private Promise!void pendingCorrection;
	private Exception correctionError;
	private string leaf;
	private string compactionsThrough;
	private Promise!void historyCheck;
	private final class ManualCompaction
	{
		Promise!void acceptance;
		SessionOutput.Barrier barrier;
		bool started, ended, aborted;
		Exception boundaryFailure;
	}
	private ManualCompaction manualCompaction;
	private enum DialogRelay { open, cancelling, closed }
	private DialogRelay dialogRelay;
	private struct DialogRequest
	{
		string id, raw;
		long deadlineMs;
		bool editor;
	}
	private DialogRequest[] relayed;
	private enum DialogAction { answer, cancel, expire }
	private enum DialogOutcome { answered, dismissed, timedOut, withdrawn }
	private void delegate(AgentDialog) dialogRequested;
	private void delegate(string) dialogSettled;

	@property void onDialogRequested(void delegate(AgentDialog) handler) { dialogRequested = handler; }
	@property void onDialogSettled(void delegate(string) handler) { dialogSettled = handler; }

	void delegate() onIdleChanged;
	private void delegate(string) nativeStarted, nativePersisted, stderrHandler;
	private void delegate(string, string) registerPath;
	private string journalId, unregisteredJournalPath;
	private bool journalRegistrationPending, journalRegistered;
	private void delegate(int) exitHandler;
	private void delegate() abandonedHandler;

	private struct Command
	{
		string type;
		void delegate(Record, Exception) complete;
	}
	private Command[string] pending;
	private ulong serial;

	private final class Submission
	{
		Prompt prompt;
		string correlation, nativeUuid;
		bool accepted, steering, queuePushReported, contextBootstrap, redelivery;
		Promise!AgentSubmissionReceipt receipt;
		SessionOutput.Barrier barrier;
	}
	private Vec!Submission queued, echoes;
	private Submission inFlight;
	private enum AbortState { none, deferred, sent }
	private AbortState abort;
	private bool runActive;
	private bool switchingModel, explicitModel, explicitEffort;
	private string[] reported;
	private enum QueueClear { none, requested, reported }
	private QueueClear clearing;
	private string echoId;
	private string assistantId;
	private bool[string] streamed;
	private struct StreamedTool
	{
		string id, name;
		string[] pendingDeltas;

		bool identified() const { return id.length && name.length; }
	}
	private StreamedTool[int] streamedTools;
	private AgentMessage lastAssistant;
	private bool producedItems;

	this(AgentProcess process, SessionConfig config, string resumeId, string sessionDir, string resumePath,
		string correction, string[] tools, Promise!string delegate() probeVersion,
		void delegate(string, string) registerPath, void delegate() cleanup,
		AgentProcess delegate() launchDefaultsProbe = null)
	{
		this(connectionFor(process), config, resumeId, sessionDir, resumePath,
			correction, tools, probeVersion, registerPath, launchDefaultsProbe);
		bindProcess(process, cleanup);
	}

	private static PiConnection connectionFor(AgentProcess process)
	{
		return PiConnection(&process.sendMessage, &process.closeInput, &process.terminate,
			() => process.inputClosed, () => process.exited, () => process.canKill,
			() => process.execFailure, &process.kill, (callback) { process.onReaped = callback; },
			() => process.memoryKill, &process.pauseUnavailable, &process.setFrozen, &process.thawForEnd, &process.whenLaunchSettled,
			&process.frozen, (callback) { process.onHeldReaped = callback; }, &process.signalScopeKill);
	}

	private void bindProcess(AgentProcess process, void delegate() cleanup)
	{
		process.onStdoutLine = &receive;
		process.onStderrLine = (line) {
			if (phase == Phase.starting)
				startupStderr ~= line ~ "\n";
			if (stderrHandler)
				stderrHandler(line);
		};
		process.onInputClosed = &notifyInputState;
		process.onLineHandlerError = (source, error) => onLineHandlerError(error);
		process.onEnding = (cause, reason) {
			if (phase == Phase.running)
				output.afterHeld(() => beginEnding(cause == ProcessEnding.reaped ? EndingCause.exited : EndingCause.lost, reason));
		};
		process.onExit = (status) => processExited(status, cleanup);
	}

	private void onLineHandlerError(Exception error)
	{
		if (rewriteFailure)
			return;
		if (auto rewrite = cast(PiMessageRewritten) error)
			failUserSetup(rewrite);
		else
			failProtocol(error.msg);
	}

	private void processExited(int status, void delegate() cleanup)
	{
		// Pi may have saved the prompt before exiting without answering the barrier.
		if (journalRegistrationPending && exists(unregisteredJournalPath))
			registerFreshJournal();
		auto cause = phase == Phase.starting ? EndingCause.startupFailed : EndingCause.exited;
		if (phase == Phase.starting)
			startupError = startupStderr.length ? startupStderr : "Pi exited before completing startup";
		phase = Phase.retired;
		closeDialogRelay();
		output.afterHeld(() => beginEnding(cause, startupError));
		auto unanswered = pending;
		pending = null;
		Exception failure = rewriteFailure;
		if (failure is null)
			failure = new Exception(startupError.length ? startupError : "Pi exited before replying");
		foreach (command; unanswered)
			command.complete(Record.init, failure);
		if (manualCompaction !is null)
			finishCompaction(failure);
		void finish()
		{
			cleanup();
			output.afterHeld({
				abandonTools();
				if (exitHandler)
					exitHandler(status);
			});
		}
		if (defaultsProbe is null)
			finish();
		else
			finishOwnerExit = &finish;
	}

	private void notifyReaped()
	{
		if (!canKill && reapedHandler)
			reapedHandler();
	}

	private this(PiConnection connection)
	{
		this.connection = connection;
		connection.onReaped(&notifyReaped);
		output = new SessionOutput;
		output.onQueueSettled = &notifyInputState;
		historyCheck = resolve();
	}

	private this(PiConnection connection, SessionConfig config, string resumeId, string sessionDir, string resumePath,
		string correction, string[] tools, Promise!string delegate() probeVersion,
		void delegate(string, string) registerPath, AgentProcess delegate() launchDefaultsProbe = null)
	{
		this(connection);
		this.correction = correction;
		this.registerPath = registerPath;
		this.launchDefaultsProbe = launchDefaultsProbe;
		explicitModel = config.model.length != 0;
		explicitEffort = config.effort.length != 0;
		auto defaults = launchDefaultsProbe
			&& (resumeId.length ? !explicitModel || !explicitEffort : explicitModel && !explicitEffort)
			? resolveProfileDefault(config.model) : null;
		if (defaults !is null)
			defaults.ignoreResult();
		SessionState profileDefaults;
		void validateResume(SessionState state)
		{
			if (resumeId.length)
			{
				enforce(state.sessionId == resumeId, "Pi resumed an unexpected session ID");
				enforce(state.sessionFile == resumePath, "Pi resumed an unexpected session file: " ~ state.sessionFile);
			}
		}

		ready = selectionRequest!(Phase.starting, SessionState)(GetState()).then((SessionState state) {
			enforce(phase == Phase.starting, "Pi startup was retired");
			enforce(dirName(state.sessionFile) == sessionDir, "Pi reported a session file outside " ~ sessionDir);
			validateResume(state);
			if (resumeId.length)
			{
				enforce(exists(resumePath), "Pi history file not found for " ~ resumeId);
				registerJournal(state.sessionId, state.sessionFile);
			}
			else
			{
				journalId = state.sessionId;
				unregisteredJournalPath = state.sessionFile;
			}
			if (defaults is null)
				return applySelection!(Phase.starting)(config.model, config.effort);
			return defaults.then((SessionState profile) {
				profileDefaults = profile;
				auto model = config.model;
				if (!model.length && modelKey(state.model) != modelKey(profile.model))
					model = modelKey(profile.model);
				auto effort = config.effort;
				if (!effort.length && (model.length || state.thinkingLevel != profile.thinkingLevel))
					effort = profile.thinkingLevel;
				return applySelection!(Phase.starting)(model, effort);
			});
		}).then(() => selectionRequest!(Phase.starting, EntriesReply)(GetEntries()))
			.then((EntriesReply entries) {
				leaf = compactionsThrough = entries.leafId;
				return selectionRequest!(Phase.starting, SessionState)(GetState());
			}).then((SessionState state) {
				validateResume(state);
				if (!resumeId.length)
					enforce(state.sessionId == journalId && state.sessionFile == unregisteredJournalPath,
						"Pi changed its session ID or journal path during startup");
				auto model = state.model;
				enforce(model.id.length > 0
					&& !(model.provider == "unknown" && model.id == "unknown" && model.api == "unknown"),
					"Configure a default model in the Pi profile or set model_aliases");
				if (defaults !is null)
				{
					enforce(explicitModel || modelKey(state.model) == modelKey(profileDefaults.model),
						"Pi did not restore the profile default model");
					enforce(explicitEffort || state.thinkingLevel == profileDefaults.thinkingLevel,
						"Pi did not restore the profile default thinking level");
				}
				enforce(phase == Phase.starting, "Pi startup was retired");
				return probeVersion().then((actual) {
					enforce(phase == Phase.starting, "Pi startup was retired");
					auto model = modelKey(state.model);
					phase = Phase.running;
					notifyIdleChanged(false);
					notifyInputState();
					emit(SessionInitEvent(session_id: state.sessionId, model: model,
						cwd: config.workDir, tools: tools, agent_version: actual, agent: "pi",
						agent_name: config.agentName));
					if (actual != piTestedVersion)
						warn("Untested Pi version", "Pi " ~ actual ~ " differs from the tested version " ~ piTestedVersion);
					reportEffortClamp(state, config.effort);
					if (journalRegistered)
						connection.whenLaunchSettled(pauseAvailabilityChanged);
				});
			});
		ready.then(&closeWhenIdle, (Exception error) {
			if (phase == Phase.starting)
			{
				phase = Phase.retired;
				startupError = error.msg;
				beginEnding(EndingCause.startupFailed, error.msg);
				connection.closeInput();
			}
		}).ignoreResult();
	}

	private void registerJournal(string id, string path)
	{
		registerPath(id, path);
		journalId = id;
		journalRegistered = true;
		if (nativeStarted)
			nativeStarted(id);
		if (nativePersisted)
			nativePersisted(id);
	}

	private void confirmFirstJournal()
	{
		if (!unregisteredJournalPath.length || journalRegistrationPending)
			return;
		journalRegistrationPending = true;
		// Pi publishes user message_end immediately before its synchronous append.
		// It processes get_entries only after the append has returned.
		// A backend crash before the ID is saved can orphan the first journal.
		// Claude has the same first-prompt window.
		writeRpc(GetEntries(since: leaf), (record, failure) {
			// A closed transport leaves the barrier unanswered; processExited handles it.
			if (failure && record.type != RecordType.response)
				return;
			journalRegistrationPending = false;
			if (failure)
				throw failure;
			parseReply!EntriesReply(record);
			enforce(exists(unregisteredJournalPath), "Pi did not create its journal: " ~ unregisteredJournalPath);
			registerFreshJournal();
			connection.whenLaunchSettled(pauseAvailabilityChanged);
		});
	}

	private void registerFreshJournal()
	{
		auto path = unregisteredJournalPath;
		unregisteredJournalPath = null;
		journalRegistrationPending = false;
		registerJournal(journalId, path);
	}

	private static string modelKey(Model model) { return model.provider ~ "/" ~ model.id; }

	private Promise!SessionState resolveProfileDefault(string model)
	{
		assert(defaultsProbe is null, "A Pi profile defaults probe is already pending");
		if (ending.begun)
			return reject!SessionState(new Exception("Pi session is closing"));

		auto result = new Promise!SessionState;
		AgentProcess child;
		try
			child = launchDefaultsProbe();
		catch (Exception error)
			return reject!SessionState(new Exception("Could not launch Pi profile defaults probe: " ~ error.msg));

		auto probe = defaultsProbe = new DefaultsProbe;
		probe.process = child;
		auto wire = new PiSession(connectionFor(child));
		wire.bindProcess(child, {});
		wire.onReaped = &notifyReaped;
		SessionState state;
		wire.onOutput = (event) {
			probe.failure = new Exception("Unexpected Pi profile defaults event: " ~ event.translated);
			child.closeInput();
		};
		wire.onExit = (status) {
			defaultsProbe = null;
			if (probe.failure)
				result.reject(probe.failure);
			else if (status != 0 || !state.model.id.length)
				result.reject(new Exception("Could not read Pi profile defaults: "
					~ wire.startupFailure ~ " (exit " ~ status.to!string ~ ")"));
			else
				result.fulfill(state);
			if (finishOwnerExit)
			{
				auto finish = finishOwnerExit;
				finishOwnerExit = null;
				finish();
			}
		};
		// Select through set_model on a fresh Pi session so its fallback
		// starts at the profile model's thinking level.
		wire.selectModel!(Phase.starting)(model)
			.then(() => wire.selectionRequest!(Phase.starting, SessionState)(GetState()))
			.then((SessionState selected) {
				enforce(selected.model.id.length && selected.model.provider.length && selected.model.api != "unknown",
					"Configure a default model in the Pi profile or set model_aliases");
				state = selected;
				child.closeInput();
			}).except((Exception error) {
				if (!probe.failure)
					probe.failure = new Exception("Could not read Pi profile defaults: " ~ error.msg);
				child.closeInput();
			}).ignoreResult();
		return result;
	}

	private void stopDefaultsProbe()
	{
		if (defaultsProbe is null)
			return;
		auto probe = defaultsProbe;
		probe.failure = new Exception("Pi session is closing");
		probe.process.closeInput();
	}

	private void reportEffortClamp(SessionState state, string requested)
	{
		if (requested.length && state.thinkingLevel != requested)
			warn("Pi applied a different thinking level",
				"Pi applied thinking level " ~ state.thinkingLevel ~ " (requested "
				~ requested ~ ") for " ~ modelKey(state.model));
	}

	private Promise!void applySelection(Phase expected)(string model, string effort)
	{
		return selectModel!expected(model).then(() {
			if (!effort.length)
				return resolve();
			return selectionRequest!(expected, void)(SetThinkingLevel(level: effort));
		});
	}

	private Promise!void selectModel(Phase expected)(string requested)
	{
		if (requested.length == 0)
			return resolve();
		return selectionRequest!(expected, AvailableModels)(GetAvailableModels()).then((AvailableModels available) {
			auto matches = available.models.filter!(model => modelKey(model) == requested).array;
			if (matches.length == 0)
				matches = available.models.filter!(model => model.id == requested).array;
			enforce(matches.length == 1, "Pi model " ~ requested
				~ " is missing or ambiguous. Available models: " ~ available.models.map!modelKey.join(", "));
			return selectionRequest!(expected, Model)(SetModel(provider: matches[0].provider, modelId: matches[0].id))
				.then((Model model) {});
		});
	}

	private void writeRpc(T)(T command, void delegate(Record, Exception) complete)
	{
		if (rewriteFailure)
		{
			complete(Record.init, rewriteFailure);
			return;
		}
		command.id = (++serial).to!string;
		pending[command.id] = Command(cast(string) command.type, complete);
		try
			connection.send(toJson(command));
		catch (Exception error)
		{
			pending.remove(command.id);
			complete(Record.init, error);
		}
	}

	private Promise!Record rpc(T)(T command)
	{
		auto reply = new Promise!Record;
		writeRpc(command, (record, failure) {
			if (failure)
				reply.reject(failure);
			else
				reply.fulfill(record);
		});
		return reply;
	}

	private Promise!Reply selectionRequest(Phase expected, Reply, T)(T command)
	{
		enum retired = expected == Phase.starting ? "Pi startup was retired" : "Pi session is closing";
		if (phase != expected || (expected == Phase.running && ending.begun))
			return reject!Reply(new Exception(retired));
		return rpc(command).then((record) {
			enforce(phase == expected, retired);
			static if (!is(Reply == void))
				return parseReply!Reply(record);
		});
	}

	private auto request(Reply, T)(T command)
	{
		return rpc(command).then((record) => parseReply!Reply(record));
	}

	private Reply parseReply(Reply)(Record record)
	{
		auto reply = jsonParse!Reply(record.data.json);
		if (reply.extras.length)
			unknown("Unknown fields in Pi " ~ record.command ~ " reply", record.data.json.idup);
		static if (is(Reply == SessionState))
			if (reply.model.extras.length)
				unknown("Unknown fields in Pi model descriptor", record.data.json.idup);
		static if (is(Reply == AvailableModels))
			foreach (model; reply.models)
				if (model.extras.length)
					unknown("Unknown fields in Pi model descriptor", record.data.json.idup);
		static if (is(Reply == EntriesReply))
			if (reply.entries.any!entryHasExtras)
				unknown("Unknown fields in Pi history entries", record.data.json.idup);
		return reply;
	}

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		if (ending.begun || inputClosed)
			return reject!AgentSubmissionReceipt(new Exception("Pi session is closing"));
		auto submission = new Submission;
		submission.correlation = correlationId;
		submission.nativeUuid = nativeSubmissionUuid;
		submission.contextBootstrap = isContextBootstrap;
		submission.receipt = new Promise!AgentSubmissionReceipt;
		submission.barrier = new SessionOutput.Barrier;
		string[] text;
		foreach (ref block; content)
			switch (block.type)
			{
			case "text":
				text ~= block.text;
				break;
			case "image":
				submission.prompt.images ~= Image(data: block.data, mimeType: block.media_type);
				break;
			default:
				assert(false, "Unsupported Pi prompt content: " ~ block.type);
			}
		auto message = text.join("\n");
		submission.prompt.message = message.length ? message : "";
		const dispatchNow = inputState == InputState.ready;
		const wasIdle = idle;
		queued ~= submission;
		if (dispatchNow)
			sendNext();
		else
			ready.then(() => output.whenIdle(&sendNext), (Exception error) {}).ignoreResult();
		notifyIdleChanged(wasIdle);
		notifyInputState();
		return submission.receipt;
	}

	private Submission[] retained()
	{
		return echoes[].filter!(s => s.accepted && s.steering).array;
	}

	private bool finishingTurn()
	{
		return ending.begun && ending.cause == EndingCause.requested && requestedEnd == EndMode.finishTurn;
	}

	private void clearRetained(Submission[] submissions)
	{
		const before = reported;
		clearing = QueueClear.requested;
		writeRpc(ClearQueue(), (record, failure) {
			scope (exit) notifyInputState();
			auto clearState = clearing;
			clearing = QueueClear.none;
			if (failure)
			{
				if (canWrite())
					failProtocol("Pi could not clear its steering queue: " ~ failure.msg);
				return;
			}
			auto reply = parseReply!ClearQueueReply(record);
			enforce(clearState == QueueClear.reported && reply.steering == before && !reply.followUp.length,
				"Pi clear_queue reply does not match the queue before clearing");
			assert(echoes[] == submissions);
			echoes = null;
			if (ending.begun && !finishingTurn())
				return;
			foreach (submission; submissions)
			{
				submission.accepted = false;
				submission.steering = false;
				submission.queuePushReported = false;
				submission.redelivery = true;
			}
			queued = Vec!Submission(submissions, queued);
			output.whenIdle(&sendNext);
		});
	}

	private bool promptDispatchBlocked()
	{
		return !canWrite() || manualCompaction !is null || switchingModel || inFlight !is null || abort != AbortState.none || clearing != QueueClear.none
			|| (ending.begun && !finishingTurn());
	}

	private void sendNext()
	{
		scope (exit) notifyInputState();
		// Keep prompts and queue clears out of transitions that can change how a prompt runs.
		if (promptDispatchBlocked)
			return;
		// Redrive retained steers before dispatching another user submission.
		if (!runActive)
		{
			auto submissions = retained();
			if (submissions.length)
			{
				clearRetained(submissions);
				return;
			}
		}
		if (queued.length == 0)
			return;
		auto submission = inFlight = queued.front;
		queued.popFront();
		// Pi reports text pushes and removals separately from echo delivery.
		echoes ~= submission;
		writeRpc(submission.prompt, (record, failure) {
			scope (exit) notifyInputState();
			if (rewriteFailure)
			{
				inFlight = null;
				abort = AbortState.none;
				if (!submission.redelivery)
					submission.receipt.reject(rewriteFailure);
				return;
			}
			enforce(inFlight is submission, "Pi replied to a prompt that is not in flight");
			try
			{
				if (!failure)
					acceptPrompt(submission, parseReply!PromptReply(record));
				else if (record.type == RecordType.response)
					enforce(!submission.queuePushReported, "Pi rejected a prompt after reporting its queue push");
			}
			catch (Exception error)
			{
				rejectPrompt(submission, error);
				inFlight = null;
				abort = AbortState.none;
				throw error;
			}
			if (failure)
				rejectPrompt(submission, failure);
			inFlight = null;
			if (abort == AbortState.deferred)
			{
				if (canWrite())
					sendAbort();
				else
					abort = AbortState.none;
			}
			closeWhenIdle();
			output.whenIdle(&sendNext);
		});
	}

	private void acceptPrompt(Submission submission, PromptReply reply)
	{
		enforce(reply.disposition == "started" || reply.disposition == "queued",
			"Pi handled a normal prompt as an extension command");
		if (reply.disposition == "started")
		{
			enforce(!submission.queuePushReported, "Pi started a prompt after reporting its queue push");
			// --no-extensions leaves only the CyDo bridge. It has no settlement
			// hook that can delay agent_settled past a new started receipt.
			enforce(!runActive, "Pi started a run while one was active");
			enforce(echoId.length == 0 && echoes[$ - 1] is submission,
				"Pi started a prompt while echoing another submission");
			enforce(!echoes[][0 .. $ - 1].any!(s => !s.accepted || !s.steering),
				"Pi started a run with an outstanding non-steering echo");
			// If this prompt was already in flight at settlement, Pi can
			// start it before we clear and redrive the retained steers.
			echoes.popBack();
			echoes = Vec!Submission(submission, echoes);
			runActive = true;
		}
		else
			enforce(submission.queuePushReported, "Pi queued a prompt without reporting its queue push");
		submission.steering = reply.disposition == "queued";
		submission.accepted = true;
		if (!submission.redelivery)
		{
			submission.receipt.fulfill(AgentSubmissionReceipt.appServerAccepted);
			// Order same-read events and endings after the caller commits acceptance.
			output.hold(submission.barrier);
			output.commit(submission.barrier);
		}
	}

	private void rejectPrompt(Submission submission, Exception failure)
	{
		enforce(echoes.length > 0 && echoes[$ - 1] is submission && !submission.accepted,
			"Pi rejected an echoed submission");
		echoes.popBack();
		if (submission.redelivery)
			emit(AgentNoticeEvent(severity: TaskDiagnosticSeverity.error,
				subject: "Pi refused to redeliver a queued message", body: markdownLiteral(failure.msg)), null);
		else
			submission.receipt.reject(failure);
	}

	Promise!void correctAbortedToolCall(string text)
	{
		return ready.then(() {
			enforce(pendingCorrection is null, "A Pi correction is already outstanding");
			auto result = new Promise!void;
			pendingCorrection = result;
			writeRpc(Prompt(message: "/" ~ correction ~ " " ~ text), (record, failure) {
				auto error = correctionError;
				pendingCorrection = null;
				correctionError = null;
				if (failure || error)
					result.reject(error ? error : failure);
				else
				{
					try
						enforce(parseReply!PromptReply(record).disposition == "handled",
							"Pi did not handle the CyDo correction");
					catch (Exception invalid)
					{
						result.reject(invalid);
						return;
					}
					result.fulfill();
				}
			});
			return result;
		});
	}

	private void receive(string raw)
	{
		const wasIdle = idle;
		scope (exit) notifyIdleChanged(wasIdle);
		scope (exit) notifyInputState();
		if (rewriteFailure)
		{
			// Finish outstanding commands as failed without processing reply
			// payloads or tracking events from a run we can no longer follow.
			@JSONPartial static struct ReplyHead
			{
				string type;
				@JSONOptional string id;
				@JSONOptional string command;
			}
			auto reply = jsonParse!ReplyHead(raw);
			if (reply.type == "response")
				if (auto ptr = reply.id in pending)
					if (ptr.type == reply.command)
					{
						auto command = *ptr;
						pending.remove(reply.id);
						command.complete(Record.init, rewriteFailure);
					}
			return;
		}
		auto parsed = classify(raw);
		if (!parsed.known)
		{
			unknown("Unknown Pi RPC record", raw);
			@JSONPartial static struct RecordHead { string type; }
			enforce(jsonParse!RecordHead(raw).type != "response", "Invalid Pi RPC response");
			return;
		}
		auto record = parsed.record;
		if (recordHasExtras(record))
			unknown("Unknown fields in Pi " ~ cast(string) record.type, raw);
		final switch (record.type)
		{
		case RecordType.response:
			auto ptr = record.id in pending;
			enforce(ptr !is null && ptr.type == record.command, "Unmatched Pi RPC reply: " ~ raw);
			auto command = *ptr;
			pending.remove(record.id);
			command.complete(record, record.success ? null : new Exception(record.error));
			closeWhenIdle();
			break;
		case RecordType.agent_start:
			enforce(runActive, "Pi emitted agent_start without a run");
			emit(TurnWorkingEvent(), raw);
			break;
		case RecordType.agent_settled:
			enforce(runActive, "Pi settled without an active run");
			enforce(echoId.length == 0, "Pi settled a run during a user echo");
			enforce(!echoes[].any!(s => s.accepted && !s.steering),
				"Pi settled a run without echoing its prompt");
			runActive = false;
			// A steer after a complete assistant stop can replay as two turns.
			// Live output follows Pi's single settlement for the whole run.
			historyCheck = historyCheck.then(() => request!EntriesReply(GetEntries(since: leaf)))
				.then((batch) {
					enforce(extendsLeaf(leaf, batch), "Pi entries no longer extend the previous leaf");
					leaf = batch.leafId;
				}).except((Exception error) => unknown(error.msg, raw));
			if (producedItems)
				emit(TurnStopEvent(model: lastAssistant.model), raw);
			auto result = turnResult(lastAssistant, record.aborted);
			if (lastAssistant.content)
				result.result = messageBlocks(lastAssistant.content).filter!(block => block.type == "text")
					.map!(block => block.text).join("\n");
			emit(result, raw);
			producedItems = false;
			lastAssistant = AgentMessage.init;
			if (record.aborted)
				output.afterHeld(&abandonTools);
			closeWhenIdle();
			output.whenIdle(&sendNext);
			break;
		case RecordType.message_start:
			enforce(runActive || (record.message.role != "assistant" && record.message.role != "toolResult"),
				"Pi started an assistant or tool result message without a run");
			if (record.message.role == "assistant")
			{
				assistantId = randomUUID().toString();
				streamed = null;
				streamedTools = null;
			}
			else if (record.message.role == "user")
			{
				enforce(runActive, "Pi started a user echo without a run");
				enforce(echoId.length == 0, "Pi started a second user echo");
				matchEcho(record.message, raw);
				echoId = randomUUID().toString();
				auto events = translateMessage(record.message, echoId, raw);
				auto start = jsonParse!ItemStartedEvent(events[0].translated);
				start.correlation_id = echoes[0].correlation;
				start.native_submission_uuid = echoes[0].nativeUuid;
				start.is_steering = echoes[0].steering;
				events[0].translated = toJson(start);
				events[0].isContextBootstrap = echoes[0].contextBootstrap;
				output.publishEcho(echoes[0].barrier, events[0]);
				producedItems = true;
			}
			break;
		case RecordType.message_update:
			enforce(runActive, "Pi updated an assistant message without a run");
			stream(record.assistantMessageEvent, raw);
			break;
		case RecordType.message_end:
			enforce(runActive || (record.message.role != "assistant" && record.message.role != "toolResult"),
				"Pi ended an assistant or tool result message without a run");
			if (record.message.role == "user")
			{
				enforce(echoId.length > 0, "Pi ended a user echo without starting it");
				matchEcho(record.message, raw);
				echoes.popFront();
				echoId = null;
				confirmFirstJournal();
				break;
			}
			if (record.message.role == "assistant")
			{
				foreach (index, ref block; messageBlocks(record.message.content))
					if (block.type == "toolCall")
						if (auto tool = cast(int) index in streamedTools)
							identifyTool(*tool, block, raw);
				lastAssistant = record.message;
			}
			auto events = translateMessage(record.message,
				record.message.role == "assistant" ? assistantId : randomUUID().toString(), raw);
			foreach (event; events)
			{
				@JSONPartial static struct ItemHead { string type; string item_id; }
				auto item = jsonParse!ItemHead(event.translated);
				if (item.type == "item/started" && streamed.remove(item.item_id))
					continue;
				output.publish(event);
				producedItems = true;
			}
			if (record.message.role == "assistant")
				foreach (tool; streamedTools)
					enforce(!tool.identified || tool.id !in streamed,
						"Pi omitted a streamed tool call from message_end: " ~ tool.id);
			break;
		case RecordType.queue_update:
			updateReportedQueue(record.steering, record.followUp, raw);
			break;
		case RecordType.extension_ui_request:
			receiveDialog(parsed.extensionUiRequest, raw);
			break;
		case RecordType.auto_retry_start:
			warn("Pi is retrying", "Attempt " ~ record.attempt.to!string ~ " of "
				~ record.maxAttempts.to!string ~ ": " ~ record.errorMessage, raw);
			break;
		case RecordType.auto_retry_end:
			if (!record.success)
				warn("Pi retries failed", "Attempt " ~ record.attempt.to!string ~ ": " ~ record.finalError, raw);
			break;
		case RecordType.extension_error:
			// Pi reports command exceptions before replying that the command was handled.
			if (pendingCorrection !is null && correctionError is null
				&& record.event == "command" && record.extensionPath == "command:" ~ correction)
				correctionError = new Exception("Pi correction failed: " ~ record.error);
			unknown("Pi extension error: " ~ record.error, raw);
			break;
		case RecordType.compaction_start:
			if (record.reason == "manual")
			{
				auto operation = manualCompaction;
				assert(operation !is null && !operation.started);
				operation.started = true;
				operation.acceptance.fulfill();
				output.commit(operation.barrier);
				emit(TurnWorkingEvent(), raw);
				if (abort == AbortState.deferred)
					sendAbort();
			}
			break;
		case RecordType.compaction_end:
			if (record.reason == "manual")
			{
				assert(manualCompaction !is null && manualCompaction.started && !manualCompaction.ended);
				manualCompaction.ended = true;
				manualCompaction.aborted = record.aborted;
			}
			if (!record.aborted && record.result)
				publishCompaction(record.result, raw, record.reason == "manual" ? manualCompaction : null);
			break;
		case RecordType.agent_end, RecordType.turn_start, RecordType.turn_end,
			RecordType.tool_execution_start, RecordType.tool_execution_update,
			RecordType.tool_execution_end, RecordType.entry_appended,
			RecordType.thinking_level_changed, RecordType.bash_execution_update,
			RecordType.session_info_changed,
			RecordType.summarization_retry_attempt_start, RecordType.summarization_retry_finished,
			RecordType.summarization_retry_scheduled:
			break;
		case RecordType.unknown:
			assert(false);
		}
	}

	@property bool manualCompactionInProgress() const
	{
		return manualCompaction !is null;
	}

	@property bool idle()
	{
		return phase == Phase.running && !ending.begun && canWrite()
			&& !runActive && manualCompaction is null && !switchingModel && inFlight is null
			&& abort == AbortState.none && clearing == QueueClear.none && !queued.length
			&& !echoes[].any!(s => s.accepted && s.steering);
	}

	private void notifyIdleChanged(bool wasIdle)
	{
		if (onIdleChanged && wasIdle != idle)
			onIdleChanged();
	}

	/// Reserve the session through the native reply and journal boundary.
	Promise!void compact(string instructions)
	{
		enforce(idle, "Pi compact requires a live, idle session");
		auto operation = manualCompaction = new ManualCompaction;
		operation.acceptance = new Promise!void;
		operation.barrier = new SessionOutput.Barrier;
		output.hold(operation.barrier);
		notifyIdleChanged(true);
		notifyInputState();
		writeRpc(Compact(customInstructions: instructions.length ? instructions : null), (record, failure) {
			if (!operation.started)
			{
				assert(failure !is null);
				finishCompaction(failure);
				return;
			}
			if (record.type != RecordType.response)
			{
				finishCompaction(failure);
				return;
			}
			// RPC shutdown unsubscribes from events before disposal aborts compaction.
			if (!operation.ended && ending.begun && failure !is null)
			{
				finishCompaction(failure);
				return;
			}
			enforce(operation.ended, "Pi replied before ending manual compaction");
			if (!failure)
				parseReply!CompactionResult(record);
			historyCheck.then(() {
				if (manualCompaction is operation)
					finishCompaction(failure is null ? operation.boundaryFailure : failure);
			}).ignoreResult();
		});
		return operation.acceptance;
	}

	private void finishCompaction(Exception failure)
	{
		scope (exit) notifyInputState();
		auto operation = manualCompaction;
		assert(operation !is null);
		if (operation.started)
		{
			auto assistant = AgentMessage(stopReason: "stop");
			if (operation.aborted)
				assistant.stopReason = "aborted";
			else if (failure)
				assistant = AgentMessage(stopReason: "error", errorMessage: failure.msg);
			emit(turnResult(assistant));
		}
		else
		{
			assert(failure !is null);
			operation.acceptance.reject(failure);
			output.commit(operation.barrier);
			if (abort == AbortState.deferred)
				abort = AbortState.none;
		}
		manualCompaction = null;
		closeWhenIdle();
		output.whenIdle(&sendNext);
		notifyIdleChanged(false);
	}

	private void publishCompaction(JSONFragment payload, string raw, ManualCompaction operation)
	{
		auto result = jsonParse!CompactionResult(payload.json);
		if (result.extras.length)
			unknown("Unknown fields in Pi compaction result", raw);
		// compaction_end omits the journal ID and timestamp. Pi can emit the
		// next user echo before answering the query that supplies them.
		// Settlement checks can see newer entries before their live events are
		// dispatched. Advance this cursor only through a published compaction.
		historyCheck = historyCheck.then(() => request!EntriesReply(GetEntries(since: compactionsThrough)))
			.then((batch) {
				if (rewriteFailure)
					return;
				enforce(extendsLeaf(compactionsThrough, batch), "Pi entries no longer extend the compaction cursor");
				auto matches = batch.entries.find!(entry => entry.type == "compaction"
					&& entry.firstKeptEntryId == result.firstKeptEntryId
					&& entry.tokensBefore == result.tokensBefore && entry.summary == result.summary);
				enforce(matches.length > 0, "Pi completed compaction without a corresponding journal entry");
				auto entry = matches[0];
				compactionsThrough = entry.id;
				output.publish(translateCompaction(entry, raw));
			}).except((Exception error) {
				if (operation !is null)
					operation.boundaryFailure = error;
				unknown(error.msg, raw);
			});
	}

	private void updateReportedQueue(string[] steering, string[] followUp, string raw)
	{
		enum mismatch = "Pi queue snapshot does not follow from CyDo's submissions";
		enforce(!followUp.length, "Pi reported a follow-up queue without a submission");
		if (clearing != QueueClear.none)
		{
			enforce(clearing == QueueClear.requested && !steering.length, mismatch);
			reported = null;
			clearing = QueueClear.reported;
			return;
		}
		if (inFlight !is null && !inFlight.queuePushReported && steering.length == reported.length + 1
			&& steering[0 .. $ - 1] == reported)
		{
			if (steering[$ - 1] != inFlight.prompt.message)
				throw new PiMessageRewritten(raw);
			reported = steering;
			inFlight.queuePushReported = true;
			return;
		}

		enforce(steering.length + 1 == reported.length, mismatch);
		size_t difference;
		while (difference < steering.length && steering[difference] == reported[difference])
			++difference;
		auto removed = reported[difference];
		auto first = cast(size_t) reported.countUntil(removed);
		enforce(steering == reported[0 .. first] ~ reported[first + 1 .. $], mismatch);
		reported = steering;
	}

	private void matchEcho(AgentMessage message, string raw)
	{
		enforce(echoes.length > 0 && echoes[0].accepted, "Pi echoed an unaccepted prompt");
		auto prompt = echoes[0].prompt;
		auto blocks = messageBlocks(message.content);
		auto mismatch = echoMismatch(prompt.message, prompt.images, blocks);
		if (mismatch == EchoMismatch.text)
			throw new PiMessageRewritten(raw);
		enforce(mismatch == EchoMismatch.none, "Pi user echo differs from the submitted prompt");
	}

	private void stream(AssistantEvent event, string raw)
	{
		auto id = assistantId ~ "-" ~ event.contentIndex.to!string;
		switch (event.type)
		{
		case "text_start", "thinking_start":
			streamed[id] = true;
			emit(ItemStartedEvent(item_id: id, item_type: event.type == "text_start" ? "text" : "thinking"), raw);
			producedItems = true;
			break;
		case "text_delta", "thinking_delta":
			emit(ItemDeltaEvent(item_id: id, delta_type: event.type, content: event.delta), raw);
			break;
		case "toolcall_start":
			enforce(event.contentIndex !in streamedTools, "Pi started a second tool stream at the same index");
			auto tool = StreamedTool(event.id, event.toolName);
			streamedTools[event.contentIndex] = tool;
			if (tool.identified)
				startTool(tool, raw);
			break;
		case "toolcall_delta":
			auto tool = event.contentIndex in streamedTools;
			enforce(tool !is null, "Pi sent tool input before starting the tool stream");
			if (tool.identified)
				emit(ItemDeltaEvent(item_id: tool.id, delta_type: "input_json_delta", content: event.delta), raw);
			else if (event.delta.length)
				tool.pendingDeltas ~= event.delta;
			break;
		case "toolcall_end":
			// Pi advertises identity at start and end; argument deltas only carry the index.
			auto tool = event.contentIndex in streamedTools;
			if (tool !is null)
				identifyTool(*tool, event.toolCall, raw);
			break;
		default:
			break;
		}
	}

	private void startTool(const ref StreamedTool tool, string raw)
	{
		streamed[tool.id] = true;
		auto item = ItemStartedEvent(item_id: tool.id, item_type: "tool_use");
		decomposeToolName(tool.name, item.name, item.tool_server, item.tool_source);
		emit(item, raw);
		producedItems = true;
	}

	private void identifyTool(ref StreamedTool tool, const ref MessageContent block, string raw)
	{
		enforce(!tool.id.length || tool.id == block.id, "Pi changed a streamed tool call ID");
		enforce(!tool.name.length || tool.name == block.name, "Pi changed a streamed tool call name");
		if (tool.identified || !block.id.length || !block.name.length)
			return;
		tool.id = block.id;
		tool.name = block.name;
		startTool(tool, raw);
		foreach (delta; tool.pendingDeltas)
			emit(ItemDeltaEvent(item_id: tool.id, delta_type: "input_json_delta", content: delta), raw);
		tool.pendingDeltas = null;
	}

	private void receiveDialog(ExtensionUiRequest request, string raw)
	{
		switch (request.method)
		{
		case "notify":
			auto severity = request.notifyType.length
				? request.notifyType.to!TaskDiagnosticSeverity : TaskDiagnosticSeverity.info;
			emit(AgentNoticeEvent(severity: severity, subject: "Pi extension",
				body: markdownLiteral(request.message)), raw);
			return;
		case "setStatus", "setWidget", "setTitle", "set_editor_text":
			return;
		default:
			break;
		}

		if (phase == Phase.starting)
		{
			warn("Pi extension dialog during startup", "Pi cannot receive dialog responses during startup.", raw);
			return;
		}
		const editor = request.method == "editor";
		AgentDialog dialog;
		if (!editor)
		{
			// Pi only schedules truthy timeouts. Node clamps delays outside its
			// signed 32-bit timer range to 1 ms and truncates fractional delays.
			// JSON.stringify encodes both NaN (untimed) and Infinity (timed)
			// as null. Treat null as untimed so Pi can still receive an answer.
			auto timeout = request.timeout.isNull ? 0 : request.timeout.get;
			auto deadline = timeout == 0 ? 0
				: agentDialogNowMs() + (timeout >= 1 && timeout <= int.max ? cast(int) timeout : 1);
			dialog = AgentDialog(request.id, request.method.to!AgentDialogKind, request.title,
				request.message, request.options, request.placeholder, deadline);
		}
		auto pending = DialogRequest(request.id, raw, dialog.deadlineMs, editor);
		output.afterHeld(() => openDialog(pending, dialog));
	}

	void respondDialog(string id, AgentDialogOutcome outcome)
	{
		auto response = ExtensionUiResponse(id: id);
		final switch (outcome.result)
		{
		case AgentDialogResult.value:
			response.value = Nullable!string(outcome.value);
			break;
		case AgentDialogResult.confirmed, AgentDialogResult.declined:
			response.confirmed = Nullable!bool(outcome.result == AgentDialogResult.confirmed);
			break;
		case AgentDialogResult.cancelled:
			break;
		}
		output.afterHeld(() => settleRelayedDialog(id, outcome.result == AgentDialogResult.cancelled
			? DialogAction.cancel : DialogAction.answer, response));
	}

	void expireDialog(string id)
	{
		output.afterHeld(() => settleRelayedDialog(id, DialogAction.expire));
	}

	void cancelDialogsForEnd()
	{
		latchDialogCancel();
	}

	private void latchDialogCancel()
	{
		if (dialogRelay == DialogRelay.open)
			dialogRelay = DialogRelay.cancelling;
		output.afterHeld(&settleRelayed);
	}

	private void closeDialogRelay()
	{
		if (dialogRelay == DialogRelay.closed)
			return;
		dialogRelay = DialogRelay.closed;
		output.afterHeld(&settleRelayed);
	}

	private void openDialog(DialogRequest request, AgentDialog dialog)
	{
		if (request.editor || dialogRelay != DialogRelay.open)
			return resolveDialog(request, DialogAction.cancel);
		relayed ~= request;
		if (dialogRequested)
			dialogRequested(dialog);
	}

	private void settleRelayedDialog(string id, DialogAction action, ExtensionUiResponse answer = ExtensionUiResponse.init)
	{
		auto index = relayed.countUntil!(entry => entry.id == id);
		if (index < 0)
			return;
		auto request = relayed[index];
		relayed = relayed[0 .. index] ~ relayed[index + 1 .. $];
		resolveDialog(request, action, answer);
		if (dialogSettled)
			dialogSettled(id);
	}

	private void settleRelayed()
	{
		while (relayed.length)
			settleRelayedDialog(relayed[0].id, DialogAction.cancel);
	}

	/// Resolve each request once, using the current relay and deadline.
	/// A write and its matching notice share one output position after
	/// earlier acceptances and before exit. Run only inside an output action.
	private void resolveDialog(DialogRequest request, DialogAction action,
		ExtensionUiResponse answer = ExtensionUiResponse.init)
	{
		auto outcome = action == DialogAction.expire
			|| (request.deadlineMs && agentDialogNowMs() >= request.deadlineMs) ? DialogOutcome.timedOut
			: dialogRelay == DialogRelay.closed || !canWrite() ? DialogOutcome.withdrawn
			: action == DialogAction.answer ? DialogOutcome.answered
			: DialogOutcome.dismissed;
		final switch (outcome)
		{
		case DialogOutcome.answered:
			connection.send(toJson(answer));
			break;
		case DialogOutcome.dismissed:
			connection.send(toJson(ExtensionUiResponse(id: request.id, cancelled: Nullable!bool(true))));
			break;
		case DialogOutcome.timedOut, DialogOutcome.withdrawn:
			break;
		}
		output.publishInAction(TranslatedEvent(toJson(dialogNotice(request, outcome)), request.raw));
	}

	private static AgentNoticeEvent dialogNotice(DialogRequest request, DialogOutcome outcome) pure
	{
		if (request.editor)
		{
			assert(outcome == DialogOutcome.dismissed || outcome == DialogOutcome.withdrawn);
			return AgentNoticeEvent(severity: TaskDiagnosticSeverity.warning, subject: "Pi extension editor unavailable",
				body: outcome == DialogOutcome.dismissed ? "CyDo cancelled the extension editor."
					: "The Pi session closed before CyDo could cancel the extension editor.");
		}
		string body;
		final switch (outcome)
		{
		case DialogOutcome.answered: body = "Answered"; break;
		case DialogOutcome.dismissed: body = "Dismissed"; break;
		case DialogOutcome.timedOut: body = "Timed out"; break;
		case DialogOutcome.withdrawn: body = "Withdrawn"; break;
		}
		return AgentNoticeEvent(severity: TaskDiagnosticSeverity.info, subject: "Pi extension dialog", body: body);
	}

	private void emit(T)(T event, string raw = null)
	{
		if (!rewriteFailure)
			output.publish(TranslatedEvent(toJson(event), raw));
	}
	private void unknown(string message, string raw)
	{
		if (!rewriteFailure)
			output.publish(TranslatedEvent(makeUnrecognizedEvent(message), raw));
	}
	private void warn(string subject, string body, string raw = null)
	{
		emit(AgentNoticeEvent(severity: TaskDiagnosticSeverity.warning, subject: subject,
			body: markdownLiteral(body)), raw);
	}
	private void failUserSetup(PiMessageRewritten failure)
	{
		rewriteFailure = failure;
		output.publish(TranslatedEvent(toJson(TaskDiagnosticEvent(severity: TaskDiagnosticSeverity.error,
			subject: "Pi rewrote a CyDo message", body: failure.msg)), failure.raw));
		if (unregisteredJournalPath.length)
			journalRegistrationPending = true;
		loseSession(failure.msg);
	}

	private void failProtocol(string error)
	{
		unknown(error, null);
		if (phase == Phase.starting)
		{
			startupError = error;
			phase = Phase.retired;
			beginEnding(EndingCause.startupFailed, error);
		}
		else if (phase == Phase.running)
			return loseSession(error);
		connection.closeInput();
	}
	private void loseSession(string reason)
	{
		closeDialogRelay();
		connection.closeInput();
		output.afterHeld(() => beginEnding(EndingCause.lost, reason));
	}
	private void abandonTools()
	{
		if (abandonedHandler)
			abandonedHandler();
	}
	private void beginEnding(EndingCause cause, string reason)
	{
		scope (exit) notifyInputState();
		if (!ending.begin(cause))
			return;
		stopDefaultsProbe();
		auto unsent = move(queued);
		foreach (submission; unsent[])
		{
			if (!submission.redelivery)
				submission.receipt.reject(new Exception("Pi session closed before sending the prompt"));
			else if (finishingTurn())
				queued ~= submission;
		}
		// Browser End and Kill set the internal state immediately, but the
		// runner must observe any acceptance already queued for publication first.
		if (cause == EndingCause.requested)
			output.afterHeld(() => ending.notify(reason));
		else
			ending.notify(reason);
	}
	private bool canWrite()
	{
		return !rewriteFailure && !connection.inputClosed() && !connection.exited();
	}

	private void requestAbort()
	{
		// A prompt cannot be written before startup completes.
		// A Stop during clear_queue has no run to abort. A subsequent Stop
		// can interrupt the redriven run once it starts.
		if (phase != Phase.running || abort != AbortState.none || clearing != QueueClear.none)
			return;
		// Pi installs the compaction abort controller before compaction_start.
		if (inFlight !is null || (manualCompaction !is null && !manualCompaction.started))
			abort = AbortState.deferred;
		else
			sendAbort();
	}

	private void sendAbort()
	{
		scope (exit) notifyInputState();
		assert(inFlight is null && abort != AbortState.sent);
		const wasIdle = idle;
		abort = AbortState.sent;
		notifyIdleChanged(wasIdle);
		writeRpc(Abort(), (record, failure) {
			scope (exit) notifyInputState();
			abort = AbortState.none;
			if (failure)
				warn("Pi could not abort", failure.msg);
			closeWhenIdle();
			output.whenIdle(&sendNext);
		});
	}

	void interrupt()
	{
		output.afterHeld({
			if (!ending.begun && !inputClosed)
			{
				settleRelayed();
				requestAbort();
			}
		});
	}
	void end(EndMode mode)
	{
		connection.thawForEnd();
		auto first = !ending.begun;
		if (first || mode == EndMode.terminate)
			requestedEnd = mode;
		if (mode == EndMode.terminate)
			closeDialogRelay();
		else
			latchDialogCancel();
		beginEnding(EndingCause.requested, "Pi session ending");
		final switch (mode)
		{
		case EndMode.cancelTurn, EndMode.finishTurn:
			output.afterHeld({
				if (mode == EndMode.cancelTurn && first && !inputClosed)
					requestAbort();
				output.whenIdle(&sendNext);
				closeWhenIdle();
			});
			break;
		case EndMode.terminate:
			if (phase == Phase.starting)
				phase = Phase.retired;
			connection.terminate();
			connection.closeInput();
			break;
		}
	}

	private void closeWhenIdle()
	{
		if (!canFinish())
			return;
		auto checked = historyCheck;
		checked.then(() {
			if (checked is historyCheck && canFinish())
				connection.closeInput();
		}).ignoreResult();
	}

	private bool canFinish()
	{
		return phase == Phase.running && ending.begun && ending.cause == EndingCause.requested && !inputClosed()
			&& !runActive && manualCompaction is null && !switchingModel && pending.length == 0
			&& (!finishingTurn() || (clearing == QueueClear.none
				&& !echoes[].any!(s => s.accepted && s.steering) && !queued[].any!(s => s.redelivery)));
	}

	Promise!void setModel(ModelChange change)
	{
		assert(!switchingModel, "A Pi model switch is already pending");
		if (!idle)
			return reject!void(new Exception(betweenTurnsRejection));

		auto model = change.model.get("");
		auto effort = change.effort.get("");
		auto resetEffort = !change.effort.isNull && !effort.length;
		if (!change.model.isNull && !model.length && explicitModel)
			return reject!void(new Exception("Model can't be cleared on a running task. End the task to clear it."));
		if (resetEffort && explicitEffort)
			return reject!void(new Exception("Effort can't be cleared on a running task. End the task to clear it."));
		if (!model.length && !effort.length)
			return resolve();

		switchingModel = true;
		notifyIdleChanged(true);
		notifyInputState();
		void finish()
		{
			switchingModel = false;
			scope (exit) notifyInputState();
			closeWhenIdle();
			output.whenIdle(&sendNext);
			notifyIdleChanged(false);
		}
		string defaultEffort;
		Promise!void prepareSelection()
		{
			if (!model.length || effort.length)
				return resolve();
			if (resetEffort)
				return resolveProfileDefault(model).then((SessionState profile) { effort = profile.thinkingLevel; });
			return selectionRequest!(Phase.running, SessionState)(GetState()).then((SessionState current) {
				effort = current.thinkingLevel;
				if (explicitEffort)
					return resolve();
				return resolveProfileDefault(model).then((SessionState profile) { defaultEffort = profile.thinkingLevel; });
			});
		}
		return prepareSelection()
			.then(() => applySelection!(Phase.running)(model, effort))
			.then(() => selectionRequest!(Phase.running, SessionState)(GetState()))
			.then((SessionState state) {
				if (resetEffort)
					enforce(state.thinkingLevel == effort, "Pi did not apply the profile default thinking level");
				if (model.length)
				{
					explicitModel = true;
					emit(SessionMetadataEvent(model: modelKey(state.model)));
				}
				explicitEffort = explicitEffort || change.effort.get("").length
					|| (defaultEffort.length && state.thinkingLevel != defaultEffort);
				reportEffortClamp(state, effort);
			}).then(&finish, (Exception error) {
				finish();
				throw error;
			});
	}
	void invalidatePendingSubmittedMessages() { assert(false, "Pi history changes are unsupported"); }
	@property bool supportsImages() const { return true; }
	bool kill()
	{
		closeDialogRelay();
		signalScopeKill();
		const probeKilled = defaultsProbe !is null && defaultsProbe.process.kill();
		const ownerKilled = connection.kill();
		if (ownerKilled || probeKilled)
		{
			beginEnding(EndingCause.requested, "killing Pi session");
			return true;
		}
		return false;
	}
	@property string pauseUnavailable() const
	{
		return phase == Phase.running && journalRegistered ? connection.pauseUnavailable() : "Task is starting";
	}

	void signalScopeKill()
	{
		if (connection.signalScopeKill !is null) connection.signalScopeKill();
	}
	void setFrozen(bool frozen) { connection.setFrozen(frozen); }
	@property bool frozen() const { return connection.frozen !is null && connection.frozen(); }
	@property void onHeldReaped(void delegate() callback)
	{
		if (connection.onHeldReaped)
			connection.onHeldReaped(callback);
	}

	@property bool canKill() const { return connection.canKill() || (defaultsProbe !is null && defaultsProbe.process.canKill); }
	mixin ResourceSessionCallbacks;

	@property void onReaped(void delegate() callback) { reapedHandler = callback; }
	@property string killScope() const { return "SIGKILL the Pi session processes"; }
	@property bool alive() { return !connection.exited() || defaultsProbe !is null; }
	private InputStateObserver inputStateObserver_;
	@property InputState inputState()
	{
		if (ending.begun)
			return InputState.busy;
		if (phase == Phase.starting)
			return InputState.starting;
		return promptDispatchBlocked || queued.length || output.hasHeldOutput
			|| (!runActive && echoes[].any!(s => s.accepted && s.steering))
			? InputState.busy : InputState.ready;
	}

	@property void onInputStateChanged(void delegate() callback)
	{
		inputStateObserver_.bind(inputState, callback);
	}

	private void notifyInputState()
	{
		inputStateObserver_.update(inputState);
	}

	@property bool inputClosed() { return connection.inputClosed(); }
	@property bool toolCallsSurviveStdinClose() { return false; }
	@property const(BackgroundWork)[] backgroundWork() { return []; }
	@property string startupFailure() { return startupError; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property void onNativeSessionPersisted(void delegate(string) callback)
	{
		nativePersisted = callback;
		if (journalRegistered && callback)
			callback(journalId);
	}
	@property Nullable!MemoryKill memoryKill() { return connection.memoryKill(); }
	@property Nullable!ExecFailure execFailure() { return connection.execFailure(); }
	@property void onNativeSessionStarted(void delegate(string) callback) { nativeStarted = callback; }
	@property void onOutput(void delegate(TranslatedEvent) callback) { output.sink = callback; }
	@property void onStderr(void delegate(string) callback) { stderrHandler = callback; }
	@property void onExit(void delegate(int) callback) { exitHandler = callback; }
	@property void onEnding(void delegate(EndingCause, string) callback) { ending.handler = callback; }
	@property void onToolCallsAbandoned(void delegate() callback) { abandonedHandler = callback; }
}

version (unittest)
{
	import ae.net.asockets : ConnectionState, DisconnectType, IConnection, LineBufferedAdapter;
	import ae.sys.data : Data;
	import cydo.foundation.testing : drainNextTicks, repositoryTestPath;
	import std.algorithm : canFind;
	import std.exception : assertThrown;

	private final class FakePiStdout : IConnection
	{
		ReadDataHandler read;
		@property ConnectionState state() { return ConnectionState.connected; }
		void send(scope Data[] data, int priority = DEFAULT_PRIORITY) { assert(false); }
		void disconnect(string reason = defaultDisconnectReason, DisconnectType type = DisconnectType.requested) {}
		@property void handleConnect(ConnectHandler value) {}
		@property void handleReadData(ReadDataHandler value) { read = value; }
		@property void handleDisconnect(DisconnectHandler value) {}
		@property void handleBufferFlushed(BufferFlushedHandler value) {}
	}

	package(cydo) final class FakePi
	{
		@JSONPartial static struct Input
		{
			string id, type, message;
		}

		PiSession session;
		string[] writes;
		TranslatedEvent[] events;
		bool closed;
		int closes, terminations, versionProbes;
		bool exited;

		private string journal;
		this(SessionConfig config = SessionConfig.init, string journalPath = null, bool resume = false)
		{
			// Stream fixtures start with a journal. Journal creation tests pass a new path.
			journal = journalPath.length ? journalPath : repositoryTestPath("tests/data/pi/aborted-tool.jsonl");
			resume = resume || !journalPath.length;
			session = new PiSession(PiConnection((line) { writes ~= line; }, { closed = true; ++closes; },
				{ ++terminations; }, () => closed, () => exited, () => !closed,
				() => Nullable!ExecFailure.init, () => true, (void delegate()) {}, () => Nullable!MemoryKill.init,
				() => "Agent scope unavailable", (bool) { assert(0, "Test session has no freezer"); }, () {},
				(void delegate() callback) { if (callback !is null) callback(); }),
				config, resume ? "session" : "", dirName(journal), resume ? journal : "", "cydo-correct-nonce",
				["read", "bash"], () { ++versionProbes; return resolve(piTestedVersion); }, (id, path) {});
			session.onOutput = (event) { events ~= event; };
		}

		Input command() { return jsonParse!Input(writes[$ - 1]); }
		Input[] commands() { return writes.map!(line => jsonParse!Input(line)).array; }

		void reply(string expectedCommand, const(char)[] data = null, string error = null)
		{
			auto cmd = command();
			assert(cmd.type == expectedCommand);
			replyTo(cmd, data, error);
		}

		void replyTo(Input cmd, const(char)[] data = null, string error = null)
		{
			session.receive(replyLine(cmd, data, error));
			drainNextTicks();
		}

		static string replyLine(Input cmd, const(char)[] data, string error = null)
		{
			static struct Reply
			{
				string id;
				string type = "response";
				string command;
				bool success;
				@JSONOptional JSONFragment data;
				@JSONOptional string error;
			}
			assert(error is null || (error.length && data is null));
			auto reply = Reply(id: cmd.id, command: cmd.type, success: error is null, error: error);
			if (data !is null)
				reply.data = JSONFragment(data);
			return toJson(reply);
		}

		void receiveBatch(string[] lines, scope void delegate(size_t) afterLine)
		{
			auto source = new FakePiStdout;
			auto framing = new LineBufferedAdapter(source, "\n");
			size_t index;
			framing.handleReadData = (data) {
				receiveWithLineHandler(this, cast(string) data.toGC(), false);
				afterLine(index++);
			};
			// Feed every frame through the production LF splitter in one read.
			// The caller controls when ae's next ticks run.
			source.read(Data(cast(const(ubyte)[]) (lines.join("\n") ~ "\n")));
			assert(index == lines.length);
		}

		Promise!AgentSubmissionReceipt send(string text)
		{
			auto receipt = session.sendMessage([ContentBlock("text", text)]);
			drainNextTicks();
			return receipt;
		}

		void start(string text)
		{
			send(text).ignoreResult();
			assert(command.type == "prompt" && command.message == text);
			reply("prompt", started);
			event(agentStart);
			echo(text);
		}

		void settle(bool aborted = true)
		{
			if (!aborted)
				event(`{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"stop"}}`);
			event(`{"type":"agent_settled","aborted":` ~ toJson(aborted) ~ "}");
		}

		void verifyHistory()
		{
			reply("get_entries", emptyEntries);
		}

		Promise!AgentSubmissionReceipt submitCapturePrompt(Prompt prompt)
		{
			ContentBlock[] content;
			if (prompt.message.length)
				content ~= ContentBlock("text", prompt.message);
			foreach (image; prompt.images)
				content ~= ContentBlock(type: "image", data: image.data, media_type: image.mimeType);
			auto before = writes.length;
			auto receipt = session.sendMessage(content, "capture-" ~ prompt.id);
			drainNextTicks();
			assert(writes.length == before + 1);
			auto written = jsonParse!Prompt(writes[$ - 1]);
			assert(written.type == CommandType.prompt && written.message == prompt.message && written.message !is null
				&& written.images == prompt.images && written.streamingBehavior == prompt.streamingBehavior);
			return receipt;
		}

		Promise!AgentSubmissionReceipt[] replay(string capture, string[string] redrivenIds = null,
			void delegate(string) beforeLine = null,
			void delegate(string, Promise!AgentSubmissionReceipt) onSubmission = null)
		{
			import cydo.foundation.text.jsonl : jsonlRows;

			@JSONPartial static struct WireType { string type; }
			Input[string] commands;
			Prompt[string] submissions;
			Promise!AgentSubmissionReceipt[] receipts;
			scope (failure)
				foreach (receipt; receipts)
					receipt.ignoreResult();
			size_t checkedWrites = writes.length;
			string[] automaticWrites;
			foreach (line; jsonlRows(capture))
			{
				if (beforeLine)
					beforeLine(line);
				switch (jsonParse!WireType(line).type)
				{
				case "prompt":
					auto prompt = jsonParse!Prompt(line);
					if (auto originalId = prompt.id in redrivenIds)
					{
						assert(automaticWrites.length == 1, line);
						auto written = jsonParse!Prompt(automaticWrites[0]);
						auto original = submissions[*originalId];
						assert(written.message == original.message && written.images == original.images
							&& written.streamingBehavior == prompt.streamingBehavior, line);
						assert(written.message == prompt.message && written.images == prompt.images, line);
						commands[prompt.id] = jsonParse!Input(automaticWrites[0]);
						automaticWrites = null;
					}
					else
					{
						assert(automaticWrites.length == 0, line);
						auto receipt = submitCapturePrompt(prompt);
						receipts ~= receipt;
						if (onSubmission)
							onSubmission(prompt.id, receipt);
						submissions[prompt.id] = prompt;
						commands[prompt.id] = command();
						++checkedWrites;
					}
					break;
				case "abort":
					assert(automaticWrites.length == 0, line);
					auto before = writes.length;
					session.interrupt();
					assert(writes.length == before + 1 && command().type == "abort");
					commands[jsonParse!Abort(line).id] = command();
					++checkedWrites;
					break;
				case "clear_queue":
					assert(automaticWrites.length == 1, line);
					auto cmd = jsonParse!Input(automaticWrites[0]);
					assert(cmd.type == "clear_queue", line);
					commands[jsonParse!ClearQueue(line).id] = cmd;
					automaticWrites = null;
					break;
				case "response":
					assert(automaticWrites.length == 0, line);
					auto reply = classify(line).record;
					auto cmd = commands[reply.id];
					assert(cmd.type == reply.command);
					replyTo(cmd, reply.data ? reply.data.json : null, reply.success ? null : reply.error);
					commands.remove(reply.id);
					break;
				default:
					event(line);
					break;
				}
				while (checkedWrites < writes.length)
				{
					auto write = writes[checkedWrites++];
					auto cmd = jsonParse!Input(write);
					if (cmd.type == "get_entries")
						replyTo(cmd, emptyEntries);
					else
						automaticWrites ~= write;
				}
			}
			assert(commands.length == 0 && automaticWrites.length == 0);
			return receipts;
		}

		string appendCorrectionAndReply(string journal, string parentId)
		{
			import std.file : append;
			import std.json : parseJSON;

			enum prefix = "/cydo-correct-nonce ";
			auto command = this.command();
			assert(command.type == "prompt" && command.message.startsWith(prefix));
			auto row = parseJSON(import("pi/switch-correction.jsonl"));
			row["content"] = command.message[prefix.length .. $];
			row["parentId"] = parentId;
			auto encoded = row.toString();
			append(journal, encoded ~ "\n");
			reply("prompt", `{"disposition":"handled"}`);
			return encoded;
		}

		void exit(int status)
		{
			exited = true;
			session.processExited(status, {});
			drainNextTicks();
		}

		void state(string thinkingLevel = "off", string modelId = "fixture")
		{
			reply("get_state", `{"model":{"provider":"anthropic","id":` ~ toJson(modelId) ~ `},"thinkingLevel":`
				~ toJson(thinkingLevel)
				~ `,"steeringMode":"one-at-a-time","followUpMode":"one-at-a-time",`
				~ `"sessionFile":` ~ toJson(journal) ~ `,"sessionId":"session"}`);
		}

		void finishStartup(string entries = `{"entries":[],"leafId":null}`)
		{
			state();
			reply("get_entries", entries);
			state();
		}

		void event(string raw)
		{
			session.receive(raw);
			drainNextTicks();
		}

		void echo(string text)
		{
			event(userEcho("message_start", text));
			event(userEcho("message_end", text));
		}

		size_t countEvents(string type)
		{
			return events.count!(event => translatedEventHead(event.translated).type == type);
		}

		size_t countUserEchoes()
		{
			return events.count!((event) {
				auto head = translatedEventHead(event.translated);
				return head.type == "item/started" && head.item_type == "user_message";
			});
		}
	}

	private enum started = `{"disposition":"started"}`;
	private enum steered = `{"disposition":"queued"}`;
	private enum handled = `{"disposition":"handled"}`;
	private enum agentStart = `{"type":"agent_start"}`;
	private enum abortedSettlement = `{"type":"agent_settled","aborted":true}`;
	private enum emptyEntries = `{"entries":[],"leafId":null}`;

	private string userEcho(string type, string text)
	{
		auto content = toJson([MessageContent(type: "text", text: text)]);
		return `{"type":` ~ toJson(type) ~ `,"message":{"role":"user","content":` ~ content ~ "}}";
	}

	private void expectPiViolation(FakePi test, string raw, string message)
	{
		import std.exception : collectException;
		auto failure = collectException(test.event(raw));
		assert(failure !is null && failure.msg == message, failure is null ? "Pi accepted the record" : failure.msg);
	}

	@("Pi writes a ready prompt within pending ticks and reports readiness through the reply")
	unittest
	{
		auto test = new FakePi;
		InputState[] changes;
		test.session.onInputStateChanged = () { changes ~= test.session.inputState; };

		assert(test.session.inputState == InputState.starting);
		test.finishStartup();
		assert(test.session.inputState == InputState.ready);
		const before = test.writes.length;
		test.session.sendMessage([ContentBlock("text", "ready prompt")]).ignoreResult();
		assert(test.session.inputState == InputState.busy && changes == [InputState.ready, InputState.busy],
			"Enqueue must publish busy before the write tick");
		drainNextTicks();
		assert(test.writes.length == before + 1);
		assert(test.command.type == "prompt" && test.command.message == "ready prompt");
		assert(test.session.inputState == InputState.busy, "An unanswered prompt blocks readiness");

		test.reply("prompt", started);
		assert(test.session.inputState == InputState.ready, "The active run can take steering");
		test.event(agentStart);
		test.echo("ready prompt");
		assert(changes == [InputState.ready, InputState.busy, InputState.ready]);
		test.session.end(EndMode.finishTurn);
		assert(!test.closed && test.session.inputState == InputState.busy);
		assert(changes == [InputState.ready, InputState.busy, InputState.ready, InputState.busy]);
	}

	@("Pi publishes busy while output is held on an otherwise ready session")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		InputState[] changes;
		test.session.onInputStateChanged = () { changes ~= test.session.inputState; };

		auto barrier = new SessionOutput.Barrier;
		test.session.output.hold(barrier);
		assert(test.session.inputState == InputState.busy);
		test.session.output.commit(barrier);
		drainNextTicks();
		assert(test.session.inputState == InputState.ready);
		assert(changes == [InputState.busy, InputState.ready]);
	}

	@("Pi stays busy from a settled run with a retained steer through clear and redelivery")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("run");
		test.send("retained").ignoreResult();
		test.event(`{"type":"queue_update","steering":["retained"],"followUp":[]}`);
		test.reply("prompt", steered);
		assert(test.session.inputState == InputState.ready);

		bool settled;
		test.session.onOutput = (TranslatedEvent event) {
			if (translatedEventHead(event.translated).type == "turn/result")
			{
				// Pi has settled and the retained steer still needs to be cleared.
				assert(test.session.inputState == InputState.busy);
				settled = true;
			}
		};
		InputState[] changes;
		test.session.onInputStateChanged = () { changes ~= test.session.inputState; };
		test.settle(false);
		assert(settled && test.session.inputState == InputState.busy);
		auto clear = test.commands.find!(cmd => cmd.type == "clear_queue");
		assert(clear.length != 0);
		test.verifyHistory();
		test.event(`{"type":"queue_update","steering":[],"followUp":[]}`);
		test.replyTo(clear[0], `{"steering":["retained"],"followUp":[]}`);
		assert(test.command.type == "prompt" && test.command.message == "retained");
		assert(test.session.inputState == InputState.busy);
		test.reply("prompt", started);
		test.echo("retained");
		assert(test.session.inputState == InputState.ready);
		assert(changes == [InputState.busy, InputState.ready]);
	}

	@("Pi accepts prompt replies and resolves the matching user echoes in FIFO order")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		assert(test.countEvents("session/init") == 1);
		AgentSubmissionReceipt[] accepted;
		auto startupWrites = test.writes.length;
		foreach (text; ["first", "steer one", "steer two"])
			test.session.sendMessage([ContentBlock("text", text)])
				.then((receipt) { accepted ~= receipt; }).ignoreResult();
		drainNextTicks();
		assert(test.writes.length == startupWrites + 1 && test.command.message == "first");
		test.reply("prompt", "{\"disposition\":\"started\"}");
		test.echo("first");
		assert(test.writes.length == startupWrites + 2 && test.command.message == "steer one");
		// In the Pi capture, queue growth precedes the prompt response.
		test.event("{\"type\":\"queue_update\",\"steering\":[\"steer one\"],\"followUp\":[]}");
		test.reply("prompt", "{\"disposition\":\"queued\"}");
		assert(test.writes.length == startupWrites + 3 && test.command.message == "steer two");
		test.event("{\"type\":\"queue_update\",\"steering\":[\"steer one\",\"steer two\"],\"followUp\":[]}");
		test.reply("prompt", "{\"disposition\":\"queued\"}");
		// Queue shrink can precede the dequeued user's message_start.
		test.event("{\"type\":\"queue_update\",\"steering\":[\"steer two\"],\"followUp\":[]}");
		test.echo("steer one");
		test.event(`{"type":"queue_update","steering":[],"followUp":[]}`);
		assertThrown!Exception(test.echo("wrong steer"));
		test.echo("steer two");
		assert(accepted == [AgentSubmissionReceipt.appServerAccepted,
			AgentSubmissionReceipt.appServerAccepted, AgentSubmissionReceipt.appServerAccepted]);
		assert(test.countUserEchoes() == 3);
		assert(test.countEvents("item/completed") == 0);
	}

	private void assertReplay(FakePi test, Promise!AgentSubmissionReceipt[] receipts, string[] ids)
	{
		auto users = replayUsers(test);
		assert(users.map!(item => item.correlation_id).array == ids.map!(id => "capture-" ~ id).array);
		foreach (user; users)
			assert(test.events.count!(e => translatedEventHead(e.translated).type == "item/completed"
				&& translatedEventHead(e.translated).item_id == user.item_id) == 0);

		size_t accepted;
		foreach (receipt; receipts)
			receipt.then((result) {
				assert(result == AgentSubmissionReceipt.appServerAccepted);
				++accepted;
			}).ignoreResult();
		drainNextTicks();
		assert(accepted == ids.length && receipts.length == ids.length);
		assert(test.countEvents("agent/unrecognized") == 0 && !test.closed);
	}

	private ItemStartedEvent[] replayUsers(FakePi test)
	{
		return test.events.filter!(e => translatedEventHead(e.translated).type == "item/started")
			.map!(e => jsonParse!ItemStartedEvent(e.translated))
			.filter!(item => item.item_type == "user_message" && item.correlation_id.length).array;
	}

	private enum convertedCapture = import("pi/rpc-image-converted.ndjson");
	private enum omittedCapture = import("pi/rpc-image-omitted.ndjson");
	private enum mixedCapture = import("pi/rpc-image-mixed.ndjson");
	private enum aliasCapture = import("pi/rpc-image-jpg-alias.ndjson");
	private enum ambiguousCapture = import("pi/rpc-image-ambiguous.ndjson");

	@("Pi accepts captured conversion, omission, resize, MIME alias and text outcomes")
	unittest
	{
		foreach (capture; [convertedCapture, omittedCapture, mixedCapture, aliasCapture, ambiguousCapture,
			import("pi/rpc-image-autoresize-off.ndjson")])
		{
			auto test = new FakePi;
			test.finishStartup();
			assertReplay(test, test.replay(capture), ["1"]);
		}
		foreach (capture; [import("pi/rpc-image-converted-queued.ndjson"),
			import("pi/rpc-image-omitted-queued.ndjson"), import("pi/rpc-text-passthrough.ndjson")])
		{
			auto test = new FakePi;
			test.finishStartup();
			assertReplay(test, test.replay(capture), ["1", "2"]);
		}
	}

	@("Pi sends and reconciles captured image-only prompts and steers")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		assertReplay(test, test.replay(import("pi/rpc-image-only.ndjson")), ["1", "2", "3"]);
	}

	@("Pi reconciles unpadded PNG bytes with Pi's padded echoes for prompts and steers")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		assertReplay(test, test.replay(import("pi/rpc-image-unpadded.ndjson")), ["1", "2", "3"]);
	}

	@("Pi reconciles captured resized-image echoes for started prompts and queued steers")
	unittest
	{
		import std.array : replace;
		import std.string : lineSplitter;

		foreach (disposition, capture; ["started": import("pi/rpc-image-started.ndjson"),
			"queued": import("pi/rpc-image-queued.ndjson")])
		{
			// The earlier captures contain only the image submission and its
			// echo. Recreate the preceding active run for the queued variant.
			foreach (relabel; [false, true])
			{
				auto test = new FakePi;
				test.finishStartup();
				if (disposition == "queued")
					test.start("active prompt");

				auto lines = capture.lineSplitter.array;
				auto submitted = jsonParse!Prompt(lines[0]);
				if (relabel)
					submitted.images[0].mimeType = "image/jpeg";
				auto receipt = test.submitCapturePrompt(submitted);
				if (disposition == "queued")
					test.event(lines[1]);
				test.reply("prompt", `{"disposition":` ~ toJson(disposition) ~ "}");
				if (disposition == "queued")
					test.event(`{"type":"queue_update","steering":[],"followUp":[]}`);

				auto firstEcho = lines[disposition == "queued" ? 2 : 1];
				auto altered = firstEcho.replace("by 2.05", "by 2.04");
				assert(altered != firstEcho);
				expectPiViolation(test, altered, "Pi user echo differs from the submitted prompt");
				foreach (line; lines[disposition == "queued" ? 2 : 1 .. $])
					test.event(line);
				assertReplay(test, [receipt], [submitted.id]);
			}
		}
	}

	private void receiveWithLineHandler(FakePi test, string raw, bool drain = true)
	{
		try
			test.session.receive(raw);
		catch (Exception error)
			test.session.onLineHandlerError(error);
		if (drain)
			drainNextTicks();
	}

	private void assertRewriteDiagnostic(FakePi test, string raw)
	{
		enum body = "Pi rewrote this message (a /skill: or prompt-template command, or an extension input hook). CyDo can't track rewritten messages yet; see docs/PI.md.";
		auto diagnostics = test.events.filter!(event => translatedEventHead(event.translated).type == "cydo/task_diagnostic").array;
		assert(diagnostics.length == 1 && diagnostics[0].raw == raw);
		auto diagnostic = jsonParse!TaskDiagnosticEvent(diagnostics[0].translated);
		assert(diagnostic.severity == TaskDiagnosticSeverity.error && diagnostic.subject == "Pi rewrote a CyDo message"
			&& diagnostic.body == body);
		assert(test.countEvents("agent/unrecognized") == 0 && test.closes == 1);
	}

	@("Pi ends and registers a fresh journal when stock RPC rewrites the opener")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.file : write;
		import std.path : buildPath;
		import std.string : lineSplitter;

		auto scratch = TestDir("pi-rewritten-journal");
		auto lines = import("pi/rpc-rewrite-started.ndjson").lineSplitter.array;
		foreach (id; ["1", "2", "3"])
		{
			auto promptIndex = lines.countUntil!(line => line.startsWith(`{"type":"prompt"`)
				&& jsonParse!Prompt(line).id == id);
			assert(promptIndex >= 0);
			auto run = lines[promptIndex .. $];
			auto echo = run[2 .. $].countUntil!(line => line.startsWith(`{"type":"message_start"`)
				&& classify(line).record.message.role == "user") + 2;
			assert(echo >= 2);

			auto journal = buildPath(scratch.path, id ~ ".jsonl");
			auto test = new FakePi(SessionConfig.init, journal);
			string registered;
			test.session.onNativeSessionPersisted = (sessionId) { registered = sessionId; };
			EndingCause[] endings;
			test.session.onEnding = (cause, reason) { endings ~= cause; };
			test.finishStartup();
			auto receipts = test.replay(run[0 .. echo].join("\n"));
			bool accepted;
			receipts[0].then((result) { accepted = result == AgentSubmissionReceipt.appServerAccepted; }).ignoreResult();
			drainNextTicks();
			assert(accepted);
			auto writes = test.writes.length;
			receiveWithLineHandler(test, run[echo]);
			receiveWithLineHandler(test, run[echo + 1]);
			assertRewriteDiagnostic(test, run[echo]);
			assert(endings == [EndingCause.lost] && test.writes.length == writes && !registered.length);
			write(journal, "first entry");
			test.exit(0);
			assert(registered == "session");
		}
	}

	@("Pi commits same-read opener acceptance before rewrite or protocol loss")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.file : write;
		import std.path : buildPath;
		import std.string : lineSplitter;

		auto scratch = TestDir("pi-batched-rewrite");
		auto lines = import("pi/rpc-rewrite-started.ndjson").lineSplitter.array;
		foreach (id; ["1", "2", "3"])
		foreach (scenario; ["rewrite", "queued", "protocol"])
		{
			auto promptIndex = lines.countUntil!(line => line.startsWith(`{"type":"prompt"`)
				&& jsonParse!Prompt(line).id == id);
			assert(promptIndex >= 0);
			auto run = lines[promptIndex .. $];
			auto echo = run[2 .. $].countUntil!(line => line.startsWith(`{"type":"message_start"`)
				&& classify(line).record.message.role == "user") + 2;
			assert(echo >= 2);

			auto journal = buildPath(scratch.path, id ~ "-" ~ scenario ~ ".jsonl");
			auto test = new FakePi(SessionConfig.init, journal);
			test.finishStartup();
			string registered;
			test.session.onNativeSessionPersisted = (sessionId) { registered = sessionId; };
			string[] order;
			test.session.onEnding = (cause, reason) {
				assert(cause == EndingCause.lost);
				order ~= "ending";
			};
			test.submitCapturePrompt(jsonParse!Prompt(run[0])).then((receipt) {
				assert(receipt == AgentSubmissionReceipt.appServerAccepted);
				order ~= "accepted";
			}).ignoreResult();
			auto command = test.command;
			auto writes = test.writes.length;
			if (scenario != "rewrite")
				test.send("queued but never dispatched").except((Exception error) {
					assert(error.msg == "Pi session closed before sending the prompt");
					order ~= "rejected";
				}).ignoreResult();

			auto batch = [FakePi.replyLine(command, classify(run[1]).record.data.json)] ~ run[2 .. echo];
			if (scenario == "protocol")
				batch ~= abortedSettlement;
			else
				batch ~= run[echo .. echo + 2];
			test.receiveBatch(batch, (index) {
				assert(order.length == 0 && test.writes.length == writes);
				assert(test.countEvents("cydo/task_diagnostic") == 0);
				assert(test.countEvents("agent/unrecognized") == 0);
				if (index == echo - 1)
					assert(test.closes == 1);
			});
			drainNextTicks();
			assert(order == (scenario == "rewrite" ? ["accepted", "ending"] : ["accepted", "ending", "rejected"]));
			assert(test.writes.length == writes);
			if (scenario == "protocol")
				assert(test.countEvents("agent/unrecognized") == 1 && test.countEvents("cydo/task_diagnostic") == 0);
			else
			{
				assertRewriteDiagnostic(test, run[echo]);
				assert(registered is null);
				write(journal, "first entry");
			}
			test.exit(0);
			if (scenario != "protocol")
				assert(registered == "session");
		}
	}

	@("Pi rejects the receipt for a rewritten steering push without reporting it twice")
	unittest
	{
		import std.string : lineSplitter;

		auto lines = import("pi/rpc-rewrite-steer.ndjson").lineSplitter.array;
		auto opener = lines.countUntil!(line => line.startsWith(`{"type":"prompt"`));
		auto push = lines.countUntil!(line => line.startsWith(`{"type":"queue_update"`));
		assert(opener >= 0 && push > opener);
		auto test = new FakePi;
		EndingCause[] endings;
		test.session.onEnding = (cause, reason) { endings ~= cause; };
		test.finishStartup();
		auto receipts = test.replay(lines[opener .. push].join("\n"));
		receipts[0].ignoreResult();
		// The capture places stdin immediately before the reply. In flight, the
		// prompt is already submitted when Pi pushes the rewritten queue.
		auto receipt = test.submitCapturePrompt(jsonParse!Prompt(lines[push + 1]));
		Exception rejected;
		receipt.except((Exception error) { rejected = error; }).ignoreResult();
		receiveWithLineHandler(test, lines[push]);
		assertRewriteDiagnostic(test, lines[push]);
		assert(endings == [EndingCause.lost] && rejected is null);

		auto reply = classify(lines[push + 2]).record;
		assert(reply.command == "prompt" && reply.success);
		receiveWithLineHandler(test, FakePi.replyLine(test.command, reply.data.json));
		auto rewrite = cast(PiMessageRewritten) rejected;
		assert(rewrite !is null && rewrite.raw == lines[push]);
		foreach (line; lines[push + 3 .. $])
			receiveWithLineHandler(test, line);
		assertRewriteDiagnostic(test, lines[push]);
	}

	@("Pi rejects a queued reply already in flight when the opener is rewritten")
	unittest
	{
		import std.string : lineSplitter;

		auto opener = import("pi/rpc-rewrite-started.ndjson").lineSplitter.array;
		auto steering = import("pi/rpc-rewrite-steer.ndjson").lineSplitter.array;
		auto echo = opener.countUntil!(line => line.startsWith(`{"type":"message_start"`)
			&& classify(line).record.message.role == "user");
		auto push = steering.countUntil!(line => line.startsWith(`{"type":"queue_update"`));
		assert(echo > 0 && push > 0);

		foreach (ordering; ["push after echo", "push before echo", "EOF"])
		{
			auto test = new FakePi;
			test.finishStartup();
			auto receipts = test.replay(opener[0 .. echo].join("\n"));
			bool accepted;
			receipts[0].then((result) { accepted = result == AgentSubmissionReceipt.appServerAccepted; }).ignoreResult();
			drainNextTicks();
			assert(accepted);
			auto prompt = jsonParse!Prompt(steering[push + 1]);
			Exception rejected;
			test.submitCapturePrompt(prompt).except((Exception error) { rejected = error; }).ignoreResult();
			auto command = test.command;

			auto snapshot = classify(steering[push]).record;
			snapshot.steering[0] = prompt.message;
			auto queueUpdate = toJson(snapshot);
			if (ordering == "push before echo")
				receiveWithLineHandler(test, queueUpdate);
			receiveWithLineHandler(test, opener[echo]);
			assert(rejected is null);
			auto rewrite = test.session.rewriteFailure;
			assert(rewrite !is null && rewrite.raw == opener[echo]);
			if (ordering == "push after echo")
				receiveWithLineHandler(test, queueUpdate);
			if (ordering != "EOF")
			{
				auto reply = classify(steering[push + 2]).record;
				assert(reply.command == "prompt" && reply.success);
				receiveWithLineHandler(test, FakePi.replyLine(command, reply.data.json));
				assert(rejected is rewrite);
			}
			test.exit(0);
			assert(rejected is rewrite);
			assertRewriteDiagnostic(test, opener[echo]);
		}
	}

	@("Pi keeps image hint mismatches and two-entry removals as protocol failures")
	unittest
	{
		import std.array : replace;
		import std.json : parseJSON;
		import std.string : lineSplitter;

		auto lines = import("pi/rpc-image-queued.ndjson").lineSplitter.array;
		auto prompt = jsonParse!Prompt(lines[0]);
		auto emptyHint = parseJSON(lines[2]);
		emptyHint["message"]["content"].array[0]["text"] = prompt.message ~ "\n\n";
		foreach (altered; [lines[2].replace("by 2.05", "by 2.04"), emptyHint.toString()])
		{
			assert(altered != lines[2]);
			auto image = new FakePi;
			image.finishStartup();
			image.start("active prompt");
			image.submitCapturePrompt(prompt).ignoreResult();
			image.event(lines[1]);
			image.reply("prompt", steered);
			image.event(`{"type":"queue_update","steering":[],"followUp":[]}`);
			receiveWithLineHandler(image, altered);
			assert(image.countEvents("agent/unrecognized") == 1 && image.countEvents("cydo/task_diagnostic") == 0);
		}

		auto queue = new FakePi;
		queue.finishStartup();
		queue.start("run");
		queue.send("A").ignoreResult();
		queue.event(`{"type":"queue_update","steering":["A"],"followUp":[]}`);
		queue.reply("prompt", steered);
		queue.send("B").ignoreResult();
		queue.event(`{"type":"queue_update","steering":["A","B"],"followUp":[]}`);
		queue.reply("prompt", steered);
		enum capturedRemoval = `{"type":"queue_update","steering":["B"],"followUp":[]}`;
		auto twoRemoved = capturedRemoval.replace(`["B"]`, "[]");
		receiveWithLineHandler(queue, twoRemoved);
		assert(queue.countEvents("agent/unrecognized") == 1 && queue.countEvents("cydo/task_diagnostic") == 0);
	}

	@("Pi rejects each noncanonical image outcome without rejecting its unmodified capture")
	unittest
	{
		import std.algorithm : swap;
		import std.array : replace;
		import std.exception : collectException;
		import std.json : JSONValue, parseJSON;
		import std.string : lineSplitter;

		void check(string capture, void delegate(ref JSONValue[]) mutate, bool rewritten = false)
		{
			auto lines = capture.lineSplitter.array;
			bool changed;
			foreach (ref line; lines)
			{
				auto row = parseJSON(line);
				if (row["type"].str != "message_start" || row["message"]["role"].str != "user")
					continue;
				auto content = row["message"]["content"].array;
				auto original = row.toString();
				mutate(content);
				row["message"]["content"] = content;
				line = row.toString();
				assert(line != original);
				changed = true;
				break;
			}
			assert(changed);
			auto test = new FakePi;
			test.finishStartup();
			auto error = collectException(test.replay(lines.join("\n") ~ "\n"));
			assert(error !is null && (rewritten ? cast(PiMessageRewritten) error !is null
				: error.msg == "Pi user echo differs from the submitted prompt"),
				error is null ? "Pi accepted the modified capture" : error.msg);
		}

		enum resizeOmission = "[Image omitted: could not be resized below the inline image size limit.]";
		enum convertOmission = "[Image omitted: could not be converted to a supported inline image format.]";
		check(convertedCapture, (ref JSONValue[] blocks) { blocks[0]["text"] = blocks[0]["text"].str.replace("image/bmp", "image/gif"); });
		check(convertedCapture, (ref JSONValue[] blocks) { blocks[0]["text"] = blocks[0]["text"].str.replace("to image/png", "to image/jpeg"); });
		check(omittedCapture, (ref JSONValue[] blocks) { blocks[0]["text"] = "omit me"; });
		check(omittedCapture, (ref JSONValue[] blocks) { blocks[0]["text"] = blocks[0]["text"].str ~ "\n" ~ resizeOmission; });
		check(omittedCapture, (ref JSONValue[] blocks) { blocks[0]["text"] = blocks[0]["text"].str.replace(resizeOmission, convertOmission); });
		check(mixedCapture, (ref JSONValue[] blocks) { swap(blocks[1], blocks[2]); });
		check(mixedCapture, (ref JSONValue[] blocks) { blocks[0]["text"] = blocks[0]["text"].str.replace("2000x31", "2000x30"); });
		check(mixedCapture, (ref JSONValue[] blocks) { blocks[0]["text"] = blocks[0]["text"].str.replace("4096x64", "4096x65"); });
		check(aliasCapture, (ref JSONValue[] blocks) { blocks[1]["mimeType"] = "image/jpg"; });
		check(aliasCapture, (ref JSONValue[] blocks) { blocks[1]["data"] = "A" ~ blocks[1]["data"].str[1 .. $]; });
		check(mixedCapture, (ref JSONValue[] blocks) { blocks[0]["text"] = blocks[0]["text"].str.replace("\n\n", "\n"); }, true);
		check(ambiguousCapture, (ref JSONValue[] blocks) {
			auto hints = blocks[0]["text"].str.lineSplitter.array;
			swap(hints[2], hints[3]);
			blocks[0]["text"] = hints.join("\n");
		});
		check(convertedCapture, (ref JSONValue[] blocks) {
			blocks[0]["text"] = blocks[0]["text"].str.replace("to image/png", "to image/jpeg");
			blocks[1] = parseJSON(aliasCapture.lineSplitter.front)["images"].array[0];
			blocks[1]["mimeType"] = "image/jpeg";
		});
	}

	// The captures send the fresh prompt after abort. Replay the same records
	// with its write in flight at settlement, the case that still bypasses clear.
	private string captureWithInFlightPrompt(string capture)
	{
		import std.string : lineSplitter;

		auto lines = capture.lineSplitter.array;
		auto abort = cast(size_t) lines.countUntil!(line => line.startsWith(`{"type":"abort"`));
		assert(abort < lines.length);
		auto reply = abort + 1 + cast(size_t) lines[abort + 1 .. $].countUntil!(
			line => line.canFind(`"command":"abort"`));
		assert(reply < lines.length && lines[reply + 1].startsWith(`{"type":"prompt"`));
		return (lines[0 .. abort] ~ lines[reply + 1] ~ lines[abort + 1 .. reply] ~ lines[reply + 2 .. $]).join("\n");
	}

	@("Pi stops and redrives captured queued prompts with their original receipts and images")
	unittest
	{
		foreach (capture; [import("pi/rpc-retained-redrive.ndjson"), import("pi/rpc-retained-redrive-image.ndjson")])
			foreach (finish; [false, true])
			{
				auto test = new FakePi;
				test.finishStartup();
				string[] accepted;
				ContentBlock[] expectedImages;
				auto receipts = test.replay(capture, ["6": "2", "7": "3"], (line) {
					if (line.startsWith(`{"type":"prompt"`))
					{
						auto prompt = jsonParse!Prompt(line);
						switch (prompt.id)
						{
						default:
							break;
						case "2":
							assert(accepted == ["1"]);
							break;
						case "3":
							assert(accepted == ["1", "2"]);
							foreach (image; prompt.images)
								expectedImages ~= ContentBlock(type: "image", data: image.data, media_type: image.mimeType);
							break;
						}
					}
					if (line.startsWith(`{"type":"abort"`))
						assert(accepted == ["1", "2", "3"]);
					if (line.startsWith(`{"type":"clear_queue"`))
						assertInterrupted(test);
					if (line == abortedSettlement && finish)
						test.session.end(EndMode.finishTurn);
					if (line == `{"type":"agent_settled","aborted":false}`)
						assert(!test.closed && test.countEvents("turn/result") == 1);
				}, (id, receipt) {
					receipt.then((result) {
						assert(result == AgentSubmissionReceipt.appServerAccepted);
						accepted ~= id;
					}).ignoreResult();
				});
				foreach (receipt; receipts)
					receipt.ignoreResult();
				assert(accepted == ["1", "2", "3"]);
				auto users = replayUsers(test);
				assert(users.map!(item => item.correlation_id).array == ["capture-1", "capture-2", "capture-3"]);
				assert(users[$ - 1].content.filter!(block => block.type == "image").array == expectedImages);
				foreach (user; users)
					assert(test.events.count!(e => translatedEventHead(e.translated).type == "item/completed"
						&& translatedEventHead(e.translated).item_id == user.item_id) == 0);
				assert(test.countEvents("agent/unrecognized") == 0);
				auto results = test.events.filter!(e => translatedEventHead(e.translated).type == "turn/result")
					.map!(e => jsonParse!TurnResultEvent(e.translated).end_reason).array;
				assert(results == [TurnEndReason.interrupted, TurnEndReason.completed]);
				assert(test.closed == finish && test.closes == (finish ? 1 : 0));
			}
	}

	@("Pi replays duplicate reported text without confusing the fresh and retained echoes")
	unittest
	{
		foreach (capture; [import("pi/rpc-queue-duplicate.ndjson"), import("pi/rpc-queue-duplicate-hinted.ndjson")])
		{
			auto test = new FakePi;
			test.finishStartup();
			assertReplay(test, test.replay(captureWithInFlightPrompt(capture)), ["1", "6", "2", "3", "4"]);
			assert(replayUsers(test).map!(item => item.text.findSplit("\n\n")[0]).array == ["run", "B", "A", "B", "C"]);
		}
	}

	@("Pi replays a new steer push and receipt between a removal and its image echo")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		assertReplay(test, test.replay(import("pi/rpc-queue-image-interleaving.ndjson")), ["1", "2", "3"]);
	}

	@("Pi correlates a retained image echo independently of a later duplicate queue push")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		assertReplay(test, test.replay(captureWithInFlightPrompt(import("pi/rpc-queue-duplicate-race.ndjson"))), ["1", "4", "2", "5"]);
		auto users = replayUsers(test);
		assert(users.map!(item => item.text.findSplit("\n\n")[0]).array == ["run", "B", "B", "B"]);
		assert(users[2].content.length == 2 && users[2].content[1].type == "image");
		assert(users[1].content.length == 1 && users[3].content.length == 1);
	}

	@("Pi rejects queue snapshots outside the reporting-list transitions")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("run");
		test.send("A").ignoreResult();
		expectPiViolation(test, `{"type":"queue_update","steering":["B","C"],"followUp":[]}`,
			"Pi queue snapshot does not follow from CyDo's submissions");
		expectPiViolation(test, `{"type":"queue_update","steering":["A"],"followUp":["B"]}`,
			"Pi reported a follow-up queue without a submission");
		test.event(`{"type":"queue_update","steering":["A"],"followUp":[]}`);
		test.reply("prompt", steered);
		test.send("C").ignoreResult();
		test.event(`{"type":"queue_update","steering":["A","C"],"followUp":[]}`);
		test.reply("prompt", steered);

		foreach (snapshot; [`["C","A"]`, `["A","C"]`, `["B"]`])
			expectPiViolation(test, `{"type":"queue_update","steering":` ~ snapshot ~ `,"followUp":[]}`,
				"Pi queue snapshot does not follow from CyDo's submissions");

		// Reports remove by text independently of which submission is
		// delivered next. Even successive valid removals carry no echo ID.
		test.event(`{"type":"queue_update","steering":["A"],"followUp":[]}`);
		test.event(`{"type":"queue_update","steering":[],"followUp":[]}`);
		test.echo("A");
		test.echo("C");
		assert(test.countUserEchoes() == 3);
	}

	@("Pi requires the queue push to agree with the prompt receipt")
	unittest
	{
		import std.exception : collectException;

		foreach (disposition, expected; [
			"queued": "Pi queued a prompt without reporting its queue push",
			"started": "Pi started a prompt after reporting its queue push",
			"error": "Pi rejected a prompt after reporting its queue push",
		])
		{
			auto test = new FakePi;
			test.finishStartup();
			if (disposition == "queued")
				test.start("run");
			test.send("A").ignoreResult();
			if (disposition != "queued")
				test.event(`{"type":"queue_update","steering":["A"],"followUp":[]}`);
			auto error = disposition == "error"
				? collectException(test.reply("prompt", error: "rejected"))
				: collectException(test.reply("prompt", `{"disposition":` ~ toJson(disposition) ~ "}"));
			assert(error !is null && error.msg == expected, error is null ? "Pi accepted the reply" : error.msg);
		}
	}

	@("Pi treats a queued receipt ahead of its push as a protocol loss")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("opener");
		Exception rejected;
		test.send("steering").except((Exception error) { rejected = error; }).ignoreResult();
		EndingCause[] endings;
		test.session.onEnding = (cause, reason) { endings ~= cause; };
		test.receiveBatch([FakePi.replyLine(test.command, steered)], (index) {
			assert(test.closed && test.countEvents("agent/unrecognized") == 1);
		});
		drainNextTicks();
		assert(rejected !is null && rejected.msg == "Pi queued a prompt without reporting its queue push");
		assert(endings == [EndingCause.lost] && test.countEvents("cydo/task_diagnostic") == 0);
	}

	@("Pi graceful End and Cancel complete startup without registering a journal")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.path : buildPath;

		auto scratch = TestDir("pi-journalless-end");
		foreach (mode; [EndMode.finishTurn, EndMode.cancelTurn])
		{
			auto test = new FakePi(SessionConfig.init, buildPath(scratch.path, "new.jsonl"));
			string nativeId;
			test.session.onNativeSessionPersisted = (id) { assert(false, "No journal was created"); };
			bool initializedWhileOpen;
			test.session.onNativeSessionStarted = (id) { nativeId = id; };
			test.session.onOutput = (event) {
				if (translatedEventHead(event.translated).type == "session/init")
					initializedWhileOpen = !test.closed && !nativeId.length;
				test.events ~= event;
			};
			test.session.end(mode);
			drainNextTicks();
			assert(!test.closed && test.writes.length == 1);
			test.state();
			assert(!test.closed && test.command.type == "get_entries");
			test.verifyHistory();
			assert(!test.closed && test.command.type == "get_state");
			test.state();
			assert(initializedWhileOpen && !nativeId.length && test.countEvents("session/init") == 1);
			assert(test.closed && test.session.startupFailure.length == 0);
			assert(test.commands.map!(c => c.type).array == ["get_state", "get_entries", "get_state"]);
		}
	}

	@("Pi requires the journal after the first echo barrier and reconciles an unanswered barrier on exit")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.exception : collectException;
		import std.file : write;
		import std.path : buildPath;

		auto scratch = TestDir("pi-journal-barrier");
		foreach (scenario; ["missing", "exit-with-journal", "exit-without-journal"])
		{
			auto journal = buildPath(scratch.path, scenario ~ ".jsonl");
			auto test = new FakePi(SessionConfig.init, journal);
			string registered, persisted;
			test.session.onNativeSessionPersisted = (id) { persisted = id; };
			test.session.onNativeSessionStarted = (id) { registered = id; };
			test.finishStartup();
			test.start("first prompt");
			assert(test.command.type == "get_entries" && !registered.length);
			if (scenario == "missing")
			{
				auto error = collectException(test.verifyHistory());
				assert(error !is null && error.msg == "Pi did not create its journal: " ~ journal);
				assert(!registered.length);
			}
			else
			{
				if (scenario == "exit-with-journal")
					write(journal, "first entry");
				test.exit(137);
				assert(registered == (scenario == "exit-with-journal" ? "session" : ""));
				assert(persisted == registered);
			}
		}
	}

	@("Pi startup ignores interrupts and rejects unsent prompts when Ending")
	unittest
	{
		auto test = new FakePi;
		test.session.interrupt();
		assert(test.writes.length == 1 && test.command.type == "get_state");
		test.finishStartup();
		test.start("prompt after startup");
		assert(test.countUserEchoes() == 1);

		auto ending = new FakePi;
		string failure;
		ending.send("unsent").except((Exception error) { failure = error.msg; }).ignoreResult();
		ending.session.end(EndMode.finishTurn);
		drainNextTicks();
		assert(failure == "Pi session closed before sending the prompt");
		ending.finishStartup();
		assert(ending.closed && ending.countEvents("session/init") == 1);
		assert(ending.commands.map!(c => c.type).array == ["get_state", "get_entries", "get_state"]);
	}

	@("Pi startup retirement prevents subsequent writes and preserves the first cause")
	unittest
	{
		auto terminated = new FakePi;
		terminated.session.end(EndMode.terminate);
		assert(terminated.closed && terminated.terminations == 1);
		terminated.state();
		assert(terminated.writes.length == 1);
		terminated.exit(143);
		assert(terminated.session.startupFailure.length == 0);

		auto ambiguous = new FakePi(SessionConfig(model: "fixture"));
		ambiguous.session.end(EndMode.finishTurn);
		ambiguous.state();
		assert(!ambiguous.closed && ambiguous.command.type == "get_available_models");
		ambiguous.reply("get_available_models",
			`{"models":[{"provider":"anthropic","id":"fixture"},{"provider":"other","id":"fixture"}]}`);
		assert(ambiguous.closes == 1 && ambiguous.writes.length == 2);
		assert(ambiguous.session.startupFailure ==
			"Pi model fixture is missing or ambiguous. Available models: anthropic/fixture, other/fixture");

		auto exited = new FakePi;
		exited.session.end(EndMode.finishTurn);
		exited.exit(1);
		assert(exited.writes.length == 1);
		assert(exited.session.startupFailure == "Pi exited before completing startup");
	}

	@("Pi issues a correction waiting on startup before graceful End closes stdin")
	unittest
	{
		auto test = new FakePi;
		bool corrected;
		test.session.correctAbortedToolCall("correction").then(() { corrected = true; }).ignoreResult();
		test.session.end(EndMode.finishTurn);
		test.finishStartup();
		assert(!test.closed && !corrected && test.countEvents("session/init") == 1);
		assert(test.command.type == "prompt" && test.command.message == "/cydo-correct-nonce correction");
		test.reply("prompt", handled);
		assert(test.closed && corrected);
	}

	@("Pi echoes the in-flight fresh prompt first and End redrives the remaining steer")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		auto capture = captureWithInFlightPrompt(import("pi/rpc-retained-fresh-abort.ndjson"));
		capture ~= "\n" ~ [
			`{"type":"clear_queue","id":"7"}`,
			`{"type":"queue_update","steering":[],"followUp":[]}`,
			`{"id":"7","type":"response","command":"clear_queue","success":true,"data":{"steering":["B"],"followUp":[]}}`,
			`{"type":"prompt","message":"B","streamingBehavior":"steer","id":"8"}`,
			`{"id":"8","type":"response","command":"prompt","success":true,"data":{"disposition":"started"}}`,
			agentStart, userEcho("message_start", "B"), userEcho("message_end", "B"),
			`{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"stop"}}`,
			`{"type":"agent_settled","aborted":false}`].join("\n");
		auto receipts = test.replay(capture, ["8": "3"], (line) {
			if (line.canFind(`"command":"abort"`))
			{
				assert(replayUsers(test).map!(item => item.correlation_id).array ==
					["capture-1", "capture-5", "capture-2"]);
				test.session.end(EndMode.finishTurn);
			}
			assert(!test.closed);
		});
		foreach (receipt; receipts)
			receipt.ignoreResult();
		assert(replayUsers(test).map!(item => item.correlation_id).array ==
			["capture-1", "capture-5", "capture-2", "capture-3"]);
		assert(test.closed && test.closes == 1 && test.countEvents("turn/result") == 3);
	}

	@("Pi keeps stdin open until an active finish request settles and verifies history")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("active prompt");
		test.session.end(EndMode.finishTurn);
		drainNextTicks();
		assert(!test.closed);
		test.event(`{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"stop"}}`);
		test.event(`{"type":"agent_settled","aborted":false}`);
		assert(test.command.type == "get_entries" && !test.closed);
		test.reply("get_entries", `{"entries":[],"leafId":null}`);
		assert(test.closed);
	}

	@("Pi reports extras from nested live records and history replies")
	unittest
	{
		auto test = new FakePi;
		test.state();
		test.reply("get_entries", `{"entries":[{"type":"message","id":"a","timestamp":"2026-12-05T00:00:00Z","message":{"role":"user","content":[{"type":"text","text":"old","new_field":true}]}}],"leafId":"a"}`);
		assert(test.countEvents("agent/unrecognized") == 1);
		test.state();
		test.event(`{"type":"agent_end","messages":[{"role":"user","new_field":true}]}`);
		assert(test.countEvents("agent/unrecognized") == 2);
	}

	@("Pi streams tool input against the provider ID and completes the item once")
	unittest
	{
		import std.algorithm.searching : startsWith;
		import std.string : lineSplitter;

		auto test = new FakePi;
		test.finishStartup();
		test.start("read fixture");
		foreach (line; import("pi/rpc-main.ndjson").lineSplitter)
		{
			auto record = classify(line).record;
			if (record.type == RecordType.message_update && record.assistantMessageEvent.type.startsWith("toolcall_"))
				test.event(line);
			if (record.type == RecordType.message_end && record.message.stopReason == "toolUse")
			{
				test.event(line);
				break;
			}
		}

		auto items = test.events.map!(event => translatedEventHead(event.translated))
			.filter!(head => head.item_id == "toolu_mock_00001").map!(head => head.type).array;
		assert(items == ["item/started", "item/delta", "item/completed"]);
	}

	@("Pi preserves interleaved tool deltas until the provider supplies complete identities")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		assertReplay(test, test.replay(import("pi/rpc-tool-late-identity.ndjson")), ["1"]);
		foreach (id, name; ["call_late_name": "read", "call_late_id": "bash"])
		{
			string[] types;
			string arguments;
			foreach (event; test.events)
			{
				auto head = translatedEventHead(event.translated);
				if (head.item_id != id)
					continue;
				types ~= head.type;
				switch (head.type)
				{
				case "item/started":
					assert(jsonParse!ItemStartedEvent(event.translated).name == name);
					break;
				case "item/delta":
					arguments ~= jsonParse!ItemDeltaEvent(event.translated).content;
					break;
				case "item/completed":
					assert(jsonParse!ItemCompletedEvent(event.translated).input.json == arguments);
					break;
				default:
					break;
				}
			}
			assert(types == ["item/started", "item/delta", "item/delta", "item/completed", "item/result"]);
			assert(arguments == (name == "read" ? `{"path":"fixture.txt"}` : `{"command":"true"}`));
		}
	}

	@("Pi publishes a captured automatic compaction live with the same boundary as replay")
	unittest
	{
		import cydo.agent.drivers.pi.translate : createHistoryReplay;
		import cydo.foundation.text.jsonl : jsonlRows;
		import std.json : parseJSON;

		auto test = new FakePi;
		test.finishStartup();
		test.start("trigger context pressure");
		string nativeRow, assistantEnd;
		foreach (line; jsonlRows(import("pi/rpc-auto-compaction.ndjson")))
		{
			auto record = classify(line).record;
			if (record.type == RecordType.message_end && record.message.role == "assistant")
				assistantEnd = line;
			if (record.type == RecordType.compaction_start || record.type == RecordType.compaction_end)
				test.event(line);
			if (record.type != RecordType.response || record.command != "get_entries")
				continue;
			assert(test.countEvents("session/compacted") == 0);
			test.reply("get_entries", record.data.json);
			foreach (entry; parseJSON(record.data.json)["entries"].array)
				if (entry["type"].str == "compaction")
					nativeRow = entry.toString();
		}
		assert(nativeRow.length > 0 && test.countEvents("session/compacted") == 1);
		assert(test.countEvents("turn/result") == 0 && test.countEvents("agent/unrecognized") == 0);
		auto live = test.events[$ - 1];
		auto replay = createHistoryReplay().translateHistoryLine(nativeRow, 2);
		assert(replay.length == 1 && live.translated == replay[0].translated);
		assert(live.ts == replay[0].ts);
		auto boundary = jsonParse!SessionCompactedEvent(live.translated);
		assert(boundary.uuid == parseJSON(nativeRow)["id"].str && boundary.compact_metadata.pre_tokens == 999005);

		test.event(assistantEnd);
		test.event(`{"type":"agent_settled","aborted":false}`);
		auto stop = test.events.find!(event => translatedEventHead(event.translated).type == "turn/stop");
		auto model = classify(assistantEnd).record.message.model;
		assert(model.length > 0 && stop.length > 0 && jsonParse!TurnStopEvent(stop[0].translated).model == model);
		test.verifyHistory();
		assert(test.countEvents("session/compacted") == 1);
	}

	@("Pi sends manual compaction instructions only when supplied")
	unittest
	{
		import std.json : parseJSON;

		foreach (instructions; ["", "Preserve the deployment decisions"])
		{
			auto test = new FakePi;
			test.finishStartup();
			test.session.compact(instructions).ignoreResult();
			auto command = parseJSON(test.writes[$ - 1]);
			assert(command["type"].str == "compact");
			auto focus = "customInstructions" in command;
			if (instructions.length)
				assert(focus !is null && focus.str == instructions);
			else
				assert(focus is null);
			test.exit(137);
		}
	}

	@("Pi holds new prompts until the manual compaction reply and journal boundary")
	unittest
	{
		import cydo.foundation.text.jsonl : jsonlRows;

		// Pi 1.8.0 uses the same successful result and journal shapes for
		// threshold and manual compaction. Manual has no agent turn events.
		const(char)[] result, entries;
		foreach (line; jsonlRows(import("pi/rpc-auto-compaction.ndjson")))
		{
			auto record = classify(line).record;
			if (record.type == RecordType.compaction_end)
				result = record.result.json;
			if (record.type == RecordType.response && record.command == "get_entries")
				entries = record.data.json;
		}
		assert(result.length && entries.length);

		auto test = new FakePi;
		test.finishStartup();
		assert(test.session.idle);
		bool accepted, sent;
		test.session.compact("").then(() { accepted = true; }).ignoreResult();
		auto compact = test.command;
		auto writes = test.writes.length;
		test.send("after compact").then((AgentSubmissionReceipt receipt) {
			assert(receipt == AgentSubmissionReceipt.appServerAccepted);
			sent = true;
		}).ignoreResult();
		assert(!accepted && !test.session.idle && test.writes.length == writes);

		test.event(`{"type":"compaction_start","reason":"manual"}`);
		assert(accepted && test.writes.length == writes);
		test.event((`{"type":"compaction_end","reason":"manual","aborted":false,"willRetry":false,"result":` ~ result ~ "}").idup);
		assert(test.command.type == "get_entries");
		test.replyTo(compact, result);
		assert(test.command.type == "get_entries" && !sent && !test.session.idle);
		assert(test.countEvents("session/compacted") == 0 && test.countEvents("turn/result") == 0);

		test.reply("get_entries", entries);
		assert(test.countEvents("session/compacted") == 1 && test.countEvents("turn/result") == 1);
		assert(translatedEventHead(test.events[$ - 2].translated).type == "session/compacted");
		assert(translatedEventHead(test.events[$ - 1].translated).type == "turn/result");
		assert(test.command.type == "prompt" && test.command.message == "after compact");
		test.reply("prompt", started);
		test.event(agentStart);
		test.echo("after compact");
		assert(sent && test.countUserEchoes() == 1);
	}

	@("Pi reports a journal lookup failure after a successful compact reply")
	unittest
	{
		import cydo.foundation.text.jsonl : jsonlRows;

		const(char)[] result;
		foreach (line; jsonlRows(import("pi/rpc-auto-compaction.ndjson")))
		{
			auto record = classify(line).record;
			if (record.type == RecordType.compaction_end)
				result = record.result.json;
		}
		assert(result.length);

		auto test = new FakePi;
		test.finishStartup();
		bool accepted;
		test.session.compact("").then(() { accepted = true; }).ignoreResult();
		auto compact = test.command;
		test.event(`{"type":"compaction_start","reason":"manual"}`);
		test.event((`{"type":"compaction_end","reason":"manual","aborted":false,"willRetry":false,"result":` ~ result ~ "}").idup);
		assert(test.command.type == "get_entries");
		test.replyTo(compact, result);
		assert(accepted && !test.session.idle && test.countEvents("turn/result") == 0);

		test.reply("get_entries", error: "Journal lookup failed");
		assert(test.countEvents("turn/result") == 1 && test.countEvents("session/compacted") == 0);
		auto terminal = jsonParse!TurnResultEvent(test.events[$ - 1].translated);
		assert(terminal.is_error && terminal.errors == ["Journal lookup failed"]);
		assert(test.session.idle);
	}

	@("Pi releases held prompts when the compact RPC is rejected before start")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		string failure;
		test.session.compact("").except((Exception error) { failure = error.msg; }).ignoreResult();
		test.send("after refusal").ignoreResult();
		test.reply("compact", error: "Compaction refused");
		assert(failure == "Compaction refused");
		assert(test.countEvents("turn/result") == 0 && test.countEvents("session/compacted") == 0);
		assert(test.command.type == "prompt" && test.command.message == "after refusal");
	}

	@("Pi defers an early interrupt until manual compaction is abortable")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.session.compact("").ignoreResult();
		auto compact = test.command;
		test.session.interrupt();
		assert(test.command.id == compact.id);

		test.event(`{"type":"compaction_start","reason":"manual"}`);
		auto abort = test.command;
		assert(abort.type == "abort");
		test.event(`{"type":"compaction_end","reason":"manual","aborted":true,"willRetry":false}`);
		test.replyTo(compact, error: "Compaction cancelled");
		auto result = jsonParse!TurnResultEvent(test.events[$ - 1].translated);
		assert(result.end_reason == TurnEndReason.interrupted && !result.is_error && !result.errors.length);
		assert(result.stop_reason == "aborted");
		assert(!test.session.idle && test.countEvents("session/compacted") == 0);

		test.replyTo(abort);
		assert(test.session.idle);
	}

	@("Pi settles a cancelled compaction reply during termination without a compaction end event")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.session.compact("").ignoreResult();
		auto compact = test.command;
		test.event(`{"type":"compaction_start","reason":"manual"}`);
		test.session.end(EndMode.terminate);
		assert(test.terminations == 1 && test.closed);
		assert(test.countEvents("turn/result") == 0);

		test.replyTo(compact, error: "Compaction cancelled");
		assert(test.countEvents("turn/result") == 1 && test.countEvents("session/compacted") == 0);
		assert(test.countEvents("agent/unrecognized") == 0);
		assert(test.session.manualCompaction is null);
		auto result = jsonParse!TurnResultEvent(test.events[$ - 1].translated);
		assert(result.is_error && result.errors == ["Compaction cancelled"]);

		test.exit(0);
		assert(test.countEvents("turn/result") == 1);
	}

	@("Pi settles pending manual compaction and held input when the process exits")
	unittest
	{
		foreach (startedCompaction; [false, true])
		{
			auto test = new FakePi;
			test.finishStartup();
			bool accepted, compactFailed, promptFailed;
			test.session.compact("").then(() { accepted = true; },
				(Exception error) { compactFailed = true; }).ignoreResult();
			test.send("unsent").except((Exception error) { promptFailed = true; }).ignoreResult();
			if (startedCompaction)
				test.event(`{"type":"compaction_start","reason":"manual"}`);
			auto writes = test.writes.length;
			test.exit(137);
			assert(accepted == startedCompaction && compactFailed == !startedCompaction);
			assert(promptFailed && test.writes.length == writes);
			assert(test.countEvents("turn/result") == (startedCompaction ? 1 : 0));
			assert(test.countEvents("session/compacted") == 0);
		}
	}

	@("Pi emits settlement once and waits for abort before closing stdin")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("active prompt");
		test.event("{\"type\":\"agent_end\",\"messages\":[]}");
		assert(test.countEvents("turn/result") == 0);
		test.session.end(EndMode.cancelTurn);
		assert(test.command.type == "abort" && !test.closed);
		auto abort = test.command;
		test.event("{\"type\":\"agent_settled\",\"aborted\":true}");
		assert(test.countEvents("turn/result") == 1);
		test.reply("get_entries", "{\"entries\":[],\"leafId\":null}");
		assert(!test.closed);
		test.replyTo(abort);
		assert(test.closed && test.countEvents("turn/result") == 1);
		test.session.end(EndMode.terminate);
		assert(test.terminations == 1);
	}

	@("Pi rejects failed and handled normal prompts and accepts handled corrections")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		string failure;
		test.session.sendMessage([ContentBlock("text", "fail")])
			.except((Exception error) { failure = error.msg; }).ignoreResult();
		drainNextTicks();
		test.reply("prompt", error: "rejected by Pi");
		assert(failure == "rejected by Pi");

		bool corrected;
		test.session.correctAbortedToolCall("accepted by CyDo")
			.then(() { corrected = true; }).ignoreResult();
		drainNextTicks();
		assert(test.command.message == "/cydo-correct-nonce accepted by CyDo");
		test.reply("prompt", "{\"disposition\":\"handled\"}");
		assert(corrected);

		corrected = false;
		test.session.correctAbortedToolCall("unexpected disposition")
			.then(() { corrected = true; }, (Exception error) { failure = error.msg; }).ignoreResult();
		drainNextTicks();
		test.reply("prompt", `{"disposition":"started"}`);
		assert(!corrected && failure == "Pi did not handle the CyDo correction");

		test.session.sendMessage([ContentBlock("text", "not a correction")])
			.except((Exception error) { failure = error.msg; }).ignoreResult();
		drainNextTicks();
		assertThrown!Exception(test.reply("prompt", "{\"disposition\":\"handled\"}"));
		drainNextTicks();
		assert(failure == "Pi handled a normal prompt as an extension command");
	}

	@("Pi redrives a steer whose queued receipt follows normal settlement")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("a");
		test.send("b").ignoreResult();
		auto steer = test.command;
		test.event(`{"type":"queue_update","steering":["b"],"followUp":[]}`);
		test.settle(false);
		test.verifyHistory();
		test.replyTo(steer, steered);
		assert(test.command.type == "clear_queue");
		test.event(`{"type":"queue_update","steering":[],"followUp":[]}`);
		test.reply("clear_queue", `{"steering":["b"],"followUp":[]}`);
		assert(test.command.type == "prompt" && test.command.message == "b");
		test.reply("prompt", started);
		test.echo("b");
		assert(test.countUserEchoes() == 2);
	}

	private FakePi stoppedWithRetainedSteers(out FakePi.Input abort,
		void delegate(Promise!AgentSubmissionReceipt) onReceipt = null)
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("run");
		string[] steering;
		foreach (text; ["A", "B"])
		{
			auto receipt = test.send(text);
			if (onReceipt)
				onReceipt(receipt);
			else
				receipt.ignoreResult();
			steering ~= text;
			test.event(`{"type":"queue_update","followUp":[],"steering":` ~ toJson(steering) ~ "}");
			test.reply("prompt", steered);
		}
		test.session.interrupt();
		abort = test.command;
		assert(abort.type == "abort");
		test.settle();
		test.verifyHistory();
		// Leave the abort reply pending so the caller can decide how to end.
		return test;
	}

	private enum queueCleared = `{"type":"queue_update","steering":[],"followUp":[]}`;
	private enum clearedSteers = `{"steering":["A","B"],"followUp":[]}`;

	@("Pi rejects a queue clear report outside a clear RPC")
	unittest
	{
		FakePi.Input abort;
		auto test = stoppedWithRetainedSteers(abort);
		expectPiViolation(test, queueCleared, "Pi queue snapshot does not follow from CyDo's submissions");
	}

	@("Pi rejects clear replies with the wrong steering snapshot or follow-ups")
	unittest
	{
		foreach (payload; [`{"steering":["B","A"],"followUp":[]}`,
			`{"steering":["A","B"],"followUp":["unexpected"]}`])
		{
			FakePi.Input abort;
			auto test = stoppedWithRetainedSteers(abort);
			test.replyTo(abort);
			assert(test.command.type == "clear_queue");
			test.event(queueCleared);
			expectPiViolation(test, FakePi.replyLine(test.command, payload),
				"Pi clear_queue reply does not match the queue before clearing");
		}
	}

	@("Pi reports a rejected redelivery and continues with the next retained steer")
	unittest
	{
		size_t accepted, rejected;
		FakePi.Input abort;
		auto test = stoppedWithRetainedSteers(abort, (receipt) {
			receipt.then((result) {
				assert(result == AgentSubmissionReceipt.appServerAccepted);
				++accepted;
			}, (Exception) { ++rejected; }).ignoreResult();
		});
		assert(accepted == 2 && rejected == 0);
		test.replyTo(abort);
		assert(test.command.type == "clear_queue");
		auto written = test.writes.length;
		test.session.interrupt();
		assert(test.writes.length == written);
		test.event(queueCleared);
		test.reply("clear_queue", clearedSteers);
		assert(test.command.type == "prompt" && test.command.message == "A");
		test.reply("prompt", error: "rejected on retry");
		assert(test.command.type == "prompt" && test.command.message == "B");
		test.reply("prompt", started);
		test.echo("B");
		test.settle(false);
		test.verifyHistory();

		auto notices = test.events.filter!(e => translatedEventHead(e.translated).type == "agent/notice").array;
		assert(notices.length == 1);
		auto notice = jsonParse!AgentNoticeEvent(notices[0].translated);
		assert(notice.severity == TaskDiagnosticSeverity.error
			&& notice.subject == "Pi refused to redeliver a queued message"
			&& notice.body.canFind("rejected on retry"));
		assert(accepted == 2 && rejected == 0 && test.countUserEchoes() == 2);
	}

	@("Pi cancel and terminate suppress redelivery of retained steers")
	unittest
	{
		foreach (mode; [EndMode.cancelTurn, EndMode.terminate])
		{
			FakePi.Input abort;
			auto test = stoppedWithRetainedSteers(abort);
			auto written = test.writes.length;
			test.session.end(mode);
			drainNextTicks();
			assert(test.closed == (mode == EndMode.terminate));
			test.replyTo(abort);
			assert(test.writes.length == written && test.closed && test.closes == 1);
			assert(test.terminations == (mode == EndMode.terminate ? 1 : 0));
			assertInterrupted(test);
		}
	}

	@("Pi advances the prompt queue after a rejected receipt")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		string failure;
		test.send("bad").except((Exception e) { failure = e.msg; }).ignoreResult();
		auto first = test.command;
		auto written = test.writes.length;
		test.send("good").ignoreResult();
		assert(test.writes.length == written);
		test.replyTo(first, error: "rejected");
		assert(test.writes.length == written + 1 && test.command.message == "good");
		assert(failure == "rejected" && test.session.echoes.length == 1);
		test.reply("prompt", started);
		test.echo("good");
	}

	@("Pi rejects responses and lifecycle events that disagree with the active run")
	unittest
	{
		import std.exception : collectException;
		auto test = new FakePi;
		test.finishStartup();
		expectPiViolation(test, agentStart, "Pi emitted agent_start without a run");
		expectPiViolation(test, abortedSettlement, "Pi settled without an active run");
		enum assistantEnd = `{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"stop"}}`;
		expectPiViolation(test, assistantEnd, "Pi ended an assistant or tool result message without a run");
		test.event(`{"type":"message_end","message":{"role":"custom","content":"correction"}}`);
		assert(test.countEvents("agent/unrecognized") == 0);

		test.send("a").ignoreResult();
		test.reply("prompt", started);
		expectPiViolation(test, abortedSettlement, "Pi settled a run without echoing its prompt");
		test.event(agentStart);
		test.event(agentStart);
		assert(test.countEvents("turn/working") == 2);
		expectPiViolation(test, userEcho("message_end", "a"), "Pi ended a user echo without starting it");
		test.event(userEcho("message_start", "a"));
		expectPiViolation(test, abortedSettlement, "Pi settled a run during a user echo");
		test.event(userEcho("message_end", "a"));
		test.send("b").ignoreResult();
		expectPiViolation(test, userEcho("message_start", "b"), "Pi echoed an unaccepted prompt");
		auto error = collectException(test.reply("prompt", started));
		assert(error !is null && error.msg == "Pi started a run while one was active");
		test.settle();
		test.verifyHistory();
		expectPiViolation(test, userEcho("message_start", "a"), "Pi started a user echo without a run");
	}

	private void assertInterrupted(FakePi test)
	{
		auto results = test.events.filter!(e => translatedEventHead(e.translated).type == "turn/result").array;
		assert(results.length == 1);
		assert(jsonParse!TurnResultEvent(results[0].translated).end_reason == TurnEndReason.interrupted);
	}

	@("Pi interrupts an active run and abandons tools before the abort reply")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("a");
		size_t abandoned;
		test.session.onToolCallsAbandoned = { ++abandoned; };
		auto written = test.writes.length;
		test.session.interrupt();
		assert(test.writes.length == written + 1 && test.command.type == "abort");
		auto abort = test.command;
		test.settle();
		assertInterrupted(test);
		assert(abandoned == 1);
		test.verifyHistory();
		test.replyTo(abort);
		assertInterrupted(test);
		assert(abandoned == 1);
	}

	@("Pi accepts a new prompt after an idle interrupt")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.session.interrupt();
		test.reply("abort");
		test.start("next");
		assert(test.countUserEchoes() == 1 && test.countEvents("turn/result") == 0);
	}

	@("Pi defers and coalesces interrupts until the started receipt")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		bool accepted;
		test.send("a").then((AgentSubmissionReceipt) { accepted = true; }).ignoreResult();
		auto written = test.writes.length;
		test.session.interrupt();
		test.session.interrupt();
		assert(test.writes.length == written);
		test.reply("prompt", started);
		assert(test.writes.length == written + 1 && test.commands()[written].type == "abort");
		auto abort = test.command;
		test.session.interrupt();
		assert(test.writes.length == written + 1 && accepted);
		test.event(agentStart);
		test.echo("a");
		test.settle();
		test.verifyHistory();
		test.replyTo(abort);
		assertInterrupted(test);
	}

	@("Pi aborts the earlier run after an outstanding steer is accepted or rejected")
	unittest
	{
		foreach (failure; [null, "steer rejected"])
		{
			auto test = new FakePi;
			test.finishStartup();
			test.start("a");
			test.send("b").ignoreResult();
			auto written = test.writes.length;
			test.session.interrupt();
			assert(test.writes.length == written);
			if (failure is null)
				test.event(`{"type":"queue_update","steering":["b"],"followUp":[]}`);
			test.reply("prompt", failure is null ? steered : null, failure);
			assert(test.writes.length == written + 1 && test.command.type == "abort");
			auto abort = test.command;
			test.send("c").ignoreResult();
			assert(test.writes.length == written + 1);
			test.settle();
			test.verifyHistory();
			assert(test.writes.length == written + 2);
			test.replyTo(abort);
			if (failure is null)
			{
				assert(test.writes.length == written + 3 && test.command.type == "clear_queue");
				test.event(`{"type":"queue_update","steering":[],"followUp":[]}`);
				test.reply("clear_queue", `{"steering":["b"],"followUp":[]}`);
				assert(test.command.type == "prompt" && test.command.message == "b");
				test.reply("prompt", started);
				test.echo("b");
				test.event(`{"type":"queue_update","steering":["c"],"followUp":[]}`);
				test.reply("prompt", steered);
				test.event(`{"type":"queue_update","steering":[],"followUp":[]}`);
			}
			assert(test.command.type == "prompt" && test.command.message == "c");
			if (failure !is null)
				test.reply("prompt", started);
			test.echo("c");
			assert(test.countUserEchoes() == (failure is null ? 3 : 2));
			assertInterrupted(test);
		}
	}

	@("Pi holds new prompts until an abort replies even when the run settles normally")
	unittest
	{
		foreach (failure; [null, "abort failed"])
		{
			auto test = new FakePi;
			test.finishStartup();
			test.start("a");
			assert(test.session.inputState == InputState.ready);
			test.session.interrupt();
			assert(test.session.inputState == InputState.busy);
			auto abort = test.command;
			auto written = test.writes.length;
			test.send("b").ignoreResult();
			assert(test.writes.length == written);
			test.settle(false);
			test.verifyHistory();
			assert(test.writes.length == written + 1);
			auto result = test.events.filter!(e => translatedEventHead(e.translated).type == "turn/result").array;
			assert(result.length == 1 && jsonParse!TurnResultEvent(result[0].translated).end_reason == TurnEndReason.completed);
			test.replyTo(abort, error: failure);
			assert(test.writes.length == written + 2 && test.command.message == "b");
			auto notices = test.events.filter!(e => translatedEventHead(e.translated).type == "agent/notice").array;
			assert(notices.length == (failure is null ? 0 : 1));
			if (failure)
				assert(jsonParse!AgentNoticeEvent(notices[0].translated).subject == "Pi could not abort");
			test.reply("prompt", started);
			test.echo("b");
			assert(test.session.inputState == InputState.ready);
			assert(test.countEvents("turn/result") == 1);
		}
	}

	@("Pi finish waits for outstanding prompts, history and correction RPCs")
	unittest
	{
		auto idle = new FakePi;
		idle.finishStartup();
		idle.session.end(EndMode.finishTurn);
		drainNextTicks();
		assert(idle.closed);

		auto prompt = new FakePi;
		prompt.finishStartup();
		prompt.send("a").ignoreResult();
		prompt.session.end(EndMode.finishTurn);
		drainNextTicks();
		assert(!prompt.closed);
		prompt.reply("prompt", started);
		assert(!prompt.closed);
		prompt.event(agentStart);
		prompt.echo("a");
		prompt.settle(false);
		assert(!prompt.closed);
		prompt.verifyHistory();
		assert(prompt.closed);

		auto correction = new FakePi;
		correction.finishStartup();
		bool corrected;
		correction.session.correctAbortedToolCall("correction").then(() { corrected = true; }).ignoreResult();
		drainNextTicks();
		assert(correction.command.type == "prompt");
		correction.session.end(EndMode.finishTurn);
		drainNextTicks();
		assert(!correction.closed && !corrected);
		correction.reply("prompt", handled);
		assert(correction.closed && corrected);
	}

	@("Pi end coalesces with an interrupt already sent")
	unittest
	{
		foreach (mode; [EndMode.finishTurn, EndMode.cancelTurn])
		{
			auto test = new FakePi;
			test.finishStartup();
			test.session.interrupt();
			assert(test.command.type == "abort");
			auto written = test.writes.length;
			test.session.end(mode);
			drainNextTicks();
			assert(test.writes.length == written && !test.closed);
			test.reply("abort");
			assert(test.closed);
		}
	}

	@("Pi cancel preserves the abort intent through a started or rejected receipt")
	unittest
	{
		foreach (failure; [null, "prompt rejected"])
		{
			auto test = new FakePi;
			test.finishStartup();
			test.send("a").ignoreResult();
			string rejected;
			test.send("unsent").except((Exception e) { rejected = e.msg; }).ignoreResult();
			auto written = test.writes.length;
			test.session.end(EndMode.cancelTurn);
			test.session.end(EndMode.cancelTurn);
			test.session.end(EndMode.finishTurn);
			drainNextTicks();
			assert(test.writes.length == written && !test.closed);
			assert(rejected == "Pi session closed before sending the prompt");
			test.reply("prompt", failure is null ? started : null, failure);
			assert(test.writes.length == written + 1 && test.command.type == "abort" && !test.closed);
			auto abort = test.command;
			if (failure is null)
			{
				test.event(agentStart);
				test.echo("a");
				assert(!test.closed);
				test.settle();
				assert(!test.closed);
				test.verifyHistory();
				assert(!test.closed);
				assertInterrupted(test);
			}
			test.replyTo(abort);
			assert(test.closed);
		}
	}

	@("Pi dispatches a deferred abort before the next record in the same stdout read")
	unittest
	{
		foreach (cancel; [false, true])
			foreach (disposition; ["started", "queued", "rejected"])
			{
				auto test = new FakePi;
				test.finishStartup();
				string[] nextRecords;
				string echoText = "a";
				if (disposition == "queued")
				{
					test.start("a");
					echoText = "b";
					nextRecords ~= `{"type":"queue_update","steering":[],"followUp":[]}`;
				}
				else
				{
					if (disposition == "rejected")
					{
						test.send("a").ignoreResult();
						test.reply("prompt", started);
					}
					nextRecords ~= agentStart;
				}
				nextRecords ~= [userEcho("message_start", echoText), userEcho("message_end", echoText)];

				bool accepted;
				string rejected;
				test.send(disposition == "started" ? "a" : "b").then((result) {
					accepted = result == AgentSubmissionReceipt.appServerAccepted;
				}, (Exception error) { rejected = error.msg; }).ignoreResult();
				auto prompt = test.command;
				auto written = test.writes.length;
				if (cancel)
					test.session.end(EndMode.cancelTurn);
				else
					test.session.interrupt();
				if (disposition == "queued")
					test.event(`{"type":"queue_update","steering":["b"],"followUp":[]}`);
				assert(test.writes.length == written);

				auto response = FakePi.replyLine(prompt, disposition == "rejected" ? null :
					`{"disposition":` ~ toJson(disposition) ~ "}", disposition == "rejected" ? "prompt rejected" : null);
				test.receiveBatch([response] ~ nextRecords, (index) {
					if (index == 0)
						assert(test.writes.length == written + 1 && test.command.type == "abort");
				});
				drainNextTicks();
				assert(test.countUserEchoes() == (disposition == "queued" ? 2 : 1));
				assert(!test.closed && test.countEvents("agent/unrecognized") == 0);
				assert(disposition == "rejected" ? rejected == "prompt rejected" : accepted);

				auto abort = test.command;
				test.settle();
				test.verifyHistory();
				assert(!test.closed);
				test.replyTo(abort);
				assert(test.closed == cancel);
				assertInterrupted(test);
			}
	}

	@("Pi drops deferred aborts on termination and exit")
	unittest
	{
		foreach (ending; ["terminate", "exit"])
		{
			auto test = new FakePi;
			test.finishStartup();
			string rejected;
			test.send("a").except((Exception e) { rejected = e.msg; }).ignoreResult();
			auto written = test.writes.length;
			test.session.interrupt();
			assert(test.writes.length == written);
			switch (ending)
			{
			case "terminate":
				test.session.end(EndMode.terminate);
				assert(test.closed && test.terminations == 1);
				test.reply("prompt", started);
				break;
			case "exit":
				test.exit(1);
				assert(test.session.ending.cause == EndingCause.exited);
				assert(rejected == "Pi exited before replying" && test.session.echoes.length == 0);
				break;
			default:
				assert(false);
			}
			assert(test.writes.length == written);
		}
	}

	@("Pi publishes busy when a kill begins while input is open")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		InputState[] changes;
		test.session.onInputStateChanged = () { changes ~= test.session.inputState; };
		assert(test.session.kill());
		assert(!test.closed && test.session.inputState == InputState.busy);
		assert(changes == [InputState.busy]);
	}

	@("Pi transport loss preserves starting until ending begins")
	unittest
	{
		import ae.net.asockets : socketManager;
		import ae.sys.timing : setTimeout;
		import core.time : Duration;
		import cydo.foundation.testing : HangGuard, TestDir;
		import std.file : write;
		import std.path : buildPath;

		auto scratch = TestDir("pi-startup-input");
		auto release = buildPath(scratch.path, "release");
		auto child = new AgentProcess(["sh", "-ec",
			`IFS= read -r command; exec 0<&-; echo closed >&2; while ! test -f "$1"; do sleep 0.01; done`,
			"pi-peer", release]);
		auto guard = HangGuard("Pi exit after startup input loss", { child.kill(); });
		scope (exit) guard.cancel();
		auto session = new PiSession(child, SessionConfig.init, "", "/sessions", "", "cydo-correct-nonce",
			["read", "bash"], () => resolve(piTestedVersion), (id, path) {}, {});
		InputState[] changes;
		bool ending, exited;
		session.onEnding = (EndingCause, string) { ending = true; };
		session.onExit = (int) { exited = true; guard.cancel(); };
		session.onInputStateChanged = () { changes ~= session.inputState; };
		void releaseAfterInputCloses()
		{
			if (guard.fired())
				return;
			if (!session.inputClosed)
			{
				setTimeout(&releaseAfterInputCloses, Duration.zero);
				return;
			}
			assert(child.canKill && !ending && !exited);
			assert(session.inputState == InputState.starting && !changes.length);
			write(release, "");
		}
		session.onStderr = (line) {
			assert(line == "closed");
			child.sendMessage("{}");
			setTimeout(&releaseAfterInputCloses, Duration.zero);
		};
		assert(session.inputState == InputState.starting);
		socketManager.loop();
		guard.assertNotFired();
		assert(exited && session.inputState == InputState.busy && changes == [InputState.busy]);
	}

	@("Pi closes stdin on a malformed process record and drops its deferred abort")
	unittest
	{
		import ae.net.asockets : socketManager;
		import cydo.foundation.testing : HangGuard, TestDir;
		import cydo.protocol : translatedEventHead;
		import std.file : write;
		import std.path : buildPath;

		auto scratch = TestDir("pi-malformed-record");
		auto gate = buildPath(scratch.path, "send-malformed-record");
		enum state = `{"sessionFile":"/sessions/session.jsonl","sessionId":"session","model":{"provider":"anthropic","id":"fixture"},`
			~ `"thinkingLevel":"off","steeringMode":"one-at-a-time","followUpMode":"one-at-a-time"}`;
		auto child = new AgentProcess(["sh", "-ec", q"PEER
IFS= read -r command
printf '{"type":"response","id":"1","command":"get_state","success":true,"data":%s}\n' "$2"
IFS= read -r command
printf '%s\n' '{"type":"response","id":"2","command":"get_entries","success":true,"data":{"entries":[],"leafId":null}}'
IFS= read -r command
printf '{"type":"response","id":"3","command":"get_state","success":true,"data":%s}\n' "$2"
IFS= read -r command
printf '%s\n' 'prompt received' >&2
while ! test -f "$1"; do sleep 0.01; done
printf '%s\n' '{"type":"agent_start"}'
if IFS= read -r command; then exit 1; fi
printf '%s\n' 'stdin closed' >&2
printf '%s\n' '{"type":"response","id":"4","command":"prompt","success":true,"data":{"disposition":"started"}}'
PEER", "pi-peer", gate, state]);
		auto guard = HangGuard("Pi malformed process record", () { child.kill(); });
		auto session = new PiSession(child, SessionConfig.init, "", "/sessions", "", "cydo-correct-nonce",
			["read", "bash"], () => resolve(piTestedVersion), (id, path) {}, {});
		bool accepted, peerSawEOF;
		string[] diagnostics;
		session.onOutput = (event) {
			switch (translatedEventHead(event.translated).type)
			{
			case "session/init":
				session.sendMessage([ContentBlock("text", "a")]).then((receipt) { accepted = true; }).ignoreResult();
				break;
			case "agent/unrecognized":
				diagnostics ~= event.translated;
				break;
			default:
				break;
			}
		};
		session.onStderr = (line) {
			if (line == "prompt received")
			{
				session.interrupt();
				assert(session.abort == PiSession.AbortState.deferred && session.serial == 4);
				write(gate, "");
			}
			else
			{
				assert(line == "stdin closed");
				peerSawEOF = true;
			}
		};
		int exitStatus = -1;
		session.onExit = (status) { exitStatus = status; guard.cancel(); };
		socketManager.loop();
		guard.assertNotFired();
		assert(diagnostics == [makeUnrecognizedEvent("Pi emitted agent_start without a run")], diagnostics.join("\n"));
		assert(exitStatus == 0 && peerSawEOF && accepted);
		assert(session.serial == 4 && session.abort == PiSession.AbortState.none);
	}

	@("Pi exit rejects the outstanding abort and follows held output")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.session.interrupt();
		assert(test.command.type == "abort");
		auto barrier = new SessionOutput.Barrier;
		test.session.output.hold(barrier);
		bool exited;
		test.session.onExit = (int status) {
			assert(status == 1 && test.countEvents("agent/notice") == 1);
			assert(jsonParse!AgentNoticeEvent(test.events[$ - 1].translated).subject == "Pi could not abort");
			exited = true;
		};
		test.exit(1);
		assert(!exited && test.countEvents("agent/notice") == 0);
		test.session.output.commit(barrier);
		drainNextTicks();
		assert(exited);
	}

	private string[] uiDialogCapture()
	{
		import std.string : lineSplitter;

		return import("pi/rpc-ui-dialogs.ndjson").lineSplitter.array;
	}

	@("Pi relays recorded dialogs and writes the recorded response shapes")
	unittest
	{
		import std.datetime.systime : Clock;
		import std.json : parseJSON;

		auto test = new FakePi;
		test.finishStartup();
		auto lines = uiDialogCapture();
		AgentDialog[] requested;
		string[] settled;
		test.session.onDialogRequested = (dialog) { requested ~= dialog; };
		test.session.onDialogSettled = (id) { settled ~= id; };
		auto before = Clock.currTime.toUnixTime * 1_000;
		enum requestLines = [1, 2, 5, 7];
		foreach (index; requestLines)
			test.event(lines[index]);
		assert(requested.length == 4);
		auto select = requested[0];
		assert(select.kind == AgentDialogKind.select && select.title == "Pick" && select.options == ["a", "b"]);
		auto confirm = requested[1];
		assert(confirm.kind == AgentDialogKind.confirm && confirm.title == "Continue?"
			&& confirm.message == "Apply the change?");
		assert(requested[2].kind == AgentDialogKind.confirm && requested[2].deadlineMs == 0);
		auto input = requested[3];
		assert(input.kind == AgentDialogKind.input && input.title == "Name" && input.placeholder == "Type a name");
		auto after = (Clock.currTime.toUnixTime + 1) * 1_000;
		foreach (dialog; [select, confirm, input])
			assert(dialog.deadlineMs >= before + 5000 && dialog.deadlineMs < after + 5000);

		auto outcomes = [AgentDialogOutcome(AgentDialogResult.value, "b"),
			AgentDialogOutcome(AgentDialogResult.confirmed), AgentDialogOutcome(AgentDialogResult.declined),
			AgentDialogOutcome(AgentDialogResult.value, "")];
		auto writes = test.writes.length;
		auto events = test.events.length;
		foreach (i, outcome; outcomes)
			test.session.respondDialog(requested[i].id, outcome);
		drainNextTicks();
		assert(test.writes.length == writes + 4 && test.events.length == events + 4);
		foreach (i, responseIndex; [3, 4, 6, 8])
		{
			assert(parseJSON(test.writes[writes + i]) == parseJSON(lines[responseIndex]));
			assert(settled[i] == requested[i].id);
			auto event = test.events[events + i];
			assert(event.raw == lines[requestLines[i]]);
			assert(jsonParse!AgentNoticeEvent(event.translated).severity == TaskDiagnosticSeverity.info);
		}
		assert(settled.length == 4);

		// Dismiss is also available on regular dialogs, including an empty input.
		test.event(lines[7]);
		test.session.respondDialog(input.id, AgentDialogOutcome(AgentDialogResult.cancelled));
		drainNextTicks();
		auto cancelled = parseJSON(lines[10]);
		cancelled["id"] = input.id;
		assert(test.writes.length == writes + 5 && parseJSON(test.writes[$ - 1]) == cancelled);
		assert(settled.length == 5 && settled[$ - 1] == input.id);
		assert(test.events.length == events + 5 && test.events[$ - 1].raw == lines[7]);
	}

	@("Pi handles recorded editor, timeout, notification and fire-and-forget UI requests")
	unittest
	{
		import std.json : parseJSON;

		auto test = new FakePi;
		test.finishStartup();
		auto lines = uiDialogCapture();
		AgentDialog[] requested;
		string[] settled;
		test.session.onDialogRequested = (dialog) { requested ~= dialog; };
		test.session.onDialogSettled = (id) { settled ~= id; };
		auto writes = test.writes.length;
		auto events = test.events.length;
		test.event(lines[9]);
		assert(test.writes.length == writes + 1 && test.events.length == events + 1);
		assert(parseJSON(test.writes[$ - 1]) == parseJSON(lines[10]));
		assert(test.events[$ - 1].raw == lines[9]);
		assert(jsonParse!AgentNoticeEvent(test.events[$ - 1].translated).severity == TaskDiagnosticSeverity.warning);
		assert(requested.length == 0 && settled.length == 0);

		test.event(lines[11]);
		assert(requested.length == 1 && requested[0].title == "Timeout" && requested[0].deadlineMs > 0);
		test.session.expireDialog(requested[0].id);
		drainNextTicks();
		assert(settled == [requested[0].id] && test.writes.length == writes + 1);
		assert(test.events.length == events + 2 && test.events[$ - 1].raw == lines[11]);
		auto expired = jsonParse!AgentNoticeEvent(test.events[$ - 1].translated);
		assert(expired.severity == TaskDiagnosticSeverity.info && expired.body == "Timed out");

		test.event(lines[12]);
		assert(test.events.length == events + 3 && test.events[$ - 1].raw == lines[12]);
		assert(jsonParse!AgentNoticeEvent(test.events[$ - 1].translated).severity == TaskDiagnosticSeverity.warning);
		foreach (line; lines[13 .. 17])
			test.event(line);
		assert(test.writes.length == writes + 1 && test.events.length == events + 3);
		assert(requested.length == 1 && settled.length == 1);
	}

	@("Pi warns about the captured startup dialog without sending a reply")
	unittest
	{
		import std.string : lineSplitter;

		auto test = new FakePi;
		test.session.onDialogRequested = (dialog) { assert(0, dialog.id); };
		auto lines = import("pi/rpc-ui-startup.ndjson").lineSplitter.array;
		auto writes = test.writes.length;
		auto events = test.events.length;
		test.event(lines[1]);
		assert(test.writes.length == writes && test.events.length == events + 1);
		auto notice = test.events[$ - 1];
		assert(notice.raw == lines[1]);
		assert(jsonParse!AgentNoticeEvent(notice.translated).severity == TaskDiagnosticSeverity.warning);
	}

	@("Pi catalog notification leaves the captured normal turn intact")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		auto lines = uiDialogCapture();
		auto turn = lines[18 .. 35];
		foreach (receipt; test.replay(turn.join("\n")))
			receipt.ignoreResult();
		assert(test.countEvents("agent/notice") == 1);
		auto notice = test.events.find!(e => translatedEventHead(e.translated).type == "agent/notice")[0];
		assert(notice.raw == lines[24]);
		auto parsed = jsonParse!AgentNoticeEvent(notice.translated);
		assert(parsed.severity == TaskDiagnosticSeverity.info && parsed.body.canFind("turn&#45;catalog"));
		assert(test.countEvents("agent/unrecognized") == 0);
		assert(test.countUserEchoes() == 1 && test.countEvents("turn/result") == 1);
	}

	@("Pi settles every extension dialog exactly once on every terminal path")
	unittest
	{
		import std.format : format;
		import std.json : JSONValue, parseJSON;
		import std.string : lineSplitter;

		enum Terminal { answer, dismiss, deadline, interrupt, finish, requestEnd, terminate, kill, exit, rewrite }
		struct Case
		{
			size_t requestLine, replyLine;
			AgentDialogOutcome answer;
			bool editor;
		}

		auto lines = uiDialogCapture();
		auto opener = import("pi/rpc-rewrite-started.ndjson").lineSplitter.array;
		enum editorCancelled = "CyDo cancelled the extension editor.";
		enum editorWithdrawn = "The Pi session closed before CyDo could cancel the extension editor.";
		foreach (kind; [
			Case(1, 3, AgentDialogOutcome(AgentDialogResult.value, "b")),
			Case(2, 4, AgentDialogOutcome(AgentDialogResult.confirmed)),
			Case(7, 8, AgentDialogOutcome(AgentDialogResult.value, "")),
			Case(9, 10, AgentDialogOutcome.init, true),
		])
		foreach (terminal; [
			Terminal.answer, Terminal.dismiss, Terminal.deadline, Terminal.interrupt, Terminal.finish,
			Terminal.requestEnd, Terminal.terminate, Terminal.kill, Terminal.exit, Terminal.rewrite,
		])
		foreach (deferred; [false, true])
		{
			if (kind.editor && (terminal == Terminal.answer || terminal == Terminal.dismiss
				|| terminal == Terminal.deadline || (!deferred && (terminal == Terminal.exit || terminal == Terminal.rewrite))))
				continue;

			auto test = new FakePi;
			test.finishStartup();
			const context = format("request line %s, %s, deferred=%s", kind.requestLine, terminal, deferred);
			auto raw = lines[kind.requestLine];
			auto id = classify(raw).extensionUiRequest.id;
			auto later = lines[5];
			auto laterId = classify(later).extensionUiRequest.id;
			string[] order, requested, settled;
			test.session.onDialogRequested = (dialog) { requested ~= dialog.id; };
			test.session.onDialogSettled = (id) { settled ~= id; };
			test.session.onExit = (status) { order ~= "exit"; };
			test.session.onOutput = (event) {
				test.events ~= event;
				auto type = translatedEventHead(event.translated).type;
				if (type == "cydo/task_diagnostic")
					order ~= "diagnostic";
				if (type == "agent/notice" && (event.raw == raw || event.raw == later))
				{
					auto notice = jsonParse!AgentNoticeEvent(event.translated);
					bool editor = event.raw == raw && kind.editor;
					assert(notice.severity == (editor ? TaskDiagnosticSeverity.warning : TaskDiagnosticSeverity.info), context);
					assert(notice.subject == (editor ? "Pi extension editor unavailable" : "Pi extension dialog"), context);
					order ~= notice.body;
				}
			};
			void applyTerminal()
			{
				final switch (terminal)
				{
				case Terminal.answer: test.session.respondDialog(id, kind.answer); break;
				case Terminal.dismiss:
					test.session.respondDialog(id, AgentDialogOutcome(AgentDialogResult.cancelled));
					break;
				case Terminal.deadline: test.session.expireDialog(id); break;
				case Terminal.interrupt: test.session.interrupt(); break;
				case Terminal.finish: test.session.end(EndMode.finishTurn); break;
				case Terminal.requestEnd: test.session.cancelDialogsForEnd(); break;
				case Terminal.terminate: test.session.end(EndMode.terminate); break;
				case Terminal.kill:
					assert(test.session.kill());
					assert(!test.closed && !test.exited, context);
					break;
				case Terminal.exit:
					test.exited = true;
					test.session.processExited(1, {});
					break;
				case Terminal.rewrite: receiveWithLineHandler(test, opener[6], false); break;
				}
			}

			size_t writes;
			if (deferred)
			{
				auto receipt = terminal == Terminal.rewrite
					? test.submitCapturePrompt(jsonParse!Prompt(opener[0]))
					: test.send("active prompt");
				receipt.then((result) {
					assert(result == AgentSubmissionReceipt.appServerAccepted, context);
					order ~= "accepted";
				}).ignoreResult();
				writes = test.writes.length;
				auto batch = [FakePi.replyLine(test.command, started), raw];
				if (terminal == Terminal.rewrite)
					batch = [batch[0], opener[2], raw, opener[6]];
				test.receiveBatch(batch, (index) {
					if (terminal != Terminal.rewrite && index == 1)
						applyTerminal();
					assert(order.length == 0 && test.writes.length == writes, context);
				});
				drainNextTicks();
			}
			else
			{
				if (terminal == Terminal.rewrite)
					test.replay(opener[0 .. 6].join("\n"));
				else
					test.start("active prompt");
				writes = test.writes.length;
				if (!kind.editor)
					test.event(raw);
				applyTerminal();
				if (kind.editor)
					test.event(raw);
				drainNextTicks();
			}

			if (terminal == Terminal.rewrite)
			{
				assertRewriteDiagnostic(test, opener[6]);
				test.event(lines[12]);
				assertRewriteDiagnostic(test, opener[6]);
				test.exit(0);
			}
			if (terminal == Terminal.deadline || terminal == Terminal.terminate || terminal == Terminal.kill)
				test.session.respondDialog(id, kind.answer);
			if (terminal == Terminal.kill || terminal == Terminal.finish || terminal == Terminal.requestEnd)
				test.event(later);

			const latched = terminal == Terminal.finish || terminal == Terminal.requestEnd;
			const closed = terminal == Terminal.terminate || terminal == Terminal.kill
				|| terminal == Terminal.exit || terminal == Terminal.rewrite;
			auto expectedIds = !kind.editor && !(deferred && (closed || latched)) ? [id] : [];
			assert(requested == expectedIds && settled == expectedIds, context);
			string[] expectedOrder = deferred ? ["accepted"] : [];
			// A held request preceded the rewrite on stdout. A dialog that
			// was already relayed instead withdraws as part of the loss.
			if (terminal == Terminal.rewrite && !deferred)
				expectedOrder ~= "diagnostic";
			if (kind.editor)
				expectedOrder ~= closed ? editorWithdrawn : editorCancelled;
			else if (closed)
				expectedOrder ~= "Withdrawn";
			else if (terminal == Terminal.answer)
				expectedOrder ~= "Answered";
			else if (terminal == Terminal.deadline)
				expectedOrder ~= "Timed out";
			else
				expectedOrder ~= "Dismissed";
			if (terminal == Terminal.rewrite && deferred)
				expectedOrder ~= "diagnostic";
			if (latched || terminal == Terminal.kill)
				expectedOrder ~= latched ? "Dismissed" : "Withdrawn";
			if (terminal == Terminal.exit || terminal == Terminal.rewrite)
				expectedOrder ~= "exit";
			assert(order == expectedOrder, context ~ ": " ~ order.to!string);

			JSONValue[] responses;
			foreach (write; test.writes[writes .. $])
			{
				auto frame = parseJSON(write);
				if (frame["type"].str == "extension_ui_response")
					responses ~= frame;
				else
				{
					assert(terminal == Terminal.interrupt && frame["type"].str == "abort", context);
					if (!kind.editor)
						assert(responses.length == 1, context);
				}
			}
			JSONValue[] expectedResponses;
			if (!closed && terminal != Terminal.deadline)
			{
				if (kind.editor || terminal == Terminal.answer)
					expectedResponses ~= parseJSON(lines[kind.replyLine]);
				else
					expectedResponses ~= parseJSON(toJson(ExtensionUiResponse(id: id, cancelled: Nullable!bool(true))));
			}
			if (latched)
				expectedResponses ~= parseJSON(toJson(ExtensionUiResponse(id: laterId, cancelled: Nullable!bool(true))));
			assert(responses == expectedResponses, context);
			if (terminal == Terminal.interrupt)
				assert(test.writes.length == writes + responses.length + 1, context);
			if (latched)
			{
				assert(!test.closed, context);
				if (deferred)
				{
					test.event(agentStart);
					test.echo("active prompt");
				}
				test.settle(false);
				test.verifyHistory();
				if (terminal == Terminal.requestEnd)
					test.session.end(EndMode.finishTurn);
				drainNextTicks();
				assert(test.closed && test.closes == 1, context);
			}
		}
	}

	@("A held Pi dialog answer respects terminal state and its deadline at settlement")
	unittest
	{
		auto raw = uiDialogCapture()[1];
		auto id = classify(raw).extensionUiRequest.id;
		foreach (terminal; ["kill", "terminate", "finish", "deadline"])
		{
			auto test = new FakePi;
			test.finishStartup();
			test.event(raw);
			bool accepted;
			test.send("active prompt").then((result) { accepted = true; }).ignoreResult();
			auto writes = test.writes.length;
			auto events = test.events.length;
			test.receiveBatch([FakePi.replyLine(test.command, started), agentStart], (index) {
				if (index == 1)
				{
					test.session.respondDialog(id, AgentDialogOutcome(AgentDialogResult.value, "b"));
					switch (terminal)
					{
					case "kill": assert(test.session.kill()); break;
					case "terminate": test.session.end(EndMode.terminate); break;
					case "finish": test.session.end(EndMode.finishTurn); break;
					case "deadline": test.session.relayed[0].deadlineMs = agentDialogNowMs(); break;
					default: assert(0);
					}
				}
				assert(!accepted && test.writes.length == writes && test.events.length == events);
			});
			drainNextTicks();
			assert(accepted);
			auto notices = test.events[events .. $].filter!(event => event.raw == raw).array;
			assert(notices.length == 1);
			auto notice = jsonParse!AgentNoticeEvent(notices[0].translated);
			assert(notice.body == (terminal == "finish" ? "Answered"
				: terminal == "deadline" ? "Timed out" : "Withdrawn"));
			assert(test.writes.length == writes + (terminal == "finish" ? 1 : 0));
		}
	}

	@("Pi normalizes dialog timeout numbers as Node timers do")
	unittest
	{
		import std.array : replace;

		auto test = new FakePi;
		test.finishStartup();
		auto raw = uiDialogCapture()[11];
		AgentDialog[] requested;
		test.session.onDialogRequested = (dialog) { requested ~= dialog; };
		foreach (wire, delay; ["-1": 1, "0.5": 1, "1.5": 1, "23.75": 23, "500": 500,
			"2147483647": int.max, "2147483648": 1, "-2147483649": 1, "1e308": 1, "null": 0, "0": 0])
		{
			auto before = agentDialogNowMs();
			test.event(raw.replace(`"timeout":500`, `"timeout":` ~ wire));
			auto dialog = requested[$ - 1];
			if (delay)
				assert(dialog.deadlineMs >= before + delay && dialog.deadlineMs <= agentDialogNowMs() + delay);
			else
				assert(dialog.deadlineMs == 0);
			test.session.expireDialog(dialog.id);
		}
		test.event(raw.replace(`,"timeout":500`, ""));
		assert(requested[$ - 1].deadlineMs == 0);
	}

	@("Pi cancels subsequent dialog requests after the runner requests End")
	unittest
	{
		import std.json : parseJSON;

		auto test = new FakePi;
		test.finishStartup();
		auto lines = uiDialogCapture();
		auto before = test.writes.length;
		string[] requests, settlements;
		test.session.onDialogRequested = (dialog) { requests ~= dialog.id; };
		test.session.onDialogSettled = (id) { settlements ~= id; };
		auto first = classify(lines[1]).extensionUiRequest.id;
		auto second = classify(lines[5]).extensionUiRequest.id;
		test.event(lines[1]);
		test.session.cancelDialogsForEnd();
		test.event(lines[5]);

		assert(requests == [first]);
		assert(settlements == [first]);
		assert(test.writes.length == before + 2 && !test.closed);
		foreach (i, id; [first, second])
			assert(parseJSON(test.writes[before + i]) ==
				parseJSON(toJson(ExtensionUiResponse(id: id, cancelled: Nullable!bool(true)))));
		assert(test.events[$ - 1].raw == lines[5]);
	}


	@("Pi retains unrecognized raw text across LF framing and unknown UI methods")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		auto unknown = "{\"type\":\"unknown_event\",\"text\":\"a\u2028b\"}";
		import ae.net.asockets : socketManager;
		import cydo.foundation.testing : HangGuard;
		auto child = new AgentProcess(["sh", "-c", `printf '%s\n' "$1"`, "pi-framing", unknown]);
		auto guard = HangGuard("Pi LF framing", () { child.kill(); });
		child.onStdoutLine = &test.session.receive;
		child.onExit = (status) { guard.cancel(); assert(status == 0); };
		socketManager.loop();
		guard.assertNotFired();
		assert(test.countEvents("agent/unrecognized") == 1);
		assert(test.events[$ - 1].raw == unknown);
		auto ui = `{"type":"extension_ui_request","id":"ui","method":"unknown"}`;
		auto writes = test.writes.length;
		test.event(ui);
		assert(test.countEvents("agent/unrecognized") == 2 && test.events[$ - 1].raw == ui);
		assert(test.writes.length == writes);
	}

	@("Pi rejects a captured no-credentials model after applying model selection")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.json : parseJSON;
		import std.path : buildPath;
		import std.string : lineSplitter;

		auto records = import("pi/rpc-startup-placeholder.ndjson").lineSplitter.array;
		auto scratch = TestDir("pi-placeholder-model");
		auto journal = buildPath(scratch.path, "new.jsonl");
		string stateData(string record)
		{
			auto data = parseJSON(record)["data"];
			// Bind the capture to the fake's session directory.
			data["sessionFile"] = journal;
			data["sessionId"] = "session";
			return data.toString();
		}
		auto test = new FakePi(SessionConfig.init, journal);
		test.reply("get_state", stateData(records[0]));
		test.reply("get_entries", classify(records[1]).record.data.json);
		test.reply("get_state", stateData(records[2]));
		assert(test.session.startupFailure == "Configure a default model in the Pi profile or set model_aliases");
		assert(test.closed && test.versionProbes == 0 && test.countEvents("session/init") == 0);

		auto configured = new FakePi(SessionConfig(model: "fixture"), journal);
		configured.reply("get_state", stateData(records[0]));
		configured.reply("get_available_models", `{"models":[{"provider":"anthropic","id":"fixture"}]}`);
		configured.reply("set_model", `{"provider":"anthropic","id":"fixture"}`);
		configured.verifyHistory();
		configured.state();
		assert(!configured.closed && configured.session.startupFailure.length == 0);
		assert(configured.countEvents("session/init") == 1);
	}

	@("Pi reports the captured failed retry attempt and provider error")
	unittest
	{
		import std.string : lineSplitter;

		auto test = new FakePi;
		test.finishStartup();
		foreach (line; import("pi/rpc-main.ndjson").lineSplitter)
		{
			auto record = classify(line).record;
			if (record.type != RecordType.auto_retry_end)
				continue;
			test.event(line);
			if (record.success)
			{
				assert(test.countEvents("agent/notice") == 0);
				continue;
			}
			assert(record.attempt > 0 && record.finalError.length > 0);
			assert(test.countEvents("agent/notice") == 1);
			auto notice = jsonParse!AgentNoticeEvent(test.events[$ - 1].translated);
			assert(notice.severity == TaskDiagnosticSeverity.warning && notice.subject == "Pi retries failed");
			assert(notice.body == markdownLiteral("Attempt " ~ record.attempt.to!string ~ ": " ~ record.finalError));
			return;
		}
		assert(false, "Missing captured failed retry");
	}

	@("Pi reports effort clamps and refuses ambiguous model aliases")
	unittest
	{
		auto clamp = new FakePi(SessionConfig(effort: "xhigh"));
		clamp.state();
		clamp.reply("set_thinking_level");
		clamp.reply("get_entries", "{\"entries\":[],\"leafId\":null}");
		clamp.state("max");
		assert(clamp.countEvents("agent/notice") == 1);

		auto ambiguous = new FakePi(SessionConfig(model: "fixture"));
		ambiguous.state();
		ambiguous.reply("get_available_models",
			`{"models":[{"provider":"anthropic","id":"fixture"},{"provider":"other","id":"fixture"}]}`);
		assert(ambiguous.closed && ambiguous.versionProbes == 0);
		assert(ambiguous.session.startupFailure == "Pi model fixture is missing or ambiguous. Available models: anthropic/fixture, other/fixture");
	}

	@("Pi switches model and effort between completed turns")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("first turn");
		test.settle(false);
		test.verifyHistory();

		InputState[] changes;
		test.session.onInputStateChanged = () { changes ~= test.session.inputState; };
		bool switched;
		test.session.setModel(ModelChange(Nullable!string("anthropic/replacement"), Nullable!string("low")))
			.then(() { switched = true; }).ignoreResult();
		assert(test.session.inputState == InputState.busy && changes == [InputState.busy]);
		drainNextTicks();
		test.reply("get_available_models",
			`{"models":[{"provider":"other","id":"replacement"},{"provider":"anthropic","id":"replacement"}]}`);
		assert(test.command.type == "set_model");
		auto model = jsonParse!SetModel(test.writes[$ - 1]);
		assert(model.provider == "anthropic" && model.modelId == "replacement");
		test.reply("set_model", `{"provider":"anthropic","id":"replacement"}`);
		assert(test.command.type == "set_thinking_level");
		assert(jsonParse!SetThinkingLevel(test.writes[$ - 1]).level == "low");
		test.reply("set_thinking_level");
		assert(!switched && test.countEvents("session/metadata") == 0);
		test.state("low", "replacement");
		assert(test.session.inputState == InputState.ready && changes == [InputState.busy, InputState.ready]);
		assert(switched && test.countEvents("session/metadata") == 1);
		assert(jsonParse!SessionMetadataEvent(test.events[$ - 1].translated).model == "anthropic/replacement");
	}

	@("Pi rejects a model change during an active run")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		test.start("active turn");
		auto written = test.writes.length;
		string error;
		test.session.setModel(ModelChange(model: Nullable!string("anthropic/replacement")))
			.except((Exception failure) { error = failure.msg; }).ignoreResult();
		drainNextTicks();
		assert(error == betweenTurnsRejection, error);
		assert(test.writes.length == written && test.countEvents("session/metadata") == 0);
	}

	@("Pi reports the applied thinking level when a live effort change clamps")
	unittest
	{
		auto test = new FakePi;
		test.finishStartup();
		bool switched;
		test.session.setModel(ModelChange(effort: Nullable!string("xhigh")))
			.then(() { switched = true; }).ignoreResult();
		drainNextTicks();
		test.reply("set_thinking_level");
		test.state("max");
		assert(switched && test.countEvents("agent/notice") == 1);
		auto notice = jsonParse!AgentNoticeEvent(test.events[$ - 1].translated);
		assert(notice.severity == TaskDiagnosticSeverity.warning);
		assert(notice.subject == "Pi applied a different thinking level");
		assert(notice.body == markdownLiteral("Pi applied thinking level max (requested xhigh) for anthropic/fixture"));
	}

	@("Pi preserves the running thinking level on a model-only switch")
	unittest
	{
		foreach (appliedLevel; ["low", "off"])
		{
			auto test = new FakePi(SessionConfig(effort: "low"));
			test.state();
			assert(jsonParse!SetThinkingLevel(test.writes[$ - 1]).level == "low");
			test.reply("set_thinking_level");
			test.verifyHistory();
			test.state("low");
			assert(test.countEvents("session/init") == 1);

			bool switched;
			test.session.setModel(ModelChange(model: Nullable!string("anthropic/replacement")))
				.then(() { switched = true; }).ignoreResult();
			drainNextTicks();
			test.state("low");
			test.reply("get_available_models", `{"models":[{"provider":"anthropic","id":"replacement"}]}`);
			assert(test.command.type == "set_model");
			auto model = jsonParse!SetModel(test.writes[$ - 1]);
			assert(model.provider == "anthropic" && model.modelId == "replacement");
			test.reply("set_model", `{"provider":"anthropic","id":"replacement"}`);
			assert(test.command.type == "set_thinking_level");
			assert(jsonParse!SetThinkingLevel(test.writes[$ - 1]).level == "low");
			test.reply("set_thinking_level");
			assert(!switched && test.countEvents("session/metadata") == 0);

			auto firstSwitchEvent = test.events.length;
			test.state(appliedLevel, "replacement");
			assert(switched && test.countEvents("session/metadata") == 1);
			assert(jsonParse!SessionMetadataEvent(test.events[firstSwitchEvent].translated).model
				== "anthropic/replacement");
			assert(test.countEvents("agent/notice") == (appliedLevel == "low" ? 0 : 1));
			if (appliedLevel == "off")
			{
				auto notice = jsonParse!AgentNoticeEvent(test.events[$ - 1].translated);
				assert(notice.severity == TaskDiagnosticSeverity.warning);
				assert(notice.subject == "Pi applied a different thinking level");
				assert(notice.body == markdownLiteral("Pi applied thinking level off (requested low) for anthropic/replacement"));
			}
		}
	}

	private enum ProbeExitScenario { ownerFirst, finishTurn, probeError, shutdown, taskKill, failedScopeKill }

	// The RPC peers keep running behind separate release FIFOs. Advance only
	// when the probe has reported EOF and, where required, the owner has exited.
	private void checkDefaultsProbeExit(ProbeExitScenario scenario,
		void delegate(PiSession, void delegate()) install = null,
		void delegate() killTask = null)
	{
		import ae.net.asockets : onNextTick, socketManager;
		import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDWR;
		import core.sys.posix.signal : SIGKILL, SIGTERM;
		import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
		import posix = core.sys.posix.unistd;
		import cydo.foundation.testing : HangGuard, TestDir;
		import cydo.protocol : translatedEventHead;
		import std.path : buildPath;
		import std.string : toStringz;

		const finishTurn = scenario == ProbeExitScenario.finishTurn;
		const probeError = scenario == ProbeExitScenario.probeError;
		const shutdown = scenario == ProbeExitScenario.shutdown;
		const taskKill = scenario == ProbeExitScenario.taskKill;
		const failedScopeKill = scenario == ProbeExitScenario.failedScopeKill;
		auto scratch = TestDir("pi-probe");
		auto ownerGate = buildPath(scratch.path, "owner");
		auto probeGate = buildPath(scratch.path, "probe");
		int openGate(string path)
		{
			assert(mkfifo(path.toStringz, S_IRUSR | S_IWUSR) == 0);
			auto fd = open(path.toStringz, O_RDWR | O_CLOEXEC);
			assert(fd >= 0);
			return fd;
		}
		void release(int fd) { assert(posix.write(fd, "go\n".ptr, 3) == 3); }
		auto ownerFd = openGate(ownerGate);
		scope (exit) posix.close(ownerFd);
		auto probeFd = openGate(probeGate);
		scope (exit) posix.close(probeFd);

		enum state = `{"sessionFile":"/sessions/session.jsonl","sessionId":"session","model":{"provider":"anthropic","id":"fixture"},`
			~ `"thinkingLevel":"off","steeringMode":"one-at-a-time","followUpMode":"one-at-a-time"}`;
		auto owner = new AgentProcess(["sh", "-ec", q"PEER
exec 3<"$2"
IFS= read -r command
printf '{"type":"response","id":"1","command":"get_state","success":true,"data":%s}\n' "$1"
IFS= read -r command
printf '%s\n' '{"type":"response","id":"2","command":"get_entries","success":true,"data":{"entries":[],"leafId":null}}'
IFS= read -r command
printf '{"type":"response","id":"3","command":"get_state","success":true,"data":%s}\n' "$1"
IFS= read -r command
printf '{"type":"response","id":"4","command":"get_state","success":true,"data":%s}\n' "$1"
if test "$3" = finish; then
	while IFS= read -r command; do :; done
	exit 0
fi
IFS= read -r release <&3
test "$release" = go
exit 23
PEER", "pi-owner", state, ownerGate, finishTurn ? "finish" : "pending"]);
		AgentProcess probe;
		auto guard = HangGuard("Pi owner and defaults probe exit", {
			owner.kill();
			if (probe)
				probe.kill();
		});
		bool probeEOF, ownerExited;
		int[] sessionExits, probeExits;
		int cleanups, reaped;
		string rejection;
		PiSession session;

		void drainCheckpoint()
		{
			if (!probeEOF || (!probeError && !finishTurn && !ownerExited))
				return;
			assert(!probe.exited && probe.canKill && session.alive && session.canKill);
			assert(!cleanups && !sessionExits.length && !reaped && !rejection.length);
			if (finishTurn)
				assert(!owner.inputClosed && owner.canKill);
			if (taskKill)
				killTask();
			else
				release(probeFd);
		}

		session = new PiSession(owner, SessionConfig.init, "", "/sessions", "", "cydo-correct-nonce",
			["read", "bash"], () => resolve(piTestedVersion), (id, path) {}, {
				assert(owner.exited && probe.exited);
				++cleanups;
			}, {
				probe = new AgentProcess(["sh", "-ec", q"PEER
exec 3<"$1"
IFS= read -r command
if test "$2" = error; then
	printf '%s\n' '{"type":"response","id":"1","command":"get_available_models","success":true,"data":{"models":[]}}'
fi
printf '%s\n' pending >&2
while IFS= read -r command; do :; done
printf '%s\n' eof >&2
IFS= read -r release <&3
test "$release" = go
PEER", "pi-probe", probeGate, probeError ? "error" : "pending"]);
				// PiSession installs its probe handlers before the event loop reads the peer.
				socketManager.onNextTick({
					auto onExit = probe.onExit;
					probe.onExit = (status) {
						probeExits ~= status;
						onExit(status);
						if (ownerExited)
							guard.cancel();
					};
					auto onStderr = probe.onStderrLine;
					probe.onStderrLine = (line) {
						onStderr(line);
						if (line == "pending")
						{
							if (shutdown)
								session.end(EndMode.terminate);
							else if (finishTurn)
								session.end(EndMode.finishTurn);
							else if (failedScopeKill)
							{
								version (linux)
								{
									import cydo.agent.process : attachMemoryScopeFixture;
									import std.exception : assertThrown, ErrnoException;
									import std.file : mkdir, write;

									enum scopePath = "/run-pi.scope";
									auto dir = scratch.path ~ scopePath;
									mkdir(dir);
									write(dir ~ "/cgroup.freeze", "0");
									mkdir(dir ~ "/cgroup.kill");
									write(dir ~ "/cgroup.procs", "");
									write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
									attachMemoryScopeFixture(owner, scratch.path, scopePath, {
										session.setFrozen(true);
										int probeSignals;
										probe.beforeSignal = (int) { ++probeSignals; };
										assertThrown!ErrnoException(session.kill());
										assert(probeSignals == 0, "Pi signalled its probe before the owner scope Kill");
										probe.beforeSignal = null;
										assert(session.frozen && probe.canKill && !probe.inputClosed);
										session.setFrozen(false);
										release(ownerFd);
									});
								}
								else
									assert(0, "Pi scope Kill requires Linux");
							}
							else if (!probeError)
								release(ownerFd);
							return;
						}
						assert(line == "eof" && !probeEOF);
						probeEOF = true;
						drainCheckpoint();
					};
				});
				return probe;
			});
		const ownerStatus = finishTurn ? 0 : shutdown ? -SIGTERM : 23;
		auto ownerExit = owner.onExit;
		owner.onExit = (status) {
			assert(status == ownerStatus);
			ownerExit(status);
			ownerExited = true;
			if (probe.exited)
				guard.cancel();
			else
				drainCheckpoint();
		};

		void startSwitch()
		{
			session.setModel(ModelChange(model: Nullable!string("anthropic/replacement")))
				.then(() { assert(false, "The model switch should fail"); }, (Exception error) {
					rejection = error.msg;
					if (probeError)
						release(ownerFd);
				}).ignoreResult();
		}
		if (taskKill)
			install(session, &startSwitch);
		else
		{
			session.onOutput = (event) {
				if (translatedEventHead(event.translated).type == "session/init")
					startSwitch();
			};
			session.onReaped = {
				assert(!session.canKill && session.alive);
				assert(!cleanups && !sessionExits.length);
				++reaped;
			};
			session.onExit = (status) {
				assert(!session.alive && !session.canKill && cleanups == 1 && reaped == 1);
				sessionExits ~= status;
			};
		}

		socketManager.loop();
		guard.assertNotFired();
		assert(probeEOF && ownerExited && cleanups == 1);
		assert(!session.alive && !session.canKill);
		assert(probeExits == [taskKill ? -SIGKILL : 0]);
		assert(rejection.canFind(probeError ? "is missing or ambiguous" : "Pi session is closing"), rejection);
		if (!taskKill)
			assert(sessionExits == [ownerStatus]);
	}

	package(cydo) void checkTaskKillWithDrainingPiProbe(
		void delegate(PiSession, void delegate()) install, void delegate() killTask)
	{
		checkDefaultsProbeExit(ProbeExitScenario.taskKill, install, killTask);
	}

	@("Pi keeps its session alive while a defaults probe drains after the owner exits")
	unittest { checkDefaultsProbeExit(ProbeExitScenario.ownerFirst); }

	@("Pi Finish Turn waits for the defaults probe and retires the owner through EOF")
	unittest { checkDefaultsProbeExit(ProbeExitScenario.finishTurn); }

	@("Pi lets a failed defaults probe exit through EOF")
	unittest { checkDefaultsProbeExit(ProbeExitScenario.probeError); }

	version (linux)
	@("Pi leaves its pending defaults probe alive if the owner scope Kill fails")
	unittest { checkDefaultsProbeExit(ProbeExitScenario.failedScopeKill); }

	@("Pi shutdown sends TERM to the owner and closes the defaults probe through EOF")
	unittest { checkDefaultsProbeExit(ProbeExitScenario.shutdown); }
}

version (linux)
@("Pi publishes busy on held reap before exit")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.process : attachMemoryScopeFixture, FixtureProcessCleanup;
	import cydo.foundation.testing : HangGuard, TestDir;
	import cydo.protocol : translatedEventHead;
	import std.file : mkdir, write;

	auto scratch = TestDir("pi-reap");
	enum scopePath = "/pi-test.scope";
	auto dir = scratch.path ~ scopePath;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/cgroup.freeze", "0");
	enum state = `{"sessionFile":"/sessions/session.jsonl","sessionId":"session","model":{"provider":"anthropic","id":"fixture"},`
		~ `"thinkingLevel":"off","steeringMode":"one-at-a-time","followUpMode":"one-at-a-time"}`;
	auto child = new AgentProcess(["sh", "-ec", q"PEER
IFS= read -r command
printf '{"type":"response","id":"1","command":"get_state","success":true,"data":%s}\n' "$1"
IFS= read -r command
printf '%s\n' '{"type":"response","id":"2","command":"get_entries","success":true,"data":{"entries":[],"leafId":null}}'
IFS= read -r command
printf '{"type":"response","id":"3","command":"get_state","success":true,"data":%s}\n' "$1"
while IFS= read -r command; do :; done
PEER", "pi-peer", state]);
	auto fixture = new FixtureProcessCleanup(child);
	auto guard = HangGuard("Pi held reap", &fixture.kill);
	scope (exit) guard.cancel();
	auto session = new PiSession(child, SessionConfig.init, "", "/sessions", "", "cydo-correct-nonce",
		["read", "bash"], () => resolve(piTestedVersion), (id, path) {}, {});
	attachMemoryScopeFixture(child, scratch.path, scopePath, () {});
	InputState[] changes;
	int[] exits;
	bool heldReaped;
	session.onInputStateChanged = { changes ~= session.inputState; };
	session.onOutput = (event) {
		if (translatedEventHead(event.translated).type != "session/init")
			return;
		assert(session.inputState == InputState.ready && changes == [InputState.ready]);
		session.setFrozen(true);
		fixture.kill();
	};
	session.onHeldReaped = {
		assert(session.frozen && session.alive && session.inputClosed && exits.length == 0);
		assert(session.inputState == InputState.busy);
		assert(changes == [InputState.ready, InputState.busy], "Expected busy notification while reads are held");
		heldReaped = true;
		session.setFrozen(false);
	};
	session.onExit = (status) { exits ~= status; guard.cancel(); };
	socketManager.loop();
	guard.assertNotFired();
	assert(heldReaped && exits == [-9]);
}
