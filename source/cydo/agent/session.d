module cydo.agent.session;

import cydo.runtime.launch.types : MemoryKill;

import std.algorithm : any;
import std.datetime.systime : Clock, SysTime;
import std.exception : basicExceptionCtors;
import std.typecons : Nullable, nullable;

import cydo.foundation.json : JSONFragment, OwnedJSONFragment, isOwnedJson;
import ae.utils.promise : Promise;

import cydo.agent.process : ExecFailure;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt, ToolCallRuling;
import cydo.protocol : AgentDialogKind, AgentDialogResult, AgentFormField, ContentBlock, McpServerStatus, TranslatedEvent;

import cydo.runtime.config : ModelSpec;

struct NativeModelRefusal
{
	ModelSpec selection;
	string reason;
}

static assert(isOwnedJson!NativeModelRefusal);

interface LiveSwitchSession
{
	/// Reports the running selection at opening and after a native model change.
	/// Defaults are empty values. The reason is present for a native refusal.
	@property void onOpenedModel(void delegate(ModelSpec, NativeModelRefusal) callback);
	bool satisfies(ModelSpec desired, ModelSpec running);
	ModelSpec canonicalDesired(ModelSpec desired);
}

package(cydo) bool satisfies(LiveSwitchSession live, ModelSpec desired, ModelSpec running)
{
	return live is null ? desired == running : live.satisfies(desired, running);
}

package(cydo.agent) mixin template OpenedModelReport()
{
	import std.typecons : Nullable, nullable;
	import cydo.agent.session : LiveSwitchSession, NativeModelRefusal;
	import cydo.runtime.config : ModelSpec, ModelSpecFields;

	private Nullable!ModelSpec runningModel_;
	private void delegate(ModelSpec, NativeModelRefusal) runningModelHandler_;
	private NativeModelRefusal nativeModelRefusal_;

	@property void onOpenedModel(void delegate(ModelSpec, NativeModelRefusal) callback)
	{
		runningModelHandler_ = callback;
		if (callback && !runningModel_.isNull)
			callback(runningModel_.get, nativeModelRefusal_);
	}

	private void reportOpenedModel(string model, string effort, NativeModelRefusal refusal = NativeModelRefusal.init)
	{
		assert(runningModel_.isNull, "Session reported its opening selection twice");
		runningModel_ = ModelSpec(ModelSpecFields(model, effort));
		nativeModelRefusal_ = refusal;
		if (runningModelHandler_)
			runningModelHandler_(runningModel_.get, refusal);
	}
	private void reportNativeModel(string model, string effort, NativeModelRefusal refusal = NativeModelRefusal.init)
	{
		import ae.net.asockets : onNextTick, socketManager;

		auto pair = ModelSpec(ModelSpecFields(model, effort));
		runningModel_ = pair;
		nativeModelRefusal_ = refusal;
		auto handler = runningModelHandler_;
		// Native reports and Promise fulfilments share the next-tick order.
		if (handler)
			onNextTick(socketManager, {
				if (runningModelHandler_ == handler)
					handler(pair, refusal);
			});
	}

	private ModelSpec runningModel() { return runningModel_.get; }

	private ModelSpec modelApplied(ModelChange change)
	{
		auto running = runningModel_.get;
		if (!change.model.isNull)
			running.model = change.model.get;
		if (!change.effort.isNull)
			running.effort = change.effort.get;
		runningModel_ = running;
		return running;
	}

	ModelSpec canonicalDesired(ModelSpec desired) { return desired; }
	bool satisfies(ModelSpec desired, ModelSpec running)
	{
		LiveSwitchSession session = this;
		return session.canonicalDesired(desired) == session.canonicalDesired(running);
	}
}

/// The earliest submission boundary a concrete agent driver can prove.
enum AgentSubmissionReceipt
{
	/// Written to the CLI's stdin (stage 3). Claude reports acknowledgement separately.
	localEnqueued,
	/// Acknowledged by the harness (stage 2).
	appServerAccepted,
}

/// A driver that waits for the App's acceptance decision before releasing the echo.
interface ReceiptDecisionSession
{
	Promise!AgentSubmissionReceipt sendWithReceiptDecision(const(ContentBlock)[] content,
		string correlationId, bool isContextBootstrap, Exception delegate() decideReceipt,
		MessageSource source = MessageSource.user);
}

