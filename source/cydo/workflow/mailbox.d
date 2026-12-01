module cydo.workflow.mailbox;

import ae.utils.promise : Promise, resolve;

package(cydo):

struct MailboxEvent
{
	enum Kind { batch, question, answer, failed }
	Kind kind;
	ulong batchId;
	int qid;
	string error;
	int answererTid;
}

struct Mailbox
{
	private ulong pushes_, parkedAt_ = ulong.max;
	@property ulong pushes() const { return pushes_; }
	@property bool parked() const { return parkedAt_ == pushes_; }

	MailboxEvent[] events;
	Promise!MailboxEvent[] waiters;

	void push(MailboxEvent event)
	{
		++pushes_;
		enqueue(event);
	}

	// A refusal parks only until a genuine push after the attempted sequence.
	void park(ulong attempted)
	{
		assert(attempted <= pushes_);
		parkedAt_ = attempted;
	}

	private void enqueue(MailboxEvent event)
	{
		if (waiters.length)
		{
			auto waiter = waiters[0];
			waiters = waiters[1 .. $];
			waiter.fulfill(event);
		}
		else
			events ~= event;
	}

	void putBack(MailboxEvent[] taken)
	{
		while (taken.length && hasWaiter)
		{
			enqueue(taken[0]);
			taken = taken[1 .. $];
		}
		events = taken ~ events;
	}

	Promise!MailboxEvent take()
	{
		if (events.length)
		{
			auto event = events[0];
			events = events[1 .. $];
			return resolve(event);
		}
		auto waiter = new Promise!MailboxEvent;
		waiters ~= waiter;
		return waiter;
	}

	bool remove(bool delegate(in MailboxEvent) pred)
	{
		MailboxEvent[] remaining;
		bool removed;
		foreach (event; events)
			if (pred(event)) removed = true;
			else remaining ~= event;
		events = remaining;
		return removed;
	}

	void release(Exception cause)
	{
		foreach (waiter; waiters)
			waiter.reject(cause);
		waiters = null;
	}

	bool hasWaiter() const { return waiters.length != 0; }
	bool empty() const { return events.length == 0; }
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	MailboxEvent.Kind[] kinds;
	mailbox.push(MailboxEvent(MailboxEvent.Kind.question));
	mailbox.push(MailboxEvent(MailboxEvent.Kind.batch));
	mailbox.take().then((MailboxEvent e) { kinds ~= e.kind; }).ignoreResult();
	mailbox.take().then((MailboxEvent e) { kinds ~= e.kind; }).ignoreResult();
	drainNextTicks();
	assert(kinds == [MailboxEvent.Kind.question, MailboxEvent.Kind.batch]);
	assert(mailbox.empty);
	auto first = mailbox.take();
	auto second = mailbox.take();
	first.then((MailboxEvent e) { kinds ~= e.kind; }).ignoreResult();
	second.then((MailboxEvent e) { kinds ~= e.kind; }).ignoreResult();
	mailbox.push(MailboxEvent(MailboxEvent.Kind.answer));
	mailbox.push(MailboxEvent(MailboxEvent.Kind.failed));
	drainNextTicks();
	assert(kinds[$ - 2 .. $] == [MailboxEvent.Kind.answer, MailboxEvent.Kind.failed]);
	bool rejectedFirst, rejectedSecond;
	mailbox.take().except((Exception e) { rejectedFirst = e.msg == "ended"; }).ignoreResult();
	mailbox.take().except((Exception e) { rejectedSecond = e.msg == "ended"; }).ignoreResult();
	mailbox.release(new Exception("ended"));
	drainNextTicks();
	assert(rejectedFirst && rejectedSecond && !mailbox.hasWaiter);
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
	mailbox.take().ignoreResult();
	mailbox.push(event);
	assert(!mailbox.parked);
	mailbox.park(attempted);
	assert(!mailbox.parked);
	mailbox.take().ignoreResult();
	bool received;
	mailbox.take().then((MailboxEvent taken) {
		assert(taken == event);
		received = true;
	}).ignoreResult();
	attempted = mailbox.pushes;
	mailbox.push(event);
	mailbox.park(attempted);
	assert(mailbox.empty && !mailbox.parked);
	drainNextTicks();
	assert(received);
	assertThrown!AssertError(mailbox.park(mailbox.pushes + 1));
}
