module cydo.agent.drivers.codex.turn_sequencer;

version (unittest) import std.algorithm : canFind, countUntil;
import std.logger : tracef;

package enum TurnFrameKind { started, completed, other, receipt }

/// Order the App-facing stream independently of native routing.
package final class TurnSequencer
{
	package static final class Admission
	{
		private string wireId;
		private bool anonymous;
		private string turnId;
		private void delegate(string, string, Exception) settle;
		private void delegate() onNativeAdmission;
		package @property string admittedTurn() const { return turnId; }
	}

	// One FIFO, with an index that can skip to the carrier during a fence.
	private final class Frame
	{
		TurnFrameKind kind;
		string turnId;
		void delegate() deliver;
		Frame previous, next, previousForTurn, nextForTurn;

		this(TurnFrameKind kind, string turnId, void delegate() deliver)
		{
			this.kind = kind;
			this.turnId = turnId;
			this.deliver = deliver;
		}
	}

	private struct TurnFrames
	{
		Frame first, last, started;
		size_t completions;
	}

	private string open;
	private Admission pending;
	private bool settling;
	private bool pumping;
	private Frame first, last;
	private TurnFrames[string] framesByTurn;
	private bool exited;
	void delegate() onPublishing;
	void delegate() onSettled;

	@property bool busy() const { return settling || first !is null; }
	@property bool hasExited() const { return exited; }
	@property bool publishing() const { return pumping; }

	bool hasQueuedCompletion(string turnId) const
	{
		auto turn = turnId in framesByTurn;
		return turn !is null && turn.completions != 0;
	}

	Admission begin(string wireId, bool anonymous, void delegate(string, string, Exception) settle,
		void delegate() onNativeAdmission = null)
	{
		assert(pending is null && !exited && !settling);
		pending = new Admission;
		pending.wireId = wireId;
		pending.anonymous = anonymous;
		pending.settle = settle;
		pending.onNativeAdmission = onNativeAdmission;
		return pending;
	}

	void echo(string turnId, string wireId, string source)
	{
		if (pending !is null && (pending.anonymous ? !wireId.length : wireId == pending.wireId))
			admitted(pending, turnId, source);
	}

	void admitted(Admission admission, string turnId, string source)
	{
		assert(turnId.length && source.length);
		if (admission.turnId.length)
		{
			assert(admission.turnId == turnId, "Contradictory Codex admission evidence");
			return;
		}
		if (exited && pending is null)
			return;
		assert(pending is admission);
		admission.turnId = turnId;
		pending = null;
		// Native accounting follows admission even while App publication is held.
		if (admission.onNativeAdmission)
			admission.onNativeAdmission();

		auto receipt = new Frame(TurnFrameKind.receipt, turnId, () => admission.settle(turnId, source, null));
		if (turnId == open)
		{
			auto turn = turnId in framesByTurn;
			insert(receipt, first, turn is null ? null : turn.first);
		}
		else
		{
			auto turn = turnId in framesByTurn;
			auto start = turn is null ? null : turn.started;
			insert(receipt, start, start);
		}
		pump();
	}

	void refused(Admission admission, Exception failure)
	{
		if (exited && pending is null && !admission.turnId.length)
			return;
		assert(pending is admission);
		pending = null;
		insert(new Frame(TurnFrameKind.receipt, null, () => admission.settle(null, null, failure)), first);
		pump();
	}

	void push(TurnFrameKind kind, string turnId, void delegate() deliver, string source = null)
	{
		assert(!exited);
		insert(new Frame(kind, turnId, deliver));
		if (kind == TurnFrameKind.started && open is null && pending !is null)
			admitted(pending, turnId, source);
		else
			pump();
	}

	void exit(Exception failure, void delegate() deliver)
	{
		assert(!exited);
		exited = true;
		insert(new Frame(TurnFrameKind.other, null, deliver));
		if (pending !is null)
			refused(pending, failure);
		else
			pump();
	}

	void afterExit(void delegate() deliver)
	{
		assert(exited);
		insert(new Frame(TurnFrameKind.other, null, deliver));
		pump();
	}

	void receiptSettled(void delegate() release = null)
	{
		assert(settling);
		settling = false;
		pump(release);
	}

	private void pump(void delegate() release = null)
	{
		if (pumping)
			return;
		pumping = true;
		if (onPublishing)
			onPublishing();
		scope (exit)
		{
			pumping = false;
			if (!busy && onSettled)
				onSettled();
		}
		if (release)
			release();
		while (!settling)
		{
			auto entry = next();
			if (entry is null)
				return;
			remove(entry);
			final switch (entry.kind)
			{
			case TurnFrameKind.started:
				open = entry.turnId;
				break;
			case TurnFrameKind.completed:
				if (entry.turnId != open)
				{
					tracef("Ignoring completion of non-current Codex turn %s", entry.turnId);
					continue;
				}
				open = null;
				break;
			case TurnFrameKind.receipt:
				if (open is null)
					open = entry.turnId;
				settling = true;
				break;
			case TurnFrameKind.other:
				break;
			}
			entry.deliver();
		}
	}

	private Frame next()
	{
		auto entry = first;
		if (entry is null)
			return null;
		if (open.length && entry.turnId.length && entry.turnId != open
			&& (entry.kind == TurnFrameKind.started || entry.kind == TurnFrameKind.receipt))
		{
			auto carrier = open in framesByTurn;
			if (!exited || (carrier !is null && carrier.completions))
				entry = carrier is null ? null : carrier.first;
		}
		if (entry !is null && entry.kind == TurnFrameKind.completed && entry.turnId == open && pending !is null)
			return null;
		return entry;
	}

	private void insert(Frame entry, Frame before = null, Frame beforeForTurn = null)
	{
		entry.next = before;
		entry.previous = before is null ? last : before.previous;
		if (entry.previous is null)
			first = entry;
		else
			entry.previous.next = entry;
		if (before is null)
			last = entry;
		else
			before.previous = entry;

		if (!entry.turnId.length)
			return;
		auto turn = &framesByTurn.require(entry.turnId);
		entry.nextForTurn = beforeForTurn;
		entry.previousForTurn = beforeForTurn is null ? turn.last : beforeForTurn.previousForTurn;
		if (entry.previousForTurn is null)
			turn.first = entry;
		else
			entry.previousForTurn.nextForTurn = entry;
		if (beforeForTurn is null)
			turn.last = entry;
		else
			beforeForTurn.previousForTurn = entry;
		if (entry.kind == TurnFrameKind.started && turn.started is null)
			turn.started = entry;
		if (entry.kind == TurnFrameKind.completed)
			++turn.completions;
	}

	private void remove(Frame entry)
	{
		if (entry.previous is null)
			first = entry.next;
		else
			entry.previous.next = entry.next;
		if (entry.next is null)
			last = entry.previous;
		else
			entry.next.previous = entry.previous;

		if (entry.turnId.length)
		{
			auto turn = entry.turnId in framesByTurn;
			assert(turn.first is entry);
			turn.first = entry.nextForTurn;
			if (turn.first is null)
				framesByTurn.remove(entry.turnId);
			else
			{
				turn.first.previousForTurn = null;
				if (entry.kind == TurnFrameKind.completed)
					--turn.completions;
				if (turn.started is entry)
				{
					turn.started = turn.first;
					while (turn.started !is null && turn.started.kind != TurnFrameKind.started)
						turn.started = turn.started.nextForTurn;
				}
			}
		}
	}

}