struct SubmissionOutcome
{
	@property bool cancelled() const { return cast(const SessionSubmissionCancelled) rejection !is null; }
	Exception rejection;
}

/// The pending submission was cancelled by a change to task history.
final class SubmissionHistoryCancelled : Exception
{
	this(string reason)
	{
		super(reason);
	}
}

/// The session that owned the submission closed its input or exited.
package(cydo) class SessionSubmissionCancelled : Exception
{
	this(string reason, Exception cause = null)
	{
		super(reason, __FILE__, __LINE__, cause);
	}
}

/// A requested stop cancelled the session start; not a failure.
package(cydo) final class SessionStartSuperseded : SessionSubmissionCancelled
{
	this(string reason)
	{
		super(reason);
	}
}

final class NativeUndoSubmissionRefusal : Exception
{
	this(string reason)
	{
		super(reason);
	}
}

enum unsupportedImageInput = "This agent does not support image attachments";

struct ImageInputCapability
{
	enum Kind { unknown, accepts, refused }

	private Kind kind_;
	private string reason_;
	// Absence denotes a model-independent refusal. An empty model ID
	// denotes a model-dependent refusal whose identity is unavailable.
	private Nullable!string refusingModel_;
	@property Nullable!string refusingModel() const { return refusingModel_; }
	@property Kind kind() const { return kind_; }
	@property string reason() const { return reason_; }

	enum accepts = ImageInputCapability(Kind.accepts);

	static ImageInputCapability refused(string reason)
	{
		assert(reason.length);
		return ImageInputCapability(Kind.refused, reason);
	}

	static ImageInputCapability refusedForModel(string reason, string model)
	{
		auto answer = refused(reason);
		answer.refusingModel_ = nullable(model);
		return answer;
	}
}

final class ImageInputRefused : Exception
{
	immutable ImageInputCapability capability;

	this(const ImageInputCapability capability)
	{
		assert(capability.kind == ImageInputCapability.Kind.refused);
		this.capability = capability;
		super(capability.reason);
	}
}

Exception refuseUnacceptedImages(const(ContentBlock)[] content, AgentSession target)
{
	if (content.any!(block => block.type == "image"))
	{
		const capability = target.imageInputCapability;
		if (capability.kind == ImageInputCapability.Kind.refused)
			return new ImageInputRefused(capability);
	}
	return null;
}

bool isSubmissionDeliveryFailure(Exception failure)
{
	return !cast(SessionSubmissionCancelled) failure
		&& !cast(SubmissionHistoryCancelled) failure
		&& !cast(NativeUndoSubmissionRefusal) failure
		&& !cast(ImageInputRefused) failure;
}

/// The launch failure already has an in-task diagnostic.
package(cydo) final class ReportedStartFailure : Exception
{
	this(Exception cause)
	{
		super(cause.msg, cause.file, cause.line, cause);
	}

	this(string reason)
	{
		super(reason);
	}
}

/// Whether the task's own launch diagnostic already explains the failure.
package(cydo) bool startFailureReported(Exception failure)
{
	auto cause = cast(TaskWakeFailed) failure || cast(SessionSubmissionCancelled) failure ? failure.next : failure;
	return cast(ReportedStartFailure) cause !is null;
}

/// The process queue's transition failed before reaching its goal.
package(cydo) final class TaskWakeFailed : Exception
{
	this(Exception cause)
	{
		super(cause.msg, cause.file, cause.line, cause);
	}
}

@("Reported startup failures are recognized through either startup wrapper")
unittest
{
	auto reported = new ReportedStartFailure("boom");
	auto plain = new Exception("boom");
	assert(startFailureReported(reported));
	assert(startFailureReported(new TaskWakeFailed(reported)));
	assert(startFailureReported(new SessionSubmissionCancelled("boom", reported)));
	assert(!startFailureReported(new SessionSubmissionCancelled("boom")));
	assert(!startFailureReported(new TaskWakeFailed(plain)));
	assert(!startFailureReported(plain));
}

/// Whom a message sent to the agent speaks for.
enum MessageSource
{
	/// CyDo itself: deliveries, reminders, nudges.
	harness,
	/// The person using CyDo: what they typed, or a decision they made
	/// (possibly worded by a CyDo template).
	user,
}

/// One piece of work an agent started that runs outside its turns: a
/// background command, a monitor.
struct BackgroundWork
{
	string id;          /// the agent's own handle for it
	string description;
}

