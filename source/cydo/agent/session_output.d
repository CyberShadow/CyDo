module cydo.agent.session_output;

import ae.net.asockets : onNextTick, socketManager;
import ae.utils.vec : Vec;
import cydo.protocol : TranslatedEvent;

/// Publish in native order, holding the stream until submission acceptance.
/// The App attaches its acceptance continuation directly to the driver promise
/// (see server/app.d). FIFO callSoon puts it ahead of the barrier commit, and
/// ae drains all next ticks before polling I/O, so later echoes pass through.
/// Hold a submission's barrier when fulfilling its receipt, then commit it.
/// Sequence driver-detected endings through afterHeld so the App commits
/// earlier receipts before observing the ending.
/// An event reaching the head without a sink is discarded. Held events use the
/// sink installed when they are released.
/// Events use publish or publishEcho. Positional effects use afterHeld, and
/// effects that read driver state use whenIdle. Native frame folding uses
/// sequence. Plain afterHeld nesting appends behind the queued tail.
/// Delivery is non-reentrant.
package(cydo.agent) final class SessionOutput
{
	static final class Barrier
	{
		private bool committed;
	}

	private struct Entry
	{
		TranslatedEvent event;
		Barrier barrier;
		void delegate() action;
	}

	private void delegate(TranslatedEvent) sink_;
	private Vec!Entry held;
	private Vec!(void delegate()) steps_;
	private bool stepArmed_;
	private bool flushing_;
	private void delegate() idleAction_;
	void delegate() onHoldChanged;
	/// Resample readiness after the outer flush, even if a driver sampled
	/// the queue while it was draining and its final held status is unchanged.
	void delegate() onQueueSettled;

	@property bool hasHeldOutput() const
	{
		return held.length != 0;
	}

	@property void sink(void delegate(TranslatedEvent) handler)
	{
		sink_ = handler;
	}

	void publish(TranslatedEvent event)
	{
		publishEcho(null, event);
	}

	/// Queue diagnostics and their echo before the sink can re-enter.
	void publishEcho(Barrier barrier, TranslatedEvent event, TranslatedEvent[] diagnostics = null)
	{
		auto wasHeld = hasHeldOutput;
		scope (exit) notifyHoldChange(wasHeld);
		foreach (diagnostic; diagnostics)
			held ~= Entry(diagnostic, null);
		held ~= Entry(event, barrier);
		flush();
	}

	void hold(Barrier barrier)
	{
		auto wasHeld = hasHeldOutput;
		held ~= Entry(TranslatedEvent.init, barrier, () {});
		notifyHoldChange(wasHeld);
		if (!flushing_ && onQueueSettled)
			onQueueSettled();
	}

	void afterHeld(void delegate() action)
	{
		held ~= Entry(TranslatedEvent.init, null, action);
		flush();
	}

	/// Deliver an event produced by an afterHeld action at that action's
	/// position, before the next queued entry can change the sink's owner.
	void publishInAction(TranslatedEvent event)
	{
		assert(flushing_);
		if (sink_)
			sink_(event);
	}

	@property bool idle() const { return !flushing_ && !hasHeldOutput; }

	/// Run after earlier sequenced output reaches the sink and all holds commit.
	void sequence(void delegate() step)
	{
		steps_ ~= step;
		if (!stepArmed_)
		{
			stepArmed_ = true;
			held ~= Entry(TranslatedEvent.init, null, &runStep);
		}
		flush();
	}

	private void runStep()
	{
		foreach (entry; held[])
		{
			if (entry.barrier && !entry.barrier.committed)
			{
				held ~= Entry(TranslatedEvent.init, null, &runStep);
				return;
			}
		}
		auto step = steps_[0];
		steps_.popFront();
		step();
		stepArmed_ = steps_.length != 0;
		if (stepArmed_)
			held ~= Entry(TranslatedEvent.init, null, &runStep);
	}

	/// Run once everything published has been delivered and the App has
	/// returned from its handlers. Multiple requests for the same action coalesce.
	void whenIdle(void delegate() action)
	{
		if (idle)
			return action();
		assert(idleAction_ is null || idleAction_ == action,
			"SessionOutput coalesces a single idle action");
		idleAction_ = action;
	}

	void commit(Barrier barrier)
	{
		// Fulfillment has queued the App's acceptance continuation first.
		onNextTick(socketManager, {
			auto wasHeld = hasHeldOutput;
			scope (exit) notifyHoldChange(wasHeld);
			assert(!barrier.committed);
			barrier.committed = true;
			flush();
		});
	}

	private void notifyHoldChange(bool wasHeld)
	{
		if (onHoldChanged && wasHeld != hasHeldOutput)
			onHoldChanged();
	}

	private void flush()
	{
		if (flushing_)
			return;
		scope (exit)
			if (onQueueSettled)
				onQueueSettled();
		{
			flushing_ = true;
			scope (exit) flushing_ = false;
			while (held.length > 0)
			{
				auto entry = held[0];
				if (entry.barrier && !entry.barrier.committed)
					return;
				held.popFront();
				if (entry.action)
					entry.action();
				else if (sink_)
					sink_(entry.event);
			}
		}
		if (held.length == 0 && idleAction_ !is null)
		{
			auto action = idleAction_;
			idleAction_ = null;
			action();
		}
	}
}

