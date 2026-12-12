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
	ulong seq;

	// Queue position is metadata rather than part of the event payload.
	bool opEquals(const MailboxEvent other) const
	{
		return this.tupleof[0 .. $ - 1] == other.tupleof[0 .. $ - 1];
	}
}

struct Mailbox
{
	private ulong pushes_, parkedAt_ = ulong.max;
	@property ulong pushes() const { return pushes_; }
	@property bool parked() const { return parkedAt_ == pushes_; }

	private MailboxEvent[] events_;
	private void delegate() onQueueChanged_;

	this(void delegate() onQueueChanged)
	{
		onQueueChanged_ = onQueueChanged;
	}

	@property inout(MailboxEvent)[] events() inout { return events_; }

	private void setEvents(MailboxEvent[] events)
	{
		auto changed = events_.length != events.length;
		events_ = events;
		if (changed && onQueueChanged_ !is null)
			onQueueChanged_();
	}

	MailboxEvent[] drain()
	{
		auto drained = events_;
		setEvents(null);
		return drained;
	}

	private struct Waiter
	{
		Promise!MailboxEvent promise;
		bool delegate(in MailboxEvent) accepts;
	}

	private Waiter[] waiters_;

	void push(MailboxEvent event)
	{
		event.seq = ++pushes_;
		if (!offer(event))
			setEvents(events_ ~ event);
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

	private bool offer(MailboxEvent event)
	{
		foreach (i, waiter; waiters_)
		{
			if (!waiter.accepts(event))
				continue;
			waiters_ = waiters_[0 .. i] ~ waiters_[i + 1 .. $];
			waiter.promise.fulfill(event);
			return true;
		}
		return false;
	}

	void putBack(MailboxEvent[] taken)
	{
		import std.algorithm : SwapStrategy, sort;

		MailboxEvent[] remaining;
		foreach (event; taken)
			if (!offer(event))
				remaining ~= event;
		auto events = remaining ~ events_;
		events.sort!((a, b) => a.seq < b.seq, SwapStrategy.stable);
		setEvents(events);
	}

	Promise!MailboxEvent take(bool delegate(in MailboxEvent) accepts)
	{
		foreach (i, event; events_)
		{
			if (!accepts(event))
				continue;
			setEvents(events_[0 .. i] ~ events_[i + 1 .. $]);
			return resolve(event);
		}
		auto promise = new Promise!MailboxEvent;
		waiters_ ~= Waiter(promise, accepts);
		return promise;
	}

	bool withdraw(Promise!MailboxEvent promise, Exception cause)
	{
		foreach (i, waiter; waiters_)
		{
			if (waiter.promise !is promise)
				continue;
			waiters_ = waiters_[0 .. i] ~ waiters_[i + 1 .. $];
			promise.reject(cause);
			return true;
		}
		return false;
	}

	bool remove(bool delegate(in MailboxEvent) pred)
	{
		MailboxEvent[] remaining;
		bool removed;
		foreach (event; events_)
			if (pred(event)) removed = true;
			else remaining ~= event;
		setEvents(remaining);
		return removed;
	}

	void release(Exception cause)
	{
		foreach (waiter; waiters_)
			waiter.promise.reject(cause);
		waiters_ = null;
	}

	bool hasWaiter() const { return waiters_.length != 0; }
	bool empty() const { return events_.length == 0; }
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	MailboxEvent.Kind[] kinds;
	mailbox.push(MailboxEvent(MailboxEvent.Kind.question));
	mailbox.push(MailboxEvent(MailboxEvent.Kind.batch));
	mailbox.take((in MailboxEvent e) => true).then((MailboxEvent e) { kinds ~= e.kind; }).ignoreResult();
	mailbox.take((in MailboxEvent e) => true).then((MailboxEvent e) { kinds ~= e.kind; }).ignoreResult();
	drainNextTicks();
	assert(kinds == [MailboxEvent.Kind.question, MailboxEvent.Kind.batch]);
	assert(mailbox.empty);
	auto first = mailbox.take((in MailboxEvent e) => true);
	auto second = mailbox.take((in MailboxEvent e) => true);
	first.then((MailboxEvent e) { kinds ~= e.kind; }).ignoreResult();
	second.then((MailboxEvent e) { kinds ~= e.kind; }).ignoreResult();
	mailbox.push(MailboxEvent(MailboxEvent.Kind.answer));
	mailbox.push(MailboxEvent(MailboxEvent.Kind.failed));
	drainNextTicks();
	assert(kinds[$ - 2 .. $] == [MailboxEvent.Kind.answer, MailboxEvent.Kind.failed]);
	bool rejectedFirst, rejectedSecond;
	mailbox.take((in MailboxEvent e) => true).except((Exception e) { rejectedFirst = e.msg == "ended"; }).ignoreResult();
	mailbox.take((in MailboxEvent e) => true).except((Exception e) { rejectedSecond = e.msg == "ended"; }).ignoreResult();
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
	mailbox.take((in MailboxEvent e) => true).ignoreResult();
	mailbox.push(event);
	assert(!mailbox.parked);
	mailbox.park(attempted);
	assert(!mailbox.parked);
	mailbox.take((in MailboxEvent e) => true).ignoreResult();
	bool received;
	mailbox.take((in MailboxEvent e) => true).then((MailboxEvent taken) {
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

@("Selective take leaves skipped questions in their original order")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	auto first = MailboxEvent(MailboxEvent.Kind.question, qid: 1);
	auto second = MailboxEvent(MailboxEvent.Kind.question, qid: 2);
	auto answer = MailboxEvent(MailboxEvent.Kind.answer, qid: 3);
	auto batch = MailboxEvent(MailboxEvent.Kind.batch, batchId: 1);
	foreach (event; [first, second, answer, batch])
		mailbox.push(event);
	MailboxEvent[] received;
	mailbox.take((in MailboxEvent e) => e.kind != MailboxEvent.Kind.question)
		.then((MailboxEvent e) { received ~= e; }).ignoreResult();
	drainNextTicks();
	assert(received == [answer] && mailbox.events == [first, second, batch]);
}

@("Push offers a question to the next waiter that accepts it")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	MailboxEvent[] first, second;
	mailbox.take((in MailboxEvent e) => e.kind == MailboxEvent.Kind.answer)
		.then((MailboxEvent e) { first ~= e; }).ignoreResult();
	mailbox.take((in MailboxEvent e) => true)
		.then((MailboxEvent e) { second ~= e; }).ignoreResult();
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
	mailbox.take((in MailboxEvent e) => e.kind == MailboxEvent.Kind.answer)
		.then((MailboxEvent e) { received ~= e; }).ignoreResult();
	mailbox.putBack([first, answer, second]);
	drainNextTicks();
	assert(received == [answer] && mailbox.events == [first, second, existing]);
}

@("An existing waiter stops taking questions when its input closes")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	bool writable = true;
	MailboxEvent[] received;
	mailbox.take((in MailboxEvent e) => writable || e.kind != MailboxEvent.Kind.question)
		.then((MailboxEvent e) { received ~= e; }).ignoreResult();
	writable = false;
	auto question = MailboxEvent(MailboxEvent.Kind.question, qid: 1);
	auto failure = MailboxEvent(MailboxEvent.Kind.failed, qid: 2, error: "session ended");
	mailbox.push(question);
	mailbox.push(failure);
	drainNextTicks();
	assert(received == [failure] && mailbox.events == [question]);
}

@("Put-back restores push order across two waiters")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	MailboxEvent first, second;
	mailbox.take((in MailboxEvent e) => true)
		.then((MailboxEvent e) { first = e; }).ignoreResult();
	mailbox.take((in MailboxEvent e) => true)
		.then((MailboxEvent e) { second = e; }).ignoreResult();
	mailbox.push(MailboxEvent(MailboxEvent.Kind.question, qid: 1));
	mailbox.push(MailboxEvent(MailboxEvent.Kind.question, qid: 2));
	drainNextTicks();
	assert(first.qid == 1 && second.qid == 2 && mailbox.empty);
	mailbox.putBack([first]);
	mailbox.putBack([second]);
	assert(mailbox.events.length == 2 && mailbox.events[0].qid == 1 && mailbox.events[1].qid == 2,
		"Put-back reversed the original push order");
}

