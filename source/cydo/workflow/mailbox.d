module cydo.workflow.mailbox;

import ae.utils.promise : Promise;
import std.typecons : Nullable;

package(cydo):

struct MailboxEvent
{
	enum Kind { batch, question, answer, failed }
	Kind kind;
	ulong batchId;
	int qid;
	string error;
	int answererTid;
	ulong seq;

	// Queue position is metadata rather than part of the event payload.
	bool opEquals(const MailboxEvent other) const
	{
		return this.tupleof[0 .. $ - 1] == other.tupleof[0 .. $ - 1];
	}
}

final class MailboxWaiter
{
	private bool delegate(in MailboxEvent) accepts;
	private Promise!void signal;
	private bool reserved;
	private Exception rejection_;
	@property Exception rejection() { return rejection_; }

	private this(bool delegate(in MailboxEvent) accepts)
	{
		this.accepts = accepts;
	}

	private void notify()
	{
		if (signal is null)
			return;
		auto armed = signal;
		signal = null;
		armed.fulfill();
	}

	Promise!void wake()
	{
		assert(signal is null && rejection is null);
		signal = new Promise!void;
		auto armed = signal;
		if (reserved)
			notify();
		return armed;
	}
}

struct Mailbox
{
	// A wake carries no payload. The entry stays here through invalidation
	// or withdrawal until its holder synchronously claims it.
	private struct Entry
	{
		MailboxEvent event;
		MailboxWaiter holder;
	}

	private ulong pushes_, parkedAt_ = ulong.max;
	@property ulong pushes() const { return pushes_; }
	@property bool parked() const { return parkedAt_ == pushes_; }

	private Entry[] entries_;
	private MailboxWaiter[] waiters_;
	private void delegate() onQueueChanged_;

	this(void delegate() onQueueChanged)
	{
		onQueueChanged_ = onQueueChanged;
	}

	@property auto events() const
	{
		import std.algorithm : map;
		return entries_.map!((ref const Entry entry) {
			MailboxEvent event = entry.event;
			return event;
		});
	}

	@property size_t freeCount() const
	{
		import std.algorithm : count;
		return entries_.count!(entry => entry.holder is null);
	}

	@property bool hasReservations() const { return freeCount != entries_.length; }

	private void queueChanged()
	{
		if (onQueueChanged_ !is null)
			onQueueChanged_();
	}

	MailboxEvent[] drain()
	{
		MailboxEvent[] drained;
		Entry[] reserved;
		foreach (entry; entries_)
			if (entry.holder is null)
				drained ~= entry.event;
			else
				reserved ~= entry;
		if (drained.length)
		{
			entries_ = reserved;
			queueChanged();
		}
		return drained;
	}

	void push(MailboxEvent event)
	{
		event.seq = ++pushes_;
		entries_ ~= Entry(event);
		reofferQueued();
		queueChanged();
	}

	// A refusal parks only until a genuine push after the attempted sequence.
	void park(ulong attempted)
	{
		assert(attempted <= pushes_);
		parkedAt_ = attempted;
	}

	void unpark()
	{
		parkedAt_ = ulong.max;
	}

	private void reofferQueued()
	{
		foreach (ref entry; entries_)
		{
			if (entry.holder !is null)
				continue;
			foreach (waiter; waiters_)
			{
				if (waiter.reserved || !waiter.accepts(entry.event))
					continue;
				entry.holder = waiter;
				waiter.reserved = true;
				waiter.notify();
				break;
			}
		}
	}

	void reoffer()
	{
		auto before = freeCount;
		reofferQueued();
		if (freeCount != before)
			queueChanged();
	}

	void putBack(MailboxEvent[] taken)
	{
		import std.algorithm : SwapStrategy, sort;
		import std.algorithm : map;
		import std.array : array;

		entries_ = taken.map!(event => Entry(event)).array ~ entries_;
		entries_.sort!((a, b) => a.event.seq < b.event.seq, SwapStrategy.stable);
		reofferQueued();
		queueChanged();
	}

