module cydo.agent.drivers.opencode.children;

import std.traits : FieldNameTuple;
import ae.utils.promise : Promise, reject, resolve;
import cydo.agent.contract : DriverHistory;
import cydo.agent.drivers.opencode.events;
import cydo.agent.drivers.opencode.history : OpencodeHistoryTranslator, fetchSessionRecords, idleMessageId;
import cydo.agent.drivers.opencode.server : OpencodeHttpClient, OpencodeHttpClosed, OpencodeHttpException;
import cydo.agent.drivers.opencode.session : EventScopeEnvelope, OpencodeRouteIo, OpencodeSession, isMissingSession,
	PermissionNotFound, Prompt, isStaleSettlement, userPrompt;
import cydo.agent.process : ExecFailure, ReadinessQueue;
import cydo.agent.session;
import cydo.agent.session_output : SessionOutput;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt, ToolCallDecision, ToolCallRuling;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, OwnedJSONFragment, isOwnedJson, jsonParse, toJson;
import cydo.protocol;
import cydo.runtime.config : ModelSpec;
import cydo.runtime.launch.types : MemoryKill;
import std.exception : enforce;
import std.typecons : Nullable;

package struct OpencodeChild
{
	string parentId;
	string title;
	OpencodeSessionFold fold;
	OpencodeChildRoute route;
	bool ignored;
	OwnedJSONFragment[] inbox;
	string compactionId;
	Nullable!string windowStart;
	bool stepSinceIdle;
}

static foreach (field; FieldNameTuple!OpencodeChild)
	static if (field != "fold" && field != "route")
		static assert(isOwnedJson!(typeof(__traits(getMember, OpencodeChild, field))));

package string childRecordId(const EventScopeEnvelope event, ref string compactionId)
{
	if (event.type == "session.execution.succeeded" || event.type == "session.execution.failed"
		|| event.type == "session.execution.interrupted" || event.type == "session.synthetic"
		|| event.type == "session.instructions.updated" || event.type == "session.skill.activated")
		return recordIdFromEvent(event.id);

	@JSONPartial static struct Record
	{
		@JSONOptional string assistantMessageID;
		@JSONOptional string inboxID;
		@JSONOptional string inputID;
	}
	auto record = jsonParse!Record(event.data.json);
	switch (event.type)
	{
	case "session.compaction.started":
		compactionId = record.inputID.length ? record.inputID : recordIdFromEvent(event.id);
		return compactionId;
	case "session.compaction.delta":
		return compactionId;
	case "session.compaction.ended", "session.compaction.failed":
		auto id = compactionId;
		compactionId = null;
		if (id.length)
			return id;
		return record.inputID.length ? record.inputID : recordIdFromEvent(event.id);
	default:
		return record.assistantMessageID.length ? record.assistantMessageID : record.inboxID;
	}
}

package final class OpencodeRunHost : NativeRunHost
{
	private static final class Watch : NativeRunWatch
	{
		OpencodeRunHost host;
		string id;
		void delegate(NativeRunView) push;

		void cancel()
		{
			if (host)
			{
				host.watches_.remove(id);
				host = null;
			}
		}
	}

	private NativeRunView[string] views_;
	private Watch[string] watches_;
	private bool gone_;
	private Promise!void delegate(string) interrupt_;

	this(Promise!void delegate(string) interrupt)
	{
		interrupt_ = interrupt;
	}

	NativeRunWatch watch(string id, void delegate(NativeRunView) push)
	{
		assert(id !in watches_);
		if (gone_)
		{
			push(NativeRunView(hostGone: true));
			return null;
		}
		auto watch = new Watch;
		watch.host = this;
		watch.id = id;
		watch.push = push;
		watches_[id] = watch;
		push(views_.get(id, NativeRunView.init));
		return watch;
	}

	void update(string id, NativeRunView view, scope void delegate() stateChanged)
	{
		views_[id] = view;
		stateChanged();
		if (auto watch = id in watches_)
			(*watch).push(view);
	}

	bool isRunning(string id) const
	{
		return !gone_ && views_.get(id, NativeRunView.init).running;
	}

	void hostGone()
	{
		assert(!gone_);
		gone_ = true;
		foreach (watch; watches_.values)
		{
			watch.cancel();
			auto view = views_.get(watch.id, NativeRunView.init);
			watch.push(NativeRunView(false,
				view.running ? NativeRunOutcome.failed : view.outcome, true));
		}
	}

	Promise!void interruptThread(string threadId)
	{
		assert(views_[threadId].running);
		return interrupt_(threadId);
	}
}

