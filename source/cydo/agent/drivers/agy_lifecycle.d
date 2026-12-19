module cydo.agent.drivers.agy_lifecycle;

import cydo.agent.session : EndMode;
import std.typecons : Nullable;

enum AgyPhase { leasing, handshake, opening, ready, closing, draining, exited, reaped }
enum AgyOp { create, resumeLoad, overlayLoad, startupConfig, prompt, liveConfig, close }
enum AgyStep { wait, continueOpening, dispatchPrompt, steerPrompt, sendInterrupt, abandonLease, sendCancel, sendClose, closeInput }
enum AgyPromptReply { result, error, failed }
enum AgyPromptVerdict { handoff, completed, rejected, outOfOrder, failed }

struct AgyPromptOutcome
{
	AgyPromptVerdict verdict;
	bool steerSettled; // Reject the unaccepted steer receipt.
	bool settled; // The logical prompt op has settled.
}

enum AgyAdmission { metadata, replay, turnOutput, lateToolCompletion, consult, cancel, unsolicited, ignore }

struct AgyFrame
{
	enum Kind { update, permissionRequest }
	Kind kind;
	string updateKind;
	bool knownToolCompletion;
}

bool isAgyMetadata(string kind)
{
	switch (kind)
	{
	case "session_info_update", "config_option_update", "available_commands_update",
		"current_mode_update", "usage_update":
		return true;
	default:
		return false;
	}
}

bool startsAgyActivity(string kind)
{
	switch (kind)
	{
	case "tool_call", "agent_message_chunk", "agent_thought_chunk", "user_message_chunk":
		return true;
	default:
		return false;
	}
}

struct AgyWorkerLifecycle
{
	private AgyPhase phase_;
	private Nullable!AgyOp op_;
	private struct EndRequest
	{
		EndMode mode;
		bool started;
	}
	private Nullable!EndRequest end_;
	private bool failed_;
	private bool interrupted_;
	private Nullable!long owner_, steer_;
	private bool turnConfirmed_, ownerEchoed_, interruptOwed_, draining_;

	@property AgyPhase phase() const { return phase_; }
	@property Nullable!AgyOp outstanding() const { return op_; }
	@property bool endRequested() const { return !end_.isNull; }
	@property bool failed() const { return failed_; }

	@property bool admitsSubagentRoute() const
	{
		return !failed_ && (phase_ == AgyPhase.opening || phase_ == AgyPhase.ready)
			&& (!endRequested || (end_.get.mode == EndMode.finishTurn && !end_.get.started && op_ == AgyOp.prompt));
	}

	void leaseGranted()
	{
		assert(phase_ == AgyPhase.leasing && !endRequested);
		phase_ = AgyPhase.handshake;
	}

	void handshakeDone()
	{
		assert(phase_ == AgyPhase.handshake && !endRequested);
		phase_ = AgyPhase.opening;
	}

	void begin(AgyOp op)
	{
		assert(op_.isNull);
		final switch (op)
		{
		case AgyOp.create, AgyOp.resumeLoad, AgyOp.overlayLoad, AgyOp.startupConfig:
			assert(phase_ == AgyPhase.opening && !endRequested);
			break;
		case AgyOp.prompt:
			assert(false, "Use beginPrompt for prompt operations");
		case AgyOp.liveConfig:
			assert(phase_ == AgyPhase.ready && !endRequested);
			break;
		case AgyOp.close:
			assert((phase_ == AgyPhase.opening || phase_ == AgyPhase.ready) && endRequested);
			phase_ = AgyPhase.closing;
			break;
		}
		op_ = op;
	}

	void settle(AgyOp op)
	{
		assert(phase_ < AgyPhase.exited && !op_.isNull && op_.get == op);
		op_.nullify();
		if (op == AgyOp.prompt)
		{
			assert(owner_.isNull && steer_.isNull);
			interrupted_ = turnConfirmed_ = ownerEchoed_ = interruptOwed_ = draining_ = false;
		}
	}

	void beginPrompt(long id)
	{
		assert(phase_ == AgyPhase.ready && op_.isNull && !endRequested);
		op_ = AgyOp.prompt;
		owner_ = id;
		awaitTurnConfirmation();
	}

