module cydo.agent.drivers.agy_lifecycle;

import cydo.agent.session : EndMode;
import std.typecons : Nullable;

enum AgyPhase { leasing, handshake, opening, ready, closing, draining, exited, reaped }
enum AgyOp { create, resumeLoad, overlayLoad, startupConfig, prompt, liveConfig, close }
enum AgyStep { wait, continueOpening, dispatchPrompt, abandonLease, sendCancel, sendClose, closeInput }
enum AgyAdmission { metadata, replay, turnOutput, lateToolCompletion, consult, cancel, unsolicited, ignore }

struct AgyFrame
{
	enum Kind { update, permissionRequest }
	Kind kind;
	string updateKind;
	bool openToolCompletion;
}

bool isAgyMetadata(string kind)
{
	switch (kind)
	{
	case "session_info_update", "config_option_update", "available_commands_update", "usage_update":
		return true;
	default:
		return false;
	}
}

struct AgyPromptView
{
	uint seq;
	bool outstanding;
	bool cancelSent;

	@property uint settledThrough() const { return outstanding ? seq - 1 : seq; }
}

private struct AgyPromptState
{
	uint seq;
	bool outstanding;
	bool cancelSent;
	bool interrupted;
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
	private AgyPromptState prompt_;

	@property AgyPhase phase() const { return phase_; }
	@property Nullable!AgyOp outstanding() const { return op_; }
	@property bool endRequested() const { return !end_.isNull; }
	@property bool failed() const { return failed_; }

	@property AgyPromptView promptView() const
	{
		return AgyPromptView(prompt_.seq, prompt_.outstanding, prompt_.cancelSent);
	}

	@property bool admitsSubagentRoute() const
	{
		return !failed_ && (phase_ == AgyPhase.opening || phase_ == AgyPhase.ready)
			&& (!endRequested || (end_.get.mode == EndMode.finishTurn && !end_.get.started && prompt_.outstanding));
	}

	@property bool canLoadSubagent() const { return admitsSubagentRoute && phase_ == AgyPhase.ready; }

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
		case AgyOp.prompt, AgyOp.liveConfig:
			assert(phase_ == AgyPhase.ready && !endRequested);
			if (op == AgyOp.prompt)
			{
				++prompt_.seq;
				prompt_.outstanding = true;
			}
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
			prompt_ = AgyPromptState(prompt_.seq);
	}

	void interruptPrompt()
	{
		prompt_.interrupted = prompt_.outstanding;
	}

	void noteCancelSent()
	{
		assert(prompt_.outstanding);
		prompt_.cancelSent = true;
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
			&& (end_.get.mode != EndMode.finishTurn || op_.isNull || op_.get != AgyOp.prompt))
			return AgyStep.sendCancel;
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
		auto prompt = prompt_.outstanding;
		final switch (frame.kind)
		{
		case AgyFrame.Kind.permissionRequest:
			if (!prompt)
				return AgyAdmission.unsolicited;
			return prompt_.interrupted || (endRequested && end_.get.mode != EndMode.finishTurn)
				? AgyAdmission.cancel : AgyAdmission.consult;
		case AgyFrame.Kind.update:
			if (isAgyMetadata(frame.updateKind))
				return AgyAdmission.metadata;
			if (prompt)
				return AgyAdmission.turnOutput;
			if (!op_.isNull && op_.get == AgyOp.resumeLoad)
				return AgyAdmission.replay;
			if (frame.openToolCompletion)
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
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", false))
			== AgyAdmission.unsolicited);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "agent_message_chunk", false))
			== AgyAdmission.unsolicited);
		worker.begin(AgyOp.liveConfig);
		assert(worker.next(true, true, true) == wait);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", true))
			== AgyAdmission.lateToolCompletion);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "agent_message_chunk")) == AgyAdmission.unsolicited);
		worker.settle(AgyOp.liveConfig);
		worker.begin(AgyOp.prompt);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "agent_message_chunk")) == AgyAdmission.turnOutput);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.update, "tool_call_update", true)) == AgyAdmission.turnOutput);
		assert(worker.requestEnd(EndMode.finishTurn));
		assert(worker.requestEnd(EndMode.terminate));
		assert(!worker.requestEnd(EndMode.finishTurn));
		assert(worker.next(true, true, true) == sendCancel);
		worker.startShutdown();
		assert(worker.next(true, true, true) == wait);
		worker.settle(AgyOp.prompt);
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
	worker.begin(AgyOp.prompt);
	assert(worker.admit(permission) == AgyAdmission.consult);
	worker.requestEnd(EndMode.finishTurn);
	assert(worker.admit(permission) == AgyAdmission.consult);
	worker.interruptPrompt();
	assert(worker.admit(permission) == AgyAdmission.cancel);
	assert(worker.admit(update) == AgyAdmission.turnOutput);
	worker.settle(AgyOp.prompt);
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
	void assertAdmission(bool attach, bool load)
	{
		assert(worker.admitsSubagentRoute == attach);
		assert(worker.canLoadSubagent == load);
	}
	assertAdmission(false, false);
	worker.leaseGranted();
	assertAdmission(false, false);
	worker.handshakeDone();
	assertAdmission(true, false);
	worker.opened();
	assertAdmission(true, true);
	auto ready = worker;
	worker.begin(AgyOp.prompt);
	worker.requestEnd(EndMode.finishTurn);
	assertAdmission(true, true);
	worker.settle(AgyOp.prompt);
	assertAdmission(false, false);
	worker.startShutdown();
	worker.begin(AgyOp.close);
	assertAdmission(false, false);
	worker.settle(AgyOp.close);
	worker.processRetiring();
	assertAdmission(false, false);
	worker.exited();
	assertAdmission(false, false);
	worker.reaped();
	assertAdmission(false, false);

	foreach (mode; [EndMode.cancelTurn, EndMode.terminate])
	{
		worker = ready;
		worker.begin(AgyOp.prompt);
		worker.requestEnd(mode);
		assertAdmission(false, false);
		worker.startShutdown();
		assertAdmission(false, false);
	}

	worker = ready;
	worker.begin(AgyOp.prompt);
	worker.fail();
	assertAdmission(false, false);
}

@("Antigravity owns the prompt sequence and clears cancellation on settlement")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	AgyWorkerLifecycle worker;
	assert(worker.promptView == AgyPromptView.init && worker.promptView.settledThrough == 0);
	assertThrown!AssertError(worker.noteCancelSent());
	worker.leaseGranted();
	worker.handshakeDone();
	worker.opened();
	foreach (uint seq; [1u, 2u])
	{
		worker.begin(AgyOp.prompt);
		assert(worker.promptView == AgyPromptView(seq, true, false));
		assert(worker.promptView.settledThrough == seq - 1);
		assert(worker.admit(AgyFrame(AgyFrame.Kind.permissionRequest)) == AgyAdmission.consult);
		worker.interruptPrompt();
		worker.noteCancelSent();
		assert(worker.promptView == AgyPromptView(seq, true, true));
		assert(worker.admit(AgyFrame(AgyFrame.Kind.permissionRequest)) == AgyAdmission.cancel);
		worker.settle(AgyOp.prompt);
		assert(worker.promptView == AgyPromptView(seq));
		assert(worker.promptView.settledThrough == seq);
		assertThrown!AssertError(worker.noteCancelSent());
	}
}
