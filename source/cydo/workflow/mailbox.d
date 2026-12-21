module cydo.workflow.mailbox;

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
	private MailboxEvent[] entries_;
	private void delegate() onQueueChanged_;

	this(void delegate() onQueueChanged)
	{
		onQueueChanged_ = onQueueChanged;
	}

	@property const(MailboxEvent)[] events() const { return entries_; }
	bool empty() const { return entries_.length == 0; }

	private void queueChanged()
	{
		if (onQueueChanged_ !is null)
			onQueueChanged_();
	}

	MailboxEvent[] drain()
	{
		auto drained = entries_;
		entries_ = null;
		if (drained.length)
			queueChanged();
		return drained;
	}

	void push(MailboxEvent event)
	{
		event.seq = ++pushes_;
		entries_ ~= event;
		queueChanged();
	}

	void park(ulong attempted)
	{
		assert(attempted <= pushes_);
		parkedAt_ = attempted;
	}

	void unpark() { parkedAt_ = ulong.max; }

	void putBack(MailboxEvent[] taken)
	{
		import std.algorithm : SwapStrategy, sort;
		entries_ = taken ~ entries_;
		entries_.sort!((a, b) => a.seq < b.seq, SwapStrategy.stable);
		queueChanged();
	}

	bool remove(bool delegate(in MailboxEvent) pred)
	{
		MailboxEvent[] remaining;
		foreach (event; entries_)
			if (!pred(event))
				remaining ~= event;
		if (remaining.length == entries_.length)
			return false;
		entries_ = remaining;
		queueChanged();
		return true;
	}
}

@("Inbox drains in FIFO order and restores refused events at their original positions")
unittest
{
	Mailbox inbox;
	auto first = MailboxEvent(MailboxEvent.Kind.question, qid: 1);
	auto second = MailboxEvent(MailboxEvent.Kind.batch, batchId: 2);
	auto third = MailboxEvent(MailboxEvent.Kind.failed, qid: 3);
	inbox.push(first);
	inbox.push(second);
	auto taken = inbox.drain();
	assert(taken == [first, second] && inbox.empty);
	inbox.park(inbox.pushes);
	inbox.putBack(taken);
	assert(inbox.parked);
	inbox.push(third);
	assert(!inbox.parked);
	assert(inbox.remove((in MailboxEvent e) => e.qid == 1));
	assert(inbox.drain() == [second, third]);
}