	void beginSteer(long id)
	{
		assert(next(true, true, true) == AgyStep.steerPrompt && !owner_.isNull && owner_ != id);
		steer_ = id;
	}

	AgyPromptOutcome promptReplied(long id, AgyPromptReply kind)
	{
		assert(op_ == AgyOp.prompt && (owner_ == id || steer_ == id));
		assert(!draining_ || kind == AgyPromptReply.failed);
		if (kind == AgyPromptReply.failed)
		{
			auto rejectSteer = !draining_ && !steer_.isNull;
			draining_ = true;
			if (steer_ == id)
				steer_.nullify();
			else
				owner_.nullify();
			auto settled = owner_.isNull && steer_.isNull;
			if (settled)
				settle(AgyOp.prompt);
			return AgyPromptOutcome(AgyPromptVerdict.failed, rejectSteer, settled);
		}
		if (steer_ == id)
		{
			steer_.nullify();
			return AgyPromptOutcome(kind == AgyPromptReply.error
				? AgyPromptVerdict.rejected : AgyPromptVerdict.outOfOrder, true);
		}
		if (!steer_.isNull)
		{
			owner_ = steer_;
			steer_.nullify();
			ownerEchoed_ = false;
			return AgyPromptOutcome(AgyPromptVerdict.handoff);
		}
		owner_.nullify();
		settle(AgyOp.prompt);
		return AgyPromptOutcome(AgyPromptVerdict.completed, false, true);
	}

	bool interruptPrompt()
	{
		interrupted_ = op_ == AgyOp.prompt;
		interruptOwed_ = interrupted_ && !steer_.isNull;
		return interruptOwed_;
	}

	void interruptSent()
	{
		assert(interruptOwed_ && steer_.isNull);
		interruptOwed_ = false;
	}

	void awaitTurnConfirmation()
	{
		assert(op_ == AgyOp.prompt);
		turnConfirmed_ = false;
	}

	bool confirmTurn()
	{
		assert(op_ == AgyOp.prompt && !failed_);
		if (turnConfirmed_)
			return false;
		turnConfirmed_ = true;
		return true;
	}

	@property bool admitsOwnerEcho() const
	{
		return op_ == AgyOp.prompt && steer_.isNull && !ownerEchoed_ && !failed_;
	}

	void ownerEchoed()
	{
		assert(admitsOwnerEcho);
		ownerEchoed_ = true;
	}

	void opened()
	{
		assert(phase_ == AgyPhase.opening && op_.isNull && !endRequested);
		phase_ = AgyPhase.ready;
	}

	bool requestEnd(EndMode mode)
	{
		assert(phase_ < AgyPhase.exited);
		if (end_.isNull)
			end_ = EndRequest(mode);
		else if (mode > end_.get.mode)
			end_.get.mode = mode;
		else
			return false;
		return true;
	}

	void startShutdown()
	{
		assert(endRequested && !end_.get.started);
		end_.get.started = true;
		interruptOwed_ = false;
	}

	bool fail()
	{
		assert(phase_ < AgyPhase.exited);
		if (failed_)
			return false;
		failed_ = true;
		requestEnd(EndMode.cancelTurn);
		return true;
	}

	void processRetiring()
	{
		assert(phase_ >= AgyPhase.handshake && phase_ <= AgyPhase.closing);
		phase_ = AgyPhase.draining;
	}

	void exited()
	{
		assert(phase_ < AgyPhase.exited && op_.isNull);
		phase_ = AgyPhase.exited;
	}

	void reaped()
	{
		assert(phase_ == AgyPhase.exited);
		phase_ = AgyPhase.reaped;
	}