struct ToolAdmissionRequest
{
	string toolUseId;
	string nativeResourceId;
	ToolAdmissionCancellation cancellation;
}

final class ToolAdmissionCancellation
{
	void delegate() onCancel;
	bool delegate() canSend;

	bool maySend() { return canSend is null || canSend(); }

	void cancel()
	{
		auto callback = onCancel;
		onCancel = null;
		if (callback !is null)
			callback();
	}
}

alias ToolAdmission = Promise!void delegate(ToolAdmissionRequest);

interface ToolAdmissionSession : AgentSession
{
	@property void onToolAdmission(ToolAdmission callback);
	Promise!void admitTool(ToolAdmissionRequest request);
}

struct AgentDialog
{
	string id;
	AgentDialogKind kind;
	string title;
	string message;
	string[] options;
	string placeholder;
	long deadlineMs;
	string server;
	AgentFormField[] fields;
	string url;
	bool canDecline;
	string error;
}

long agentDialogNowMs()
{
	return (Clock.currTime.stdTime - SysTime.fromUnixTime(0).stdTime) / 10_000;
}

struct AgentDialogOutcome
{
	AgentDialogResult result;
	string value;
	/// The answers of a submitted form.
	OwnedJSONFragment content;
}

interface AgentDialogSession
{
	@property void onDialogRequested(void delegate(AgentDialog) handler);
	@property void onDialogSettled(void delegate(string id) handler);
	/// The agent refused the answer to a form, which stays open.
	@property void onDialogRejected(void delegate(string id, string message) handler);
	void respondDialog(string id, AgentDialogOutcome outcome);
	void expireDialog(string id);
	void cancelDialogsForEnd();
}

/// A session whose agent can be told, in its own conversation, that a tool
/// call it recorded as aborted had been accepted. An agent that offers this
/// keeps its own history; the others have the record itself corrected in
/// their history file (Agent.repairInterruptedToolCall).
interface AbortedToolCallCorrection
{
	/// Fulfills once the agent holds `correction` and will see it before its
	/// next turn.
	Promise!void correctAbortedToolCall(string correction);
}

enum EndMode
{
	finishTurn,
	cancelTurn,
	/// Application shutdown sends one cooperative SIGTERM and closes input.
	/// Antigravity instead waits for its ACP cancel and session/close replies.
	terminate,
}

enum EndingCause { requested, lost, startupFailed, exited }

struct SessionEnding
{
	private bool begun_;
	private EndingCause cause_;
	void delegate(EndingCause, string) handler;

	@property bool begun() const { return begun_; }
	@property EndingCause cause() const { assert(begun_); return cause_; }

	bool begin(EndingCause cause)
	{
		if (begun_)
			return false;
		cause_ = cause;
		begun_ = true;
		return true;
	}

	void notify(string reason)
	{
		if (handler)
			handler(cause, reason);
	}
}

/// Keep the first generic ending as a fallback until startup protocol data
/// has been processed. A startup failure or explicit end supersedes it.
struct StartupEndingHold
{
	struct Fallback
	{
		EndingCause cause;
		string reason;
	}

	private bool settled;
	private Nullable!Fallback fallback;

	bool hold(EndingCause cause, string reason)
	{
		assert(cause == EndingCause.lost || cause == EndingCause.exited);
		if (settled)
			return true;
		if (fallback.isNull)
			fallback = Fallback(cause, reason);
		return false;
	}

	Nullable!Fallback settle()
	{
		auto held = fallback;
		discard();
		return held;
	}

	bool discard()
	{
		const hadFallback = !fallback.isNull;
		settled = true;
		fallback.nullify();
		return hadFallback;
	}
}

@("startup ending publishes the first fallback once")
unittest
{
	StartupEndingHold ending;
	assert(!ending.hold(EndingCause.lost, "stdin closed"));
	assert(!ending.hold(EndingCause.exited, "child exited"));
	auto fallback = ending.settle();
	assert(fallback.get.cause == EndingCause.lost);
	assert(fallback.get.reason == "stdin closed");
	assert(ending.settle().isNull);
	assert(ending.hold(EndingCause.exited, "child exited"));
}

@("explicit startup ending discards the fallback")
unittest
{
	StartupEndingHold ending;
	assert(!ending.hold(EndingCause.exited, "child exited"));
	ending.discard();
	assert(ending.settle().isNull);
	assert(ending.hold(EndingCause.lost, "stdout closed"));
}

