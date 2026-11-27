module cydo.agent.session_output;

import ae.net.asockets : onNextTick, socketManager;
import cydo.protocol : TranslatedEvent;

/// Publish in native order, holding the stream at a user echo until acceptance.
/// The App attaches its acceptance continuation directly to the driver promise
/// (see server/app.d). FIFO callSoon puts it ahead of the barrier commit, and
/// ae drains all next ticks before polling I/O, so later echoes pass through.
/// An event reaching the head without a sink is discarded. Held events use the
/// sink installed when they are released.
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
	}

	private void delegate(TranslatedEvent) sink_;
	private Entry[] held;

	@property void sink(void delegate(TranslatedEvent) handler)
	{
		sink_ = handler;
	}

	void publish(TranslatedEvent event)
	{
		publishEcho(null, event);
	}

	void publishEcho(Barrier barrier, TranslatedEvent event)
	{
		held ~= Entry(event, barrier);
		flush();
	}

	void commit(Barrier barrier)
	{
		// Fulfillment has queued the App's acceptance continuation first.
		onNextTick(socketManager, {
			assert(!barrier.committed);
			barrier.committed = true;
			flush();
		});
	}

	private void flush()
	{
		while (held.length > 0)
		{
			auto entry = held[0];
			if (entry.barrier && !entry.barrier.committed)
				return;
			held = held[1 .. $];
			if (sink_)
				sink_(entry.event);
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