	AgyStep next(bool bound, bool processWritable, bool promptsQueued) const
	{
		if ((phase_ == AgyPhase.opening || phase_ == AgyPhase.ready)
			&& endRequested && !end_.get.started && bound && processWritable
			&& (failed_ || steer_.isNull)
			&& (end_.get.mode != EndMode.finishTurn || op_.isNull || op_.get != AgyOp.prompt))
			return AgyStep.sendCancel;
		if (op_ == AgyOp.prompt && phase_ == AgyPhase.ready && bound && processWritable && !draining_)
		{
			if (interruptOwed_ && steer_.isNull)
				return AgyStep.sendInterrupt;
			if (turnConfirmed_ && steer_.isNull && !interrupted_ && !endRequested && promptsQueued)
				return AgyStep.steerPrompt;
		}
		if (!op_.isNull)
			return AgyStep.wait;
		final switch (phase_)
		{
		case AgyPhase.leasing:
			return endRequested ? AgyStep.abandonLease : AgyStep.wait;
		case AgyPhase.handshake:
			return endRequested ? AgyStep.closeInput : AgyStep.wait;
		case AgyPhase.opening, AgyPhase.ready:
			if (endRequested)
				return bound && processWritable ? AgyStep.sendClose : AgyStep.closeInput;
			if (phase_ == AgyPhase.opening)
				return AgyStep.continueOpening;
			return promptsQueued ? AgyStep.dispatchPrompt : AgyStep.wait;
		case AgyPhase.closing:
			return AgyStep.closeInput;
		case AgyPhase.draining, AgyPhase.exited, AgyPhase.reaped:
			return AgyStep.wait;
		}
	}

	AgyAdmission admit(AgyFrame frame) const
	{
		if (failed_)
			return AgyAdmission.ignore;
		auto prompt = op_ == AgyOp.prompt;
		final switch (frame.kind)
		{
		case AgyFrame.Kind.permissionRequest:
			if (!prompt)
				return AgyAdmission.unsolicited;
			return interrupted_ || (endRequested && end_.get.mode != EndMode.finishTurn)
				? AgyAdmission.cancel : AgyAdmission.consult;
		case AgyFrame.Kind.update:
			if (isAgyMetadata(frame.updateKind))
				return AgyAdmission.metadata;
			if (prompt)
				return AgyAdmission.turnOutput;
			if (!op_.isNull && op_.get == AgyOp.resumeLoad)
				return AgyAdmission.replay;
			if (frame.knownToolCompletion)
			{
				if (phase_ == AgyPhase.ready)
					return AgyAdmission.lateToolCompletion;
				if (phase_ >= AgyPhase.closing)
					return AgyAdmission.ignore;
			}
			return AgyAdmission.unsolicited;
		}
	}
}