enum string betweenTurnsRejection = "Model can be switched between turns";

struct ModelChange
{
	Nullable!string model;
	Nullable!string effort;
}

/// setModel rejection: the new model in a change that includes a model does not
/// offer the requested effort. The driver restored the previous model and effort.
class UnsupportedModelEffort : Exception { mixin basicExceptionCtors; }

import cydo.agent.contract : ResourceDiscovery, TaskResource;

mixin template ResourceSessionCallbacks()
{
	import cydo.agent.contract : ResourceDiscovery, TaskResource;
	import cydo.agent.session : NativeRunHost;
	private bool delegate(ref ResourceDiscovery) resourceDiscovered;
	private void delegate(TaskResource, string[]) resourceRows;

	@property NativeRunHost resourceRunHost() { return null; }

	@property void onResourceHistoryStale(void delegate() callback) {}

	AgentSession attachResource(ResourceDiscovery identity)
	{
		return null;
	}

	@property void onResourceDiscovered(bool delegate(ref ResourceDiscovery) callback)
	{
		resourceDiscovered = callback;
	}

	@property void onResourceRows(void delegate(TaskResource, string[]) callback)
	{
		resourceRows = callback;
	}
}

struct McpStatusReply
{
	McpServerStatus[] servers;
	OwnedJSONFragment source;
}

static assert(isOwnedJson!McpStatusReply);

interface McpStatusSession : AgentSession
{
	@property string reservedMcpServerName();
	@property string mcpTogglePersistence();
	Promise!McpStatusReply mcpStatus();
	Promise!void mcpReconnect(string name);
	Promise!void mcpToggle(string name, bool enabled);
	@property void onMcpStatusChanged(void delegate() callback);
}

/// Live readiness and preview changes for driver-served history mutations.
interface NativeHistoryMutationSession : AgentSession
{
	@property bool nativeHistoryIdle();
	@property bool nativeHistoryTreeIdle();
	@property bool preservesPreUndoHistory();
	@property void onNativeHistoryIdleChanged(void delegate() callback);
	@property void onNativeUndoScopeChanged(void delegate() callback);
}

enum InputState { starting, ready, busy }

package(cydo.agent) struct InputStateObserver
{
	private InputState last;
	private void delegate() handler;

	@property InputState published() const { return last; }

	void bind(void delegate() callback)
	{
		handler = callback;
	}

	void bind(InputState state, void delegate() callback)
	{
		last = state;
		bind(callback);
	}

	void republish()
	{
		if (handler)
			handler();
	}

	void update(InputState state)
	{
		if (state != last)
		{
			last = state;
			republish();
		}
	}

	/// Samples the state and notifies even if it is unchanged, for
	/// publications whose other inputs changed.
	void announce(InputState state)
	{
		last = state;
		republish();
	}
}

/// Live-switch drivers publish input and model-change eligibility through
/// one sample, including when input readiness itself stays the same.
package(cydo) struct LiveSwitchStateObserver
{
	private InputStateObserver input_;
	private bool modelChangeReady_;
	private void delegate() onModelChangeReady_;

	@property InputState published() const { return input_.published; }

	void bind(InputState state, bool ready, void delegate() callback)
	{
		modelChangeReady_ = ready;
		input_.bind(state, callback);
	}

	@property void onModelChangeReady(void delegate() callback)
	{
		onModelChangeReady_ = callback;
	}

	void sampleModelChange(bool ready)
	{
		bool rose = ready && !modelChangeReady_;
		modelChangeReady_ = ready;
		if (rose && onModelChangeReady_)
			onModelChangeReady_();
	}

	void update(InputState state, bool ready)
	{
		sampleModelChange(ready);
		input_.update(state);
	}

	void announce(InputState state, bool ready)
	{
		sampleModelChange(ready);
		input_.announce(state);
	}

	void republish()
	{
		input_.republish();
	}

	bool checked(bool live) const
	{
		assert(live == modelChangeReady_, "Driver failed to publish model-change eligibility");
		return live;
	}
}