	Nullable!MailboxEvent takeNow(bool delegate(in MailboxEvent) accepts)
	{
		foreach (i, ref entry; entries_)
		{
			if (entry.holder !is null || !accepts(entry.event))
				continue;
			auto event = entry.event;
			erase(i);
			queueChanged();
			return Nullable!MailboxEvent(event);
		}
		return Nullable!MailboxEvent.init;
	}

	MailboxWaiter register(bool delegate(in MailboxEvent) accepts)
	{
		auto waiter = new MailboxWaiter(accepts);
		waiters_ ~= waiter;
		reoffer();
		return waiter;
	}

	Nullable!MailboxEvent claim(MailboxWaiter waiter)
	{
		assert(waiter.rejection is null);
		if (!waiter.reserved)
			return Nullable!MailboxEvent.init;
		foreach (i, ref entry; entries_)
		{
			if (entry.holder !is waiter)
				continue;
			if (!waiter.accepts(entry.event))
			{
				entry.holder = null;
				waiter.reserved = false;
				reofferQueued();
				queueChanged();
				return Nullable!MailboxEvent.init;
			}
			auto event = entry.event;
			unregister(waiter);
			waiter.reserved = false;
			erase(i);
			queueChanged();
			return Nullable!MailboxEvent(event);
		}
		assert(false, "Mailbox waiter lost its reservation");
	}

	private void erase(size_t i)
	{
		entries_ = entries_[0 .. i] ~ entries_[i + 1 .. $];
	}

	private void unregister(MailboxWaiter waiter)
	{
		foreach (i, registered; waiters_)
			if (registered is waiter)
			{
				waiters_ = waiters_[0 .. i] ~ waiters_[i + 1 .. $];
				return;
			}
		assert(false, "Mailbox waiter is not registered");
	}

	void withdraw(MailboxWaiter waiter, Exception cause)
	{
		unregister(waiter);
		waiter.rejection_ = cause;
		waiter.notify();
		if (waiter.reserved)
		{
			foreach (ref entry; entries_)
				if (entry.holder is waiter)
				{
					entry.holder = null;
					waiter.reserved = false;
					reofferQueued();
					queueChanged();
					return;
				}
			assert(false, "Mailbox waiter lost its reservation");
		}
	}

	bool remove(bool delegate(in MailboxEvent) pred)
	{
		Entry[] remaining;
		foreach (entry; entries_)
		{
			if (!pred(entry.event))
				remaining ~= entry;
			else if (entry.holder !is null)
				entry.holder.reserved = false;
		}
		if (remaining.length == entries_.length)
			return false;
		entries_ = remaining;
		reofferQueued();
		queueChanged();
		return true;
	}

	bool hasWaiter() const { return waiters_.length != 0; }
	bool empty() const { return entries_.length == 0; }
}

version (unittest) import std.array : array;

version (unittest)
private MailboxWaiter record(ref Mailbox mailbox, bool delegate(in MailboxEvent) accepts,
	void delegate(MailboxEvent) receive)
{
	auto pending = &mailbox;
	auto waiter = pending.register(accepts);
	waiter.wake().then({
		if (waiter.rejection is null)
			receive(pending.claim(waiter).get);
	}).ignoreResult();
	return waiter;
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	bool delegate(in MailboxEvent) accepts = (in MailboxEvent e) => true;
	MailboxEvent.Kind[] kinds;
	mailbox.push(MailboxEvent(MailboxEvent.Kind.question));
	mailbox.push(MailboxEvent(MailboxEvent.Kind.batch));
	assert(mailbox.takeNow(accepts).get.kind == MailboxEvent.Kind.question);
	assert(mailbox.takeNow(accepts).get.kind == MailboxEvent.Kind.batch);
	assert(mailbox.empty);
	record(mailbox, accepts, (MailboxEvent e) { kinds ~= e.kind; });
	record(mailbox, accepts, (MailboxEvent e) { kinds ~= e.kind; });
	mailbox.push(MailboxEvent(MailboxEvent.Kind.answer));
	mailbox.push(MailboxEvent(MailboxEvent.Kind.failed));
	assert(mailbox.hasWaiter && mailbox.freeCount == 0 && mailbox.events.length == 2);
	drainNextTicks();
	assert(kinds == [MailboxEvent.Kind.answer, MailboxEvent.Kind.failed]);
	assert(mailbox.empty && !mailbox.hasWaiter);
}