@("Antigravity worker lifecycle chooses the next action and classifies updates")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	AgyWorkerLifecycle worker;
	with (AgyStep)
	{
		assert(worker.next(false, false, false) == wait);
		AgyWorkerLifecycle abandoned;
		assert(abandoned.requestEnd(EndMode.terminate));
		assert(abandoned.next(false, false, false) == abandonLease);
		abandoned.exited();
		abandoned.reaped();
		assertThrown!AssertError(abandoned.requestEnd(EndMode.terminate));
		assertThrown!AssertError(worker.reaped());

		worker.leaseGranted();
		AgyWorkerLifecycle stopped = worker;
		stopped.requestEnd(EndMode.finishTurn);
		assert(stopped.next(false, true, false) == closeInput);
		worker.handshakeDone();
		assert(worker.next(false, true, false) == continueOpening);
		assertThrown!AssertError(worker.begin(AgyOp.prompt));
		worker.begin(AgyOp.create);
		assert(worker.next(false, true, true) == wait);
		assertThrown!AssertError(worker.opened());
		assertThrown!AssertError(worker.begin(AgyOp.create));
		assertThrown!AssertError(worker.settle(AgyOp.resumeLoad));
		worker.settle(AgyOp.create);

		foreach (op; [AgyOp.resumeLoad, AgyOp.overlayLoad, AgyOp.startupConfig])
		{
			worker.begin(op);
			assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call")) == (op == AgyOp.resumeLoad
				? AgyAdmission.replay : AgyAdmission.unsolicited));
			assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "usage_update")) == AgyAdmission.metadata);
			worker.settle(op);
		}
		worker.opened();
		assert(worker.next(true, true, true) == dispatchPrompt);
		assert(worker.next(true, true, false) == wait);
		// Idle open-tool completion is admitted without starting a turn; other idle updates stay unsolicited.
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", true))
			== AgyAdmission.lateToolCompletion);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update"))
			== AgyAdmission.unsolicited);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "agent_message_chunk"))
			== AgyAdmission.unsolicited);
		worker.begin(AgyOp.liveConfig);
		assert(worker.next(true, true, true) == wait);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", true))
			== AgyAdmission.lateToolCompletion);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "agent_message_chunk")) == AgyAdmission.unsolicited);
		worker.settle(AgyOp.liveConfig);
		worker.beginPrompt(2);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "agent_message_chunk")) == AgyAdmission.turnOutput);
		foreach (known; [false, true])
			assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", known))
				== AgyAdmission.turnOutput);
		assert(worker.requestEnd(EndMode.finishTurn));
		assert(worker.requestEnd(EndMode.terminate));
		assert(!worker.requestEnd(EndMode.finishTurn));
		assert(worker.next(true, true, true) == sendCancel);
		worker.startShutdown();
		assert(worker.next(true, true, true) == wait);
		worker.promptReplied(2, AgyPromptReply.result);
		assertThrown!AssertError(worker.begin(AgyOp.liveConfig));
		assert(worker.next(true, true, false) == sendClose);
		assert(worker.next(true, false, false) == closeInput);
		worker.begin(AgyOp.close);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", true)) == AgyAdmission.ignore);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "agent_message_chunk")) == AgyAdmission.unsolicited);
		assert(worker.next(true, true, false) == wait);
		worker.settle(AgyOp.close);
		assert(worker.next(true, true, false) == closeInput);
		worker.processRetiring();
		// Buffered completion after close reply while draining (and after exit) stays ignored.
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", true)) == AgyAdmission.ignore);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "agent_message_chunk")) == AgyAdmission.unsolicited);
		assert(worker.next(true, false, false) == wait);
		worker.exited();
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", true)) == AgyAdmission.ignore);
		worker.reaped();
		assert(worker.next(true, false, true) == wait);
	}
}

@("Antigravity admits permission requests only in an outstanding prompt")
unittest
{
	auto permission = AgyFrame(AgyFrame.Kind.permissionRequest);
	auto update = AgyFrame(AgyFrame.Kind.update, "tool_call");
	AgyWorkerLifecycle worker;
	assert(worker.admit(permission) == AgyAdmission.unsolicited);
	worker.leaseGranted();
	assert(worker.admit(permission) == AgyAdmission.unsolicited);
	worker.handshakeDone();
	foreach (op; [AgyOp.create, AgyOp.resumeLoad, AgyOp.overlayLoad, AgyOp.startupConfig])
	{
		worker.begin(op);
		assert(worker.admit(permission) == AgyAdmission.unsolicited);
		assert(worker.admit(update) == (op == AgyOp.resumeLoad ? AgyAdmission.replay : AgyAdmission.unsolicited));
		worker.settle(op);
	}
	worker.opened();
	assert(worker.admit(permission) == AgyAdmission.unsolicited);
	worker.begin(AgyOp.liveConfig);
	assert(worker.admit(permission) == AgyAdmission.unsolicited);
	worker.settle(AgyOp.liveConfig);
	worker.beginPrompt(2);
	assert(worker.admit(permission) == AgyAdmission.consult);
	worker.requestEnd(EndMode.finishTurn);
	assert(worker.admit(permission) == AgyAdmission.consult);
	worker.interruptPrompt();
	assert(worker.admit(permission) == AgyAdmission.cancel);
	assert(worker.admit(update) == AgyAdmission.turnOutput);
	worker.promptReplied(2, AgyPromptReply.result);
	worker.begin(AgyOp.close);
	assert(worker.admit(permission) == AgyAdmission.unsolicited);
	assert(worker.fail() && worker.failed && !worker.fail());
	assert(worker.admit(permission) == AgyAdmission.ignore);
	assert(worker.admit(update) == AgyAdmission.ignore);
}