@("An unconditional input announcement samples before notifying")
unittest
{
	InputStateObserver observer;
	InputState[] seen;
	observer.bind(InputState.ready, { seen ~= observer.published; });
	observer.announce(InputState.ready);
	assert(observer.published == InputState.ready && seen == [InputState.ready]);
	observer.announce(InputState.busy);
	assert(observer.published == InputState.busy && seen == [InputState.ready, InputState.busy]);
	observer.update(InputState.busy);
	assert(seen == [InputState.ready, InputState.busy]);
}

@("Model eligibility updates publish rising edges before input changes")
unittest
{
	LiveSwitchStateObserver observer;
	string[] events;
	observer.onModelChangeReady = { events ~= "model"; };
	observer.bind(InputState.busy, true, { events ~= "input"; });
	assert(events.length == 0);

	observer.update(InputState.busy, true);
	observer.update(InputState.ready, false);
	assert(events == ["input"]);
	observer.update(InputState.ready, true);
	observer.update(InputState.ready, true);
	assert(events == ["input", "model"]);

	observer.update(InputState.busy, false);
	events = null;
	observer.update(InputState.ready, true);
	assert(events == ["model", "input"]);
}

@("Input announcements sample rising edges even when input is unchanged")
unittest
{
	LiveSwitchStateObserver observer;
	string[] events;
	observer.bind(InputState.ready, false, { events ~= "input"; });
	observer.onModelChangeReady = { events ~= "model"; };
	observer.announce(InputState.ready, true);
	observer.announce(InputState.ready, true);
	observer.announce(InputState.busy, false);
	assert(events == ["model", "input", "input", "input"]);
}

@("Eligibility reads require a matching sample in either direction")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	LiveSwitchStateObserver observer;
	observer.bind(InputState.ready, false, null);
	assert(!observer.checked(false));
	assertThrown!AssertError(observer.checked(true));
	observer.update(InputState.ready, true);
	assert(observer.checked(true));
	assertThrown!AssertError(observer.checked(false));
}

struct ReturnCause
{
	enum Kind { userStop, agentStopped, launchFailed, imageRefused, refused, unadmitted, restart }
	Kind kind;
	string detail;
	bool recorded;
}

interface AgentSession
{
	/// When ready, sendMessage writes to the transport within pending event-loop
	/// ticks without waiting for any further agent input.
	@property InputState inputState();

	/// The readiness value used when publishing a task row.
	@property InputState publishedInputState();

	/// Called only when the agent's supportsLiveModelChange is true.
	/// Each present dimension is the value the user wants the session to run
	/// (resolved task settings; an empty value requests the agent default).
	/// The server sends each dimension whose resolved value differs from what
	/// the driver last reported running.
	/// A model change also carries a non-empty effort. A model change with
	/// omitted effort uses the target model's launch default. Claude sends a control
	/// for every present dimension. Its native slash-command settings are
	/// untracked, so whether an effort clear is rejected depends on the
	/// effort requested at launch or by the last successful CyDo write.
	/// Codex supplies its stored model and effort on every new turn.
	/// Requires modelChangeReady. Rejects with a user-facing message when a
	/// dimension can't be applied live.
	/// UnsupportedModelEffort reports a refused effort after the driver
	/// restores the previous model and effort.
	/// Sends arriving during a switch are submitted in order after it settles.
	/// Fulfils with the running pair once the driver accepts the switch.
	/// A model change emits session/metadata through onOutput.
	Promise!ModelSpec setModel(ModelChange change);

	/// Whether setModel may be called now. False during startup, while a
	/// turn, steer, queued submission or native operation holds the session,
	/// or once input has closed. Reading asserts that the last state sample
	/// agrees with the current value.
	/// Called only when the agent's supportsLiveModelChange is true.
	@property bool modelChangeReady();

	/// Called on a rising modelChangeReady edge, before the input-state
	/// publication of the same sample. Drivers sample after every mutation
	/// that changes eligibility, even when inputState stays the same.
	@property void onModelChangeReady(void delegate() callback);