unittest // Unblocked output reaches the sink synchronously.
{
	auto output = new SessionOutput;
	string[] observed;
	output.sink = (event) { observed ~= event.translated; };

	output.publish(TranslatedEvent("ordinary", null));
	assert(observed == ["ordinary"]);
}

unittest // Output released without a sink is discarded.
{
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;
	output.publish(TranslatedEvent("ordinary without sink", null));
	output.publishEcho(barrier, TranslatedEvent("echo without sink", null));
	output.publish(TranslatedEvent("tail without sink", null));
	output.commit(barrier);
	drainNextTicks();

	string[] observed;
	output.sink = (event) { observed ~= event.translated; };
	output.publish(TranslatedEvent("ordinary with sink", null));
	assert(observed == ["ordinary with sink"]);
}

unittest // An early echo holds the tail until the commit tick.
{
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;
	string[] observed;
	output.sink = (event) { observed ~= event.translated; };

	output.publishEcho(barrier, TranslatedEvent("echo", null));
	output.publish(TranslatedEvent("tool start", null));
	output.publish(TranslatedEvent("tool result", null));
	assert(observed.length == 0);

	output.commit(barrier);
	assert(observed.length == 0);
	drainNextTicks();
	assert(observed == ["echo", "tool start", "tool result"]);
}

unittest // Committing B first cannot release output held by A.
{
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrierA = new SessionOutput.Barrier;
	auto barrierB = new SessionOutput.Barrier;
	string[] observed;
	output.sink = (event) { observed ~= event.translated; };

	output.publishEcho(barrierA, TranslatedEvent("echo A", null));
	output.publish(TranslatedEvent("tail A", null));
	output.publishEcho(barrierB, TranslatedEvent("echo B", null));
	output.publish(TranslatedEvent("tail B", null));

	output.commit(barrierB);
	drainNextTicks();
	assert(observed.length == 0);

	output.commit(barrierA);
	drainNextTicks();
	assert(observed == ["echo A", "tail A", "echo B", "tail B"]);
}

unittest // A second commit of the same barrier is an invariant violation.
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;

	output.commit(barrier);
	drainNextTicks();

	output.commit(barrier);
	assertThrown!AssertError(drainNextTicks());
}

unittest // A reentrant publish follows the entries already waiting.
{
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;
	string[] observed;
	output.sink = (event) {
		observed ~= event.translated;
		if (observed.length == 1)
			output.publish(TranslatedEvent("reentrant", null));
	};

	output.publishEcho(barrier, TranslatedEvent("echo", null));
	output.publish(TranslatedEvent("queued tail", null));
	output.commit(barrier);
	drainNextTicks();
	assert(observed == ["echo", "queued tail", "reentrant"]);
}

unittest // An exit notification passes through when no output is held.
{
	auto output = new SessionOutput;
	bool exited;
	output.afterHeld(() { exited = true; });
	assert(exited);
}

unittest // An exit notification waits for every earlier barrier and event.
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (barrierCount; [1, 2])
	{
		auto output = new SessionOutput;
		auto first = new SessionOutput.Barrier;
		string[] observed;
		output.sink = (event) { observed ~= event.translated; };
		output.publishEcho(first, TranslatedEvent("first echo", null));
		output.publish(TranslatedEvent("tail", null));
		auto expected = ["first echo", "tail"];
		SessionOutput.Barrier second;
		if (barrierCount == 2)
		{
			second = new SessionOutput.Barrier;
			output.publishEcho(second, TranslatedEvent("second echo", null));
		}
		output.afterHeld(() { observed ~= "exit"; });
		assert(observed.length == 0);

		output.commit(first);
		drainNextTicks();
		if (second)
		{
			assert(observed == expected);
			output.commit(second);
			drainNextTicks();
			expected ~= "second echo";
		}
		assert(observed == expected ~ "exit");
	}
}