@("Antigravity admits new routes while opening or finishing an outstanding prompt")
unittest
{
	AgyWorkerLifecycle worker;
	void assertAdmission(bool attach)
	{
		assert(worker.admitsSubagentRoute == attach);
	}
	assertAdmission(false);
	worker.leaseGranted();
	assertAdmission(false);
	worker.handshakeDone();
	assertAdmission(true);
	worker.opened();
	assertAdmission(true);
	auto ready = worker;
	worker.beginPrompt(2);
	worker.requestEnd(EndMode.finishTurn);
	assertAdmission(true);
	worker.promptReplied(2, AgyPromptReply.result);
	assertAdmission(false);
	worker.startShutdown();
	worker.begin(AgyOp.close);
	assertAdmission(false);
	worker.settle(AgyOp.close);
	worker.processRetiring();
	assertAdmission(false);
	worker.exited();
	assertAdmission(false);
	worker.reaped();
	assertAdmission(false);

	foreach (mode; [EndMode.cancelTurn, EndMode.terminate])
	{
		worker = ready;
		worker.beginPrompt(2);
		worker.requestEnd(mode);
		assertAdmission(false);
		worker.startShutdown();
		assertAdmission(false);
	}

	worker = ready;
	worker.beginPrompt(2);
	worker.fail();
	assertAdmission(false);
}

@("Antigravity clears prompt interruption on settlement")
unittest
{
	AgyWorkerLifecycle worker;
	worker.leaseGranted();
	worker.handshakeDone();
	worker.opened();
	auto permission = AgyFrame(AgyFrame.Kind.permissionRequest);
	foreach (_; 0 .. 2)
	{
		worker.beginPrompt(2);
		assert(worker.admit(permission) == AgyAdmission.consult);
		worker.interruptPrompt();
		assert(worker.admit(permission) == AgyAdmission.cancel);
		worker.promptReplied(2, AgyPromptReply.result);
		assert(worker.admit(permission) == AgyAdmission.unsolicited);
	}
}

@("Antigravity steers only a confirmed running prompt with room for one steer")
unittest
{
	auto worker = AgyWorkerLifecycle.init;
	assert(worker.next(true, true, true) != AgyStep.steerPrompt);
	worker.leaseGranted();
	worker.handshakeDone();
	worker.opened();
	assert(worker.next(true, true, true) == AgyStep.dispatchPrompt);
	worker.begin(AgyOp.liveConfig);
	assert(worker.next(true, true, true) == AgyStep.wait);
	worker.settle(AgyOp.liveConfig);
	worker.beginPrompt(2);
	assert(worker.next(true, true, true) == AgyStep.wait);
	assert(worker.confirmTurn());
	assert(!worker.confirmTurn());
	assert(worker.next(true, true, true) == AgyStep.steerPrompt);
	assert(worker.next(false, true, true) == AgyStep.wait);
	assert(worker.next(true, false, true) == AgyStep.wait);
	assert(worker.next(true, true, false) == AgyStep.wait);
	auto running = worker;
	worker.interruptPrompt();
	assert(worker.next(true, true, true) == AgyStep.wait);
	worker = running;
	worker.requestEnd(EndMode.finishTurn);
	assert(worker.next(true, true, true) == AgyStep.wait);
	worker = running;
	worker.fail();
	assert(worker.next(true, true, true) == AgyStep.sendCancel);
	worker = running;
	worker.beginSteer(3);
	assert(worker.next(true, true, true) == AgyStep.wait);
	worker.promptReplied(3, AgyPromptReply.failed);
	assert(worker.next(true, true, true) == AgyStep.wait);
}