	/// Send a user message to the agent.
	///
	/// Fulfills at the driver's earliest definitive submission boundary:
	/// Claude fulfills after input serialization and enqueue to a live local
	/// stdin connection. Codex accepts ordinary input through turn/start and
	/// chooses whether it steers the active turn or opens a new one. The driver
	/// fulfills after the native reply or matching user echo, or turn/started
	/// for an idle submission. A fresh turn's receipt follows the carrier result.
	/// Copilot sends fulfill at their matching successful RPC response.
	/// OpenCode fulfills on HTTP 200 with the matching admission, subject to the
	/// App's receipt decision. On loss after an echo it rejects and publishes the
	/// native row without correlation.
	/// Codex and Copilot also fulfill if the session is lost after a native echo.
	/// This does not promise a flush, model-context entry, user echo, or turn
	/// completion. Rejects when the session lifecycle is lost before that boundary.
	/// Codex, Copilot and OpenCode send queued messages in submission order, after any
	/// preceding native output has reached the App.
	/// correlationId is the nonce from the originating UI send (may be null).
	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness);

	/// Discard submitted messages buffered locally across a history-lineage reset.
	void invalidatePendingSubmittedMessages();

	/// The live answer may be unknown while the driver loads capabilities.
	/// Drivers whose acceptance depends on live state recheck at write time.
	@property ImageInputCapability imageInputCapability();

	/// Send a protocol-level interrupt (cancel current turn gracefully).
	void interrupt();

	/// SIGKILL an attached scope while keeping any read hold in place.
	/// Throws on failure. Kill then releases the hold.
	void signalScopeKill();

	/// Force-kill the process backing this session and report whether it took effect.
	bool kill();
	@property bool canKill() const;
	@property string pauseUnavailable() const;
	/// Freeze the process and hold output, transport ending and exit callbacks.
	/// Thaw and release on false, or just release if the process has been reaped.
	/// A failed thaw leaves the hold intact. End and Kill also release.
	/// Release is asynchronous and delivers output before held ending and exit.
	void setFrozen(bool frozen);
	@property bool frozen() const;
	/// Informational only. Normal reap handling still waits for release.
	@property void onHeldReaped(void delegate() callback);
	@property void onReaped(void delegate() callback);
	@property string killScope() const;

	/// Stop starting turns and writing to the agent. Wait for onExit.
	/// Terminate signals once even after ending began.
	void end(EndMode mode);

	/// Called once before onExit. The first published cause wins. During
	/// startup, a generic process cause waits for startup data and can be
	/// superseded by startup failure or an explicit end. After ending begins,
	/// end only closes input, except when cancelling a failed startup or
	/// delivering the shutdown signal.
	@property void onEnding(void delegate(EndingCause cause, string reason) callback);

	/// Callback: called once the native agent session ID is known.
	@property void onNativeSessionStarted(void delegate(string sessionId) callback);

	/// Callback: called for each translated event from the agent.
	@property void onOutput(void delegate(TranslatedEvent) dg);

	/// A writable route accepts user sends with appServerAccepted, or rejects
	/// them, and settles every outstanding send on end. It chooses start or
	/// steer and reports whether the native endpoint accepts images.
	/// After fulfilling a send, emit the canonical user echo with its
	/// correlation_id and a stable native uuid. The echo may be emitted in
	/// the same callback that fulfils the send. Emit user_message/consumed
	/// for a routed send only after its canonical echo, keyed by the echo's
	/// uuid or correlation. Convey steering on the echo with is_steering
	/// or through that consumption event. The core detects only
	/// correlation-keyed consumption before acceptance is committed.
	/// Input closes before the single onEnding callback or when owner input
	/// closes. end detaches the route and leads to onExit. Other route
	/// callbacks cease on end or exit, except late permission withdrawals.
	/// The runner never kills a route. Route implementations assert on kill.
	/// Driver-served writable routes implement LiveTurnSession and report
	/// each native turn immediately before its first live event. Their
	/// driver's loadHistory returns the prefix of the native stream ending
	/// where the route's live rows begin. It omits liveTurnIds and waits
	/// for pending turn starts before consulting those IDs. A routed user
	/// message in that read carries the correlation_id of its live echo.
	/// Returns null when this driver does not serve the kind or the owner does
	/// not admit new routes now. The runner asks for every discovery and does
	/// not pre-filter.
	AgentSession attachResource(ResourceDiscovery identity);

	/// Accept a live discovery, completing deferred launch identity before rows are delivered.
	@property void onResourceDiscovered(bool delegate(ref ResourceDiscovery) callback);
	@property NativeRunHost resourceRunHost();
	@property void onResourceHistoryStale(void delegate() callback);

	@property void onResourceRows(void delegate(TaskResource, string[]) callback);

	/// Callback: called for each line of stderr from the agent.
	@property void onStderr(void delegate(string line) dg);

	/// Startup failure message, available when the session exits.
	/// True after the initial startup handshake. Later Claude turns may still
	/// report an MCP startup failure for that turn.
	@property bool startupSettled();
	@property string startupFailure();

	/// Translated startup failure result, when the agent reports one.
	@property TranslatedEvent startupFailureReport();

	/// Exec failure, available when the session exits.
	@property Nullable!ExecFailure execFailure();
	/// Called once the native store holds the announced conversation.
	/// Fires at session start on resume. Late registration replays it.
	@property void onNativeSessionPersisted(void delegate(string sessionId) callback);
	@property Nullable!MemoryKill memoryKill();

	/// Callback: called when the agent process exits.
	@property void onExit(void delegate(int status) dg);

	/// The agent no longer awaits any CyDo tool call it has in flight.
	/// Codex and Copilot deliver this callback in order with translated output.
	@property void onToolCallsAbandoned(void delegate() dg);

	/// Whether the session is still alive (process running, pipes open).
	@property bool alive();
	@property void onPublishedStateChanged(void delegate() callback);

	/// Whether in-flight tool calls are still awaited after end returns.
	@property bool toolCallsSurviveStdinClose();

	/// Closure is observable before any rejection it causes. Requests and
	/// submissions reject through their promises, and fire-and-forget writes
	/// do nothing once input is closed.
	@property bool inputClosed();

	/// The work the agent started that is still running outside its turns.
	/// The agent starts a turn of its own when that work reports, so a
	/// turn ending meanwhile need not mean the agent is done.
	/// Whether backgroundWork reports native jobs that outlive their tool call or turn.
	/// Callers may only read backgroundWork when this capability is true.
	@property bool backgroundWorkObservable();
	/// Whether CyDo calls can wait for their results in this session.
	@property bool toolCallWaitUnbounded();

	@property const(BackgroundWork)[] backgroundWork();
}

