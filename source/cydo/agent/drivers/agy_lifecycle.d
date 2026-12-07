module cydo.agent.drivers.agy_lifecycle;

import cydo.agent.session : EndMode;
import std.typecons : Nullable;

enum AgyPhase { leasing, handshake, opening, ready, closing, draining, exited, reaped }
enum AgyOp { create, resumeLoad, overlayLoad, startupConfig, prompt, liveConfig, close }
enum AgyStep { wait, continueOpening, dispatchPrompt, abandonLease, sendClose, closeInput }
enum AgyUpdateClass { metadata, replay, turnOutput, unsolicited }

struct AgyWorkerLifecycle
{
	private AgyPhase phase_;
	private Nullable!AgyOp op_;
	private Nullable!EndMode end_;
	private bool promptInterrupted_;

	@property AgyPhase phase() const { return phase_; }
	@property Nullable!AgyOp outstanding() const { return op_; }
	@property bool endRequested() const { return !end_.isNull; }

	@property bool finishingPrompt() const
	{
		return endRequested && end_.get == EndMode.finishTurn
			&& !op_.isNull && op_.get == AgyOp.prompt && !promptInterrupted_;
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
		case AgyOp.prompt, AgyOp.liveConfig:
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
			promptInterrupted_ = false;
	}

	void interruptPrompt()
	{
		promptInterrupted_ = !op_.isNull && op_.get == AgyOp.prompt;
	}

	void opened()
	{
		assert(phase_ == AgyPhase.opening && op_.isNull && !endRequested);
		phase_ = AgyPhase.ready;
	}

	bool requestEnd(EndMode mode)
	{
		assert(phase_ < AgyPhase.exited);
		if (!end_.isNull && mode <= end_.get)
			return false;
		end_ = mode;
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

	AgyUpdateClass classify(string kind) const
	{
		switch (kind)
		{
		case "session_info_update", "config_option_update", "available_commands_update", "usage_update":
			return AgyUpdateClass.metadata;
		default:
			if (!op_.isNull)
			{
				if (op_.get == AgyOp.resumeLoad)
					return AgyUpdateClass.replay;
				if (op_.get == AgyOp.prompt)
					return AgyUpdateClass.turnOutput;
			}
			return AgyUpdateClass.unsolicited;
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
			assert(worker.classify("tool_call") == (op == AgyOp.resumeLoad
				? AgyUpdateClass.replay : AgyUpdateClass.unsolicited));
			assert(worker.classify("usage_update") == AgyUpdateClass.metadata);
			worker.settle(op);
		}
		worker.opened();
		assert(worker.next(true, true, true) == dispatchPrompt);
		assert(worker.next(true, true, false) == wait);
		worker.begin(AgyOp.liveConfig);
		assert(worker.next(true, true, true) == wait);
		assert(worker.classify("agent_message_chunk") == AgyUpdateClass.unsolicited);
		worker.settle(AgyOp.liveConfig);
		worker.begin(AgyOp.prompt);
		assert(worker.classify("agent_message_chunk") == AgyUpdateClass.turnOutput);
		assert(worker.requestEnd(EndMode.finishTurn));
		assert(worker.requestEnd(EndMode.terminate));
		assert(!worker.requestEnd(EndMode.finishTurn));
		assert(worker.next(true, true, true) == wait);
		worker.settle(AgyOp.prompt);
		assertThrown!AssertError(worker.begin(AgyOp.liveConfig));
		assert(worker.next(true, true, false) == sendClose);
		assert(worker.next(true, false, false) == closeInput);
		worker.begin(AgyOp.close);
		assert(worker.classify("agent_message_chunk") == AgyUpdateClass.unsolicited);
		assert(worker.next(true, true, false) == wait);
		worker.settle(AgyOp.close);
		assert(worker.next(true, true, false) == closeInput);
		worker.processRetiring();
		assert(worker.next(true, false, false) == wait);
		worker.exited();
		worker.reaped();
		assert(worker.next(true, false, true) == wait);
	}
}