@("Antigravity classifies prompt replies and admits one echo per owner")
unittest
{
	AgyWorkerLifecycle worker;
	worker.leaseGranted();
	worker.handshakeDone();
	worker.opened();
	assert(!worker.admitsOwnerEcho);
	worker.beginPrompt(2);
	assert(worker.admitsOwnerEcho);
	worker.ownerEchoed();
	assert(!worker.admitsOwnerEcho);
	worker.confirmTurn();
	worker.beginSteer(3);
	assert(!worker.admitsOwnerEcho);
	assert(worker.promptReplied(2, AgyPromptReply.result) == AgyPromptOutcome(AgyPromptVerdict.handoff));
	assert(worker.admitsOwnerEcho);
	worker.beginSteer(4);
	assert(worker.promptReplied(4, AgyPromptReply.error) == AgyPromptOutcome(AgyPromptVerdict.rejected, true));
	assert(worker.next(true, true, true) == AgyStep.steerPrompt);
	worker.beginSteer(5);
	assert(worker.promptReplied(5, AgyPromptReply.result) == AgyPromptOutcome(AgyPromptVerdict.outOfOrder, true));
	worker.beginSteer(6);
	assert(worker.promptReplied(3, AgyPromptReply.error) == AgyPromptOutcome(AgyPromptVerdict.handoff));
	assert(worker.promptReplied(6, AgyPromptReply.result) == AgyPromptOutcome(AgyPromptVerdict.completed, false, true));
	assert(worker.outstanding.isNull && !worker.admitsOwnerEcho);
	worker.beginPrompt(7);
	worker.fail();
	assert(!worker.admitsOwnerEcho);
}

@("Antigravity drains failed prompt replies once in either order")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	AgyWorkerLifecycle worker;
	worker.leaseGranted();
	worker.handshakeDone();
	worker.opened();
	worker.beginPrompt(2);
	worker.confirmTurn();
	worker.beginSteer(3);
	foreach (promoted; [false, true])
	{
		auto active = worker;
		long owner = 2, steer = 3;
		if (promoted)
		{
			active.promptReplied(owner, AgyPromptReply.result);
			owner = steer;
			steer++;
			active.beginSteer(steer);
		}
		foreach (ownerFirst; [false, true])
		{
			auto draining = active;
			auto first = ownerFirst ? owner : steer;
			auto last = ownerFirst ? steer : owner;
			assertThrown!AssertError(draining.promptReplied(999, AgyPromptReply.failed));
			assert(draining.promptReplied(first, AgyPromptReply.failed) == AgyPromptOutcome(AgyPromptVerdict.failed, true));
			assertThrown!AssertError(draining.promptReplied(last, AgyPromptReply.result));
			assertThrown!AssertError(draining.promptReplied(last, AgyPromptReply.error));
			assert(draining.promptReplied(last, AgyPromptReply.failed) == AgyPromptOutcome(AgyPromptVerdict.failed, false, true));
			assert(draining.outstanding.isNull);
		}
	}
	worker.promptReplied(2, AgyPromptReply.result);
	assert(worker.promptReplied(3, AgyPromptReply.failed) == AgyPromptOutcome(AgyPromptVerdict.failed, false, true));
}

@("Antigravity defers Stop and End across an unaccepted steer")
unittest
{
	AgyWorkerLifecycle worker;
	worker.leaseGranted();
	worker.handshakeDone();
	worker.opened();
	worker.beginPrompt(2);
	assert(!worker.interruptPrompt());
	worker.promptReplied(2, AgyPromptReply.result);
	worker.beginPrompt(3);
	worker.confirmTurn();
	worker.beginSteer(4);
	foreach (handoff; [false, true])
	{
		auto stopped = worker;
		assert(stopped.interruptPrompt());
		assert(stopped.next(true, true, true) == AgyStep.wait);
		stopped.promptReplied(handoff ? 3 : 4, handoff ? AgyPromptReply.result : AgyPromptReply.error);
		assert(stopped.next(true, true, true) == AgyStep.sendInterrupt);
		stopped.interruptSent();
		assert(stopped.next(true, true, true) == AgyStep.wait);
		stopped.promptReplied(handoff ? 4 : 3, AgyPromptReply.result);
		assert(stopped.next(true, true, true) == AgyStep.dispatchPrompt);
	}
	foreach (mode; [EndMode.cancelTurn, EndMode.terminate])
	{
		auto ending = worker;
		ending.interruptPrompt();
		ending.requestEnd(mode);
		assert(ending.next(true, true, true) == AgyStep.wait);
		ending.promptReplied(3, AgyPromptReply.result);
		assert(ending.next(true, true, true) == AgyStep.sendCancel);
		ending.startShutdown();
		assert(ending.next(true, true, true) == AgyStep.wait);
	}
	worker.fail();
	assert(worker.next(true, true, true) == AgyStep.sendCancel);
}