/// A tool call an agent asks the host to allow or deny.
struct ToolPermissionRequest
{
	string toolUseId;
	string toolName;
	JSONFragment input;
	/// The agent flagged the call as dangerous.
	bool dangerous;
}

/// A session whose worker spawns after the runner installs the session.
interface DeferredProcessSession
{
	/// Called once after the worker exists, independently of native readiness.
	@property void onWorkerSpawned(void delegate() callback);
}

/// A session that may keep the active turn's tools open after end returns.
interface DeferredToolCallsSession
{
	/// Called when shutdown stops the driver from awaiting tool calls.
	@property void onToolCallsClosed(void delegate() callback);
}

/// A driver-served writable route reports each native turn immediately
/// before its first live event, with no intervening output. Its driver's
/// loadHistory omits turns listed in liveTurnIds.
interface LiveTurnSession
{
	@property void onLiveTurn(void delegate(string id) callback);
}

/// Optional interface for sessions whose native agent assigns a conversation
/// title. Reports every title the native agent assigns to the session's
/// conversation, including titles replayed when a resumed session loads; the
/// task layer decides eligibility. Calls are ordered after the acceptance
/// continuation of any submission whose output precedes them.
interface NativeTitleSource
{
	@property void onNativeTitle(void delegate(string title) callback);
}

/// Optional interface for sessions that consult CyDo's permission policy and
/// interactive permission prompts. Routes request permission and pre-tool
/// rulings only while attached. They may withdraw after detach and must
/// ignore decisions that arrive after end.
interface PermissionPromptSession
{
	@property void onToolPermissionRequest(
		Promise!string delegate(PermissionPrompt, PermissionEscalation) dg);
	@property void onToolPermissionRequestWithdrawn(void delegate(string toolUseId) dg);
	@property void onPreToolUse(ToolCallRuling delegate(ToolPermissionRequest) dg);
}

enum NativeRunOutcome { none, completed, failed }

struct NativeRunView
{
	bool running;
	NativeRunOutcome outcome;
	bool hostGone;
	bool acceptsInput;
	bool endPending;
}

static assert(isOwnedJson!NativeRunView);

interface NativeRunWatch
{
	void cancel();
}

interface NativeRunHost
{
	/// Push the current view synchronously, then changes and confirmed host exit.
	NativeRunWatch watch(string threadId, void delegate(NativeRunView) push);
	Promise!void interruptThread(string threadId);
}

interface NativeResourceEndHost : NativeRunHost
{
	Promise!void endResource(string id);
}