package Promise!DriverHistory loadOpencodeChildHistory(OpencodeHttpClient client, SessionOutput output,
	string id, string delegate() windowStartId, const(bool[string]) delegate() reportedIds, const(bool[string]) delegate() liveIds)
{
	auto result = new Promise!DriverHistory;
	output.sequence({
		resolve().then({
			if (client.closed)
				throw new OpencodeHttpClosed;
			auto live = liveIds ? liveIds() : null;
			auto windowStart = windowStartId();
			auto reported = reportedIds();
			bool[string] before;
			foreach (recordId; reported.byKey)
				if (recordId !in live)
					before[recordId] = true;
			if (!windowStart.length && !before.length)
				return resolve(DriverHistory.init);
			auto published = reported.dup;
			return fetchSessionRecords(client, id).then((OwnedJSONFragment[] records) {
				auto translator = new OpencodeHistoryTranslator(true);
				TranslatedEvent[] rows;
				size_t prefix;
				if (windowStart.length)
				{
					foreach (record; records)
					{
						const recordId = readJsonDiscriminator(record.json, "id");
						enforce(recordId !in published,
							"OpenCode pre-window record was published live: " ~ recordId);
						rows ~= translator.translateRecord(record.json);
						stampTurnBoundary(rows);
						++prefix;
						if (recordId == windowStart)
							break;
					}
					enforce(prefix && readJsonDiscriminator(records[prefix - 1].json, "id") == windowStart,
						"OpenCode history lacks window start record: " ~ windowStart);
				}
				size_t end = prefix;
				foreach (record; records[prefix .. $])
				{
					auto recordId = readJsonDiscriminator(record.json, "id");
					auto translated = translator.translateRecord(record.json);
					if (recordId !in before && translated.length)
						break;
					before.remove(recordId);
					rows ~= translated;
					stampTurnBoundary(rows);
					++end;
				}
				if (end > prefix)
					enforce(idleMessageId(records[end - 1].json).length,
						"OpenCode history follows inside an execution at record: "
							~ readJsonDiscriminator(records[end - 1].json, "id"));
				foreach (recordId; before.byKey)
					throw new Exception("OpenCode previously published record lies outside history prefix: " ~ recordId);
				foreach (ref row; rows)
					assert(!row.turnBoundary.anchor.length);
				return DriverHistory(rows);
			});
		}).then(&result.fulfill, (Exception error) {
			if (isMissingSession(error, id))
				result.fulfill(DriverHistory(missingResource: true));
			else
				result.reject(error);
		}).ignoreResult();
	});
	return result;
}