@("Withdraw rejects a pending take and leaves the next event queued")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	auto pending = mailbox.take((in MailboxEvent e) => true);
	auto cause = new Exception("withdrawn");
	Exception rejection;
	pending.except((Exception e) { rejection = e; }).ignoreResult();

	assert(mailbox.withdraw(pending, cause));
	assert(!mailbox.hasWaiter);
	auto event = MailboxEvent(MailboxEvent.Kind.answer, qid: 1);
	mailbox.push(event);
	drainNextTicks();
	assert(rejection is cause && mailbox.events == [event]);
}

@("Withdraw cannot reclaim an event already offered to a waiter")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	auto pending = mailbox.take((in MailboxEvent e) => true);
	MailboxEvent[] received;
	pending.then((MailboxEvent e) { received ~= e; }).ignoreResult();
	auto event = MailboxEvent(MailboxEvent.Kind.answer, qid: 1);
	mailbox.push(event);
	assert(!mailbox.withdraw(pending, new Exception("withdrawn")));
	drainNextTicks();
	assert(received == [event] && mailbox.empty);
}

@("Withdraw leaves the other waiter eligible for the next event")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	Mailbox mailbox;
	auto first = mailbox.take((in MailboxEvent e) => true);
	first.except((Exception e) {}).ignoreResult();
	MailboxEvent[] received;
	mailbox.take((in MailboxEvent e) => true)
		.then((MailboxEvent e) { received ~= e; }).ignoreResult();

	assert(mailbox.withdraw(first, new Exception("withdrawn")));
	assert(mailbox.hasWaiter);
	auto event = MailboxEvent(MailboxEvent.Kind.answer, qid: 1);
	mailbox.push(event);
	drainNextTicks();
	assert(received == [event] && mailbox.empty && !mailbox.hasWaiter);
}