version (unittest) private enum ReplayKind { started, completed, other, echo, reply, receipt, refused, exit }
version (unittest) private struct ReplayFrame
{
	ReplayKind kind;
	string turn;
	string label;
	string owner;
}

version (unittest) private string[] labels(ReplayFrame[] entries)
{
	string[] result;
	foreach (entry; entries)
		result ~= entry.label;
	return result;
}

unittest
{
	ReplayFrame[][] sources = [
		[ReplayFrame(ReplayKind.other, "A", "carrier output", "A"), ReplayFrame(ReplayKind.completed, "A", "complete A", "A")],
		[ReplayFrame(ReplayKind.started, "B", "start B", "B"), ReplayFrame(ReplayKind.echo, "B", "echo B", "B"),
			ReplayFrame(ReplayKind.other, "B", "approval B", "B"), ReplayFrame(ReplayKind.other, null, "withdraw B", "B"),
			ReplayFrame(ReplayKind.completed, "B", "complete B", "B")],
		[ReplayFrame(ReplayKind.other, null, "child start", "B"), ReplayFrame(ReplayKind.other, null, "child result", "B")],
		[ReplayFrame(ReplayKind.reply, "B", "reply B")],
	];

	struct Counts
	{
		size_t cuts, liveOverlap, wrongReceipt, reordered, lostOrLate, lostKnownCarrier;
	}
	Counts counts;
	void measure(ReplayFrame[] input)
	{
		++counts.cuts;
		auto seq = new TurnSequencer;
		ReplayFrame[] published;
		bool tick;
		seq.push(TurnFrameKind.started, "A", () {});
		string expectedSource;
		foreach (entry; input)
			if (entry.kind == ReplayKind.reply || entry.kind == ReplayKind.echo)
			{
				expectedSource = entry.label;
				break;
			}
		auto admission = seq.begin("nonce", false, (string turn, string source, Exception failure) {
			assert(source == expectedSource);
			published ~= failure is null
				? ReplayFrame(ReplayKind.receipt, turn, "receipt " ~ turn)
				: ReplayFrame(ReplayKind.refused, null, "refused");
			tick = true;
		});
		void settle()
		{
			while (tick)
			{
				tick = false;
				seq.receiptSettled();
			}
		}
		void submit(ReplayFrame entry)
		{
			if (entry.kind == ReplayKind.reply)
				seq.admitted(admission, entry.turn, entry.label);
			else
			{
				if (entry.kind == ReplayKind.echo)
					seq.echo(entry.turn, "nonce", entry.label);
				auto kind = entry.kind == ReplayKind.started ? TurnFrameKind.started
					: entry.kind == ReplayKind.completed ? TurnFrameKind.completed
					: TurnFrameKind.other;
				seq.push(kind, entry.turn, () { published ~= entry; }, entry.label);
			}
		}
		foreach (entry; input)
		{
			submit(entry);
			settle();
		}
		auto beforeExit = labels(published);
		if (beforeExit.canFind("start B") && !beforeExit.canFind("complete A"))
			++counts.liveOverlap;
		seq.exit(new Exception("exit"), () {
			published ~= ReplayFrame(ReplayKind.exit, null, "exit");
		});
		settle();

		auto result = labels(published);
		auto receipt = result.countUntil("receipt B");
		auto admitted = input.canFind!(entry => entry.kind == ReplayKind.reply || entry.kind == ReplayKind.echo);
		import std.algorithm : count;
		assert(result.count("receipt B") == (admitted ? 1 : 0));
		assert(result.count("refused") == (admitted ? 0 : 1));
		auto completedA = result.countUntil("complete A");
		if (receipt >= 0 && (completedA > receipt || published[0 .. receipt]
			.canFind!(entry => entry.owner == "B")))
			++counts.wrongReceipt;

		bool violatedOrder;
		bool lost = !result.canFind("exit") || result[$ - 1] != "exit";
		foreach (i, earlier; input)
		{
			if (earlier.kind == ReplayKind.reply)
				continue;
			auto position = result.countUntil(earlier.label);
			if (position < 0)
				lost = true;
			foreach (later; input[i + 1 .. $])
			{
				auto laterPosition = result.countUntil(later.label);
				if (position >= 0 && laterPosition >= 0 && laterPosition < position
					&& (later.turn is null || later.turn == earlier.turn))
					violatedOrder = true;
			}
		}
		if (violatedOrder)
			++counts.reordered;
		if (lost)
			++counts.lostOrLate;
		if (input.canFind!(entry => entry.label == "complete A") && completedA < 0)
			++counts.lostKnownCarrier;
	}

	size_t[4] consumed;
	void interleave(ReplayFrame[] prefix)
	{
		measure(prefix);
		foreach (i, source; sources)
		{
			if (consumed[i] == source.length)
				continue;
			auto entry = source[consumed[i]];
			// Native child root lookup presupposes B's start.
			if (i == 2 && consumed[1] == 0)
				continue;
			++consumed[i];
			interleave(prefix ~ entry);
			--consumed[i];
		}
	}
	interleave(null);
	assert(counts.cuts == 16_892);
	assert(counts.liveOverlap == 0 && counts.wrongReceipt == 0 && counts.reordered == 0
		&& counts.lostOrLate == 0 && counts.lostKnownCarrier == 0);
}

@("Draining native successor deltas does not allocate quadratically")
unittest
{
	import core.memory : GC;
	import std.format : format;

	size_t bytesToDrain(size_t count)
	{
		auto seq = new TurnSequencer;
		seq.push(TurnFrameKind.started, "carrier", () {});
		seq.push(TurnFrameKind.started, "successor", () {});
		size_t delivered;
		void deliver() { ++delivered; }
		foreach (i; 0 .. count)
			seq.push(TurnFrameKind.other, "successor", &deliver);
		assert(delivered == 0);

		auto before = GC.allocatedInCurrentThread();
		seq.push(TurnFrameKind.completed, "carrier", () {});
		auto bytes = GC.allocatedInCurrentThread() - before;
		assert(delivered == count);
		return bytes;
	}

	bytesToDrain(128);
	auto small = bytesToDrain(4096);
	auto large = bytesToDrain(8192);
	assert(large <= 3 * small,
		format!"Doubled the queued deltas from 4096 to 8192, allocated %s and %s bytes while draining"
			(small, large));
}