unittest // Output and actions enqueued by a held action follow the queued tail.
{
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;
	string[] order;
	output.sink = (event) { order ~= event.translated; };
	output.publishEcho(barrier, TranslatedEvent("echo", null));
	output.afterHeld(() {
		order ~= "action";
		output.publish(TranslatedEvent("nested event", null));
		output.afterHeld(() { order ~= "nested action"; });
	});
	output.publish(TranslatedEvent("tail event", null));
	output.afterHeld(() { order ~= "tail action"; });
	assert(order.length == 0, toJson(order));

	output.commit(barrier);
	drainNextTicks();
	assert(order == ["echo", "action", "tail event", "tail action",
		"nested event", "nested action"], toJson(order));
}

unittest // A nested publish waits for the action to return.
{
	import cydo.foundation.json : toJson;

	auto output = new SessionOutput;
	string[] order;
	output.sink = (event) { order ~= event.translated; };

	output.afterHeld(() {
		order ~= "action";
		output.publish(TranslatedEvent("nested", null));
		order ~= "after";
	});
	assert(order == ["action", "after", "nested"], toJson(order));
}

unittest // An idle action runs before whenIdle returns.
{
	auto output = new SessionOutput;
	bool ran;

	output.whenIdle(() { ran = true; });
	assert(ran);
}

unittest // Output queued after an idle request still runs before it.
{
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;
	string[] order;
	output.sink = (event) { order ~= event.translated; };

	output.publishEcho(barrier, TranslatedEvent("echo", null));
	output.whenIdle(() { order ~= "idle"; });
	output.publish(TranslatedEvent("later", null));
	assert(order.length == 0, toJson(order));

	output.commit(barrier);
	drainNextTicks();
	assert(order == ["echo", "later", "idle"], toJson(order));
}

unittest // Repeated requests run once after both barriers commit.
{
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto first = new SessionOutput.Barrier;
	auto second = new SessionOutput.Barrier;
	string[] order;
	output.sink = (event) { order ~= event.translated; };
	void delegate() idle = () { order ~= "idle"; };

	output.publishEcho(first, TranslatedEvent("first", null));
	output.whenIdle(idle);
	output.publishEcho(second, TranslatedEvent("second", null));
	output.whenIdle(idle);

	output.commit(second);
	drainNextTicks();
	assert(order.length == 0, toJson(order));

	output.commit(first);
	drainNextTicks();
	assert(order == ["first", "second", "idle"], toJson(order));
}

unittest // A sink requesting an idle action returns before the action runs.
{
	import cydo.foundation.json : toJson;

	auto output = new SessionOutput;
	string[] order;
	output.sink = (event) {
		output.whenIdle(() { order ~= "idle"; });
		order ~= "sink-end";
	};

	output.publish(TranslatedEvent("event", null));
	assert(order == ["sink-end", "idle"], toJson(order));
}

version (unittest) void releaseTestTurnResult(void delegate(TranslatedEvent) sink,
	TranslatedEvent result, void delegate() accept)
{
	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;
	output.sink = sink;
	output.hold(barrier);
	output.publish(result);
	accept();
	output.commit(barrier);
}

@("Sequenced steps deliver each step's rows before the next step")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;
	string[] order;
	output.sink = (event) { order ~= event.translated; };
	output.hold(barrier);
	output.sequence({
		order ~= "A";
		output.publish(TranslatedEvent("row A", null));
	});
	output.sequence({
		assert(order == ["A", "row A"]);
		order ~= "B";
		output.publish(TranslatedEvent("row B", null));
	});
	assert(!order.length);
	output.commit(barrier);
	drainNextTicks();
	assert(order == ["A", "row A", "B", "row B"]);
}

@("A sequenced step waits behind a barrier added after it")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto echo = new SessionOutput.Barrier;
	auto pause = new SessionOutput.Barrier;
	bool ran;
	output.hold(echo);
	output.sequence({ ran = true; });
	output.hold(pause);
	output.commit(echo);
	drainNextTicks();
	assert(!ran && output.hasHeldOutput);
	output.commit(pause);
	drainNextTicks();
	assert(ran && !output.hasHeldOutput);
}

@("An unheld sequenced step delivers output synchronously")
unittest
{
	auto output = new SessionOutput;
	string observed;
	output.sink = (event) { observed = event.translated; };
	output.sequence({ output.publish(TranslatedEvent("row", null)); });
	assert(observed == "row");
}

@("Idle follows the last row of reentrant sequenced steps")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto output = new SessionOutput;
	auto barrier = new SessionOutput.Barrier;
	string[] order;
	output.sink = (event) { order ~= event.translated; };
	output.hold(barrier);
	output.sequence({
		output.sequence({ output.publish(TranslatedEvent("row B", null)); });
		output.publish(TranslatedEvent("row A", null));
	});
	output.whenIdle({ order ~= "idle"; });
	output.commit(barrier);
	drainNextTicks();
	assert(order == ["row A", "row B", "idle"]);
}