@("Mailbox parking tracks pushes independently of queue contents")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.foundation.testing : drainNextTicks;

	Mailbox mailbox;
	auto event = MailboxEvent(MailboxEvent.Kind.question);
	auto attempted = mailbox.pushes;
	mailbox.park(attempted);
	assert(mailbox.parked);
	mailbox.putBack([event]);
	assert(mailbox.parked);
	assert(!mailbox.takeNow((in MailboxEvent e) => true).isNull);
	mailbox.push(event);
	assert(!mailbox.parked);
	mailbox.park(attempted);
	assert(!mailbox.parked);
	assert(!mailbox.takeNow((in MailboxEvent e) => true).isNull);
	bool received;
	record(mailbox, (in MailboxEvent e) => true, (MailboxEvent taken) {
		assert(taken == event);
		received = true;
	});
	attempted = mailbox.pushes;
	mailbox.push(event);
	mailbox.park(attempted);
	assert(mailbox.hasWaiter && mailbox.events.array == [event] && !mailbox.parked);
	drainNextTicks();
	assert(received);
	assertThrown!AssertError(mailbox.park(mailbox.pushes + 1));
}

@("Selective take leaves skipped questions in their original order")
unittest
{
	Mailbox mailbox;
	auto first = MailboxEvent(MailboxEvent.Kind.question, qid: 1);
	auto second = MailboxEvent(MailboxEvent.Kind.question, qid: 2);
	auto answer = MailboxEvent(MailboxEvent.Kind.answer, qid: 3);
	auto batch = MailboxEvent(MailboxEvent.Kind.batch, batchId: 1);
	foreach (event; [first, second, answer, batch])
		mailbox.push(event);
	auto taken = mailbox.takeNow((in MailboxEvent e) => e.kind != MailboxEvent.Kind.question);
	assert(taken.get == answer && mailbox.events.array == [first, second, batch]);
}

@("Push offers a question to the next waiter that accepts it")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	MailboxEvent[] first, second;
	record(mailbox, (in MailboxEvent e) => e.kind == MailboxEvent.Kind.answer, (MailboxEvent e) { first ~= e; });
	record(mailbox, (in MailboxEvent e) => true, (MailboxEvent e) { second ~= e; });
	auto question = MailboxEvent(MailboxEvent.Kind.question, qid: 1);
	mailbox.push(question);
	drainNextTicks();
	assert(first.length == 0 && second == [question] && mailbox.empty);
	auto answer = MailboxEvent(MailboxEvent.Kind.answer, qid: 2);
	mailbox.push(answer);
	drainNextTicks();
	assert(first == [answer] && !mailbox.hasWaiter);
}

@("Put-back offers accepted events and prepends the skipped ones in order")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	auto first = MailboxEvent(MailboxEvent.Kind.question, qid: 1);
	auto second = MailboxEvent(MailboxEvent.Kind.question, qid: 2);
	auto existing = MailboxEvent(MailboxEvent.Kind.question, qid: 3);
	auto answer = MailboxEvent(MailboxEvent.Kind.answer, qid: 4);
	MailboxEvent[] received;
	mailbox.push(existing);
	record(mailbox, (in MailboxEvent e) => e.kind == MailboxEvent.Kind.answer, (MailboxEvent e) { received ~= e; });
	mailbox.putBack([first, answer, second]);
	drainNextTicks();
	assert(received == [answer] && mailbox.events.array == [first, second, existing]);
}