/// History includes records through the start of the current live window,
/// at attach or the last committed CyDo revert, and reported records that
/// are not live in the reading generation.
package(cydo) final class OpencodeChildRoute : NativeHistoryMutationSession, PermissionPromptSession, LiveTurnSession,
	ToolAdmissionSession
{
	mixin ResourceSessionCallbacks;
	mixin OpencodeRouteIo;

	private string id_;
	private string windowStart_;
	private OpencodeSessionFold fold_;
	private SessionOutput output_;
	private ReadinessQueue readiness_;
	private SessionEnding ending_;
	private InputStateObserver state_;
	private OpencodeHttpClient delegate() client_;
	private bool delegate() ownerInputClosed_;
	private Promise!void delegate(string) interrupt_;
	private void delegate(string) fail_;
	private void delegate() onLeaseIdle_;
	private Promise!void leaseExited_;
	private void delegate(TranslatedEvent) sink_;
	private void delegate(string) liveTurn_;
	private void delegate(int) exited_;
	private bool[string] reported_;
	private bool detached_;
	private OpencodeSession owner_;
	private void delegate() nativeIdleChanged_;
	private bool lastNativeIdle_, lastNativeTreeIdle_;

	this(OpencodeSessionFold fold, string windowStart, SessionOutput output, OpencodeHttpClient delegate() client,
		bool delegate() ownerInputClosed, Promise!void delegate(string) interrupt,
		void delegate(string) fail, void delegate() onLeaseIdle, Promise!void leaseExited)
	{
		id_ = fold.sessionId;
		windowStart_ = windowStart;
		fold_ = fold;
		output_ = output;
		client_ = client;
		ownerInputClosed_ = ownerInputClosed;
		interrupt_ = interrupt;
		fail_ = fail;
		onLeaseIdle_ = onLeaseIdle;
		leaseExited_ = leaseExited;
		fold_.onPermissionAsked = &askPermission;
		fold_.onPermissionReplied = (const ref PermissionRepliedData request, string) {
			withdrawPermission(request.requestID);
		};
		readiness_.open();
	}

	package @property Promise!void leaseExited() { return leaseExited_; }

	private @property OpencodeHttpClient client() { return client_(); }
	private @property string path() { return "/api/session/" ~ id_; }
	private @property auto onLeaseIdle() { return onLeaseIdle_; }
	private @property bool permissionsAttached() { return !detached_; }
	private static string routeCorrelation(string correlation) { return correlation; }

	private void fail(string reason) { fail_(reason); }

	private void failRequest(Exception error, string raw)
	{
		import cydo.agent.drivers.opencode.server : OpencodeHttpClosed;
		if (!cast(OpencodeHttpClosed) error)
			fail(raw.length ? error.msg ~ " — " ~ raw : error.msg);
	}

	void observeAdmission(ref const EventScopeEnvelope event) { observeEcho(event); }

	bool dispatchNext()
	{
		if (inputClosed || posted_ || !queued_.length)
			return false;
		dispatchSubmission();
		return true;
	}

	void executionEnded()
	{
		foreach (request; permissions_.keys)
			withdrawPermission(request);
		if (abandoned_)
			abandoned_();
	}

	void publish(TranslatedEvent row, string recordId = null)
	{
		if (detached_)
			return;
		if (recordId.length && recordId !in reported_)
		{
			reported_[recordId] = true;
			if (liveTurn_)
				liveTurn_(recordId);
		}
		if (sink_)
		{
			markGatedStart(row);
			sink_(row);
		}
	}

	void closeInput(EndingCause cause, string reason = null)
	{
		if (ending_.begin(cause))
		{
			announceState();
			auto error = new Exception("OpenCode child input is closed");
			readiness_.close(error);
			rejectQueued(error);
			ending_.notify(reason);
		}
	}

	Promise!(OwnedJSONFragment[]) readNativeRecords(string id)
	{
		assert(id == id_);
		return owner_.readNativeRecords(id_);
	}

	Promise!DriverHistory readHistory(string id, const(bool[string]) delegate() liveIds)
	{
		assert(id == id_);
		return loadOpencodeChildHistory(client, output_, id, () => windowStart_, () => reported_, liveIds);
	}

	void bindNativeHistory(OpencodeSession owner) { owner_ = owner; }

	void restartWindowAfterRevert(string keptThrough)
	{
		windowStart_ = keptThrough;
		reported_ = null;
	}

	@property bool localSubmissionsIdle() { return posted_ is null && !queued_.length; }

	@property bool nativeHistoryIdle()
	{
		return !inputClosed && !fold_.inExecution && !fold_.hasOutstandingAdmissions
			&& localSubmissionsIdle && !permissions_.length;
	}

	@property bool nativeHistoryTreeIdle() { return owner_.nativeHistoryTreeIdle; }
	@property bool preservesPreUndoHistory() { return true; }
	@property void onNativeHistoryIdleChanged(void delegate() callback) { nativeIdleChanged_ = callback; }
	@property void onNativeUndoScopeChanged(void delegate() callback) {}

	void notifyNativeIdle(bool treeIdle)
	{
		const idle = nativeHistoryIdle;
		if (idle == lastNativeIdle_ && treeIdle == lastNativeTreeIdle_)
			return;
		lastNativeIdle_ = idle;
		lastNativeTreeIdle_ = treeIdle;
		state_.republish();
		if (nativeIdleChanged_)
			output_.afterHeld(nativeIdleChanged_);
	}

	Promise!string forkNative(string sessionId, HistoryBoundary boundary)
	{
		assert(sessionId == id_);
		return owner_.forkNative(id_, boundary);
	}

	Promise!void revertNative(HistoryBoundary boundary, bool files, string confirmedCut, void delegate() dispatched)
	{
		return owner_.revertNative(id_, boundary, files, confirmedCut, dispatched);
	}

	package void announceState() { state_.announce(inputState); }

	@property InputState inputState() { return inputClosed ? InputState.busy : InputState.ready; }
	@property InputState publishedInputState() { return state_.published; }
	@property bool modelChangeReady() { assert(false, "OpenCode child routes do not support live model changes"); }
	@property void onModelChangeReady(void delegate() callback) {}

	@property void onPublishedStateChanged(void delegate() callback) { state_.bind(inputState, callback); }
	Promise!ModelSpec setModel(ModelChange change) { assert(0, "OpenCode children have no model control"); }
	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content, string correlationId = null,
		bool isContextBootstrap = false, string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		if (inputClosed)
			return reject!AgentSubmissionReceipt(new Exception("OpenCode child input is closed"));
		return queueSubmission(content, correlationId, () => null, source);
	}
	void invalidatePendingSubmittedMessages() {}
	@property ImageInputCapability imageInputCapability() { return ImageInputCapability.accepts; }
	void interrupt() { interrupt_(id_).except(&failInterrupt).ignoreResult(); }
	private void failInterrupt(Exception error) { failRequest(error, null); }
	void signalScopeKill() { assert(0, "OpenCode children share the owner's process"); }
	bool kill() { assert(0, "OpenCode children share the owner's process"); }
	@property bool canKill() const { return false; }
	@property string pauseUnavailable() const { return "OpenCode children share the owner's process"; }
	void setFrozen(bool frozen) { assert(0, "OpenCode children share the owner's process"); }
	@property bool frozen() const { return false; }
	@property void onHeldReaped(void delegate() callback) {}
	@property void onReaped(void delegate() callback) {}
	@property string killScope() const { return null; }

	void end(EndMode mode)
	{
		if (detached_)
			return;
		detached_ = true;
		if (!ending_.begun)
			closeInput(EndingCause.requested);
		else
			announceState();
		if (auto submission = posted_)
		{
			posted_ = null;
			submission.receipt.reject(new Exception("Task exited"));
			output_.commit(submission.barrier);
			output_.whenIdle(onLeaseIdle);
		}
		permissions_ = null;
		if (exited_)
			exited_(0);
	}

	@property void onEnding(void delegate(EndingCause, string) callback) { ending_.handler = callback; }
	@property void onNativeSessionStarted(void delegate(string) callback) {}
	@property void onNativeSessionPersisted(void delegate(string) callback) {}
	@property void onOutput(void delegate(TranslatedEvent) callback) { sink_ = callback; }
	@property void onStderr(void delegate(string) callback) {}
	@property bool startupSettled() { return true; }
	@property string startupFailure() { return null; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure() { return Nullable!ExecFailure.init; }
	@property Nullable!MemoryKill memoryKill() { return Nullable!MemoryKill.init; }
	@property void onExit(void delegate(int) callback) { exited_ = callback; }
	private void delegate() abandoned_;
	@property void onToolCallsAbandoned(void delegate() callback) { abandoned_ = callback; }
	@property bool alive() { return !detached_; }
	@property bool inputClosed() { return ending_.begun || ownerInputClosed_(); }
	@property bool toolCallsSurviveStdinClose() { return true; }
	@property bool backgroundWorkObservable() { return true; }
	@property bool toolCallWaitUnbounded() { return true; }
	@property const(BackgroundWork)[] backgroundWork() { return fold_.backgroundWork(); }
	@property void onLiveTurn(void delegate(string) callback) { liveTurn_ = callback; }
}