@("An existing waiter stops taking questions when its input closes")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	bool writable = true;
	MailboxEvent[] received;
	record(mailbox, (in MailboxEvent e) => writable || e.kind != MailboxEvent.Kind.question, (MailboxEvent e) { received ~= e; });
	writable = false;
	auto question = MailboxEvent(MailboxEvent.Kind.question, qid: 1);
	auto failure = MailboxEvent(MailboxEvent.Kind.failed, qid: 2, error: "session ended");
	mailbox.push(question);
	mailbox.push(failure);
	drainNextTicks();
	assert(received == [failure] && mailbox.events.array == [question]);
}

@("Put-back restores push order across two waiters")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	MailboxEvent first, second;
	record(mailbox, (in MailboxEvent e) => true, (MailboxEvent e) { first = e; });
	record(mailbox, (in MailboxEvent e) => true, (MailboxEvent e) { second = e; });
	mailbox.push(MailboxEvent(MailboxEvent.Kind.question, qid: 1));
	mailbox.push(MailboxEvent(MailboxEvent.Kind.question, qid: 2));
	drainNextTicks();
	assert(first.qid == 1 && second.qid == 2 && mailbox.empty);
	mailbox.putBack([first]);
	mailbox.putBack([second]);
	assert(mailbox.events.length == 2 && mailbox.events[0].qid == 1 && mailbox.events[1].qid == 2,
		"Put-back reversed the original push order");
}

@("Withdraw wakes a pending waiter with its cause and leaves the next event queued")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	auto pending = mailbox.register((in MailboxEvent e) => true);
	auto cause = new Exception("withdrawn");
	Exception rejection;
	pending.wake().then({ rejection = pending.rejection; }).ignoreResult();

	mailbox.withdraw(pending, cause);
	assert(!mailbox.hasWaiter);
	auto event = MailboxEvent(MailboxEvent.Kind.answer, qid: 1);
	mailbox.push(event);
	drainNextTicks();
	assert(rejection is cause && mailbox.events.array == [event]);
}

@("Withdraw re-offers the reserved event to the next waiter")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	MailboxEvent[] received;
	auto first = record(mailbox, (in MailboxEvent e) => true, (MailboxEvent e) {
		assert(false, "Withdrawn waiter received its reservation");
	});
	record(mailbox, (in MailboxEvent e) => true, (MailboxEvent e) { received ~= e; });

	auto event = MailboxEvent(MailboxEvent.Kind.answer, qid: 1);
	mailbox.push(event);
	assert(mailbox.events.array == [event] && mailbox.freeCount == 0);
	mailbox.withdraw(first, new Exception("withdrawn"));
	assert(mailbox.hasWaiter && mailbox.events.array == [event] && mailbox.freeCount == 0);
	drainNextTicks();
	assert(received == [event] && mailbox.empty && !mailbox.hasWaiter);
}

@("Reoffer delivers a newly accepted batch and preserves the queued question's sequence")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	Mailbox mailbox;
	auto batch = MailboxEvent(MailboxEvent.Kind.batch, batchId: 1);
	auto question = MailboxEvent(MailboxEvent.Kind.question, qid: 2);
	mailbox.push(batch);
	mailbox.push(question);
	auto batchSeq = mailbox.events[0].seq;
	auto questionSeq = mailbox.events[1].seq;
	bool acceptsBatch;
	MailboxEvent[] received;
	record(mailbox, (in MailboxEvent event) => acceptsBatch && event == batch, (MailboxEvent event) { received ~= event; });
	assert(mailbox.hasWaiter);

	acceptsBatch = true;
	mailbox.reoffer();
	drainNextTicks();
	assert(received == [batch] && received[0].seq == batchSeq);
	assert(mailbox.events.array == [question] && mailbox.events[0].seq == questionSeq);
	assert(!mailbox.hasWaiter);
}
