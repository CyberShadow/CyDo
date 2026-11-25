module cydo.auth.rate_limit;

import core.time : Duration, MonoTime, seconds;

struct LoginRateLimiter
{
	alias Clock = MonoTime delegate();

	private enum peerBurst = 10;
	private enum globalBurst = 30;
	private enum peerInterval = 30.seconds;
	private enum globalInterval = 10.seconds;

	private struct Bucket
	{
		MonoTime next;
	}

	private Clock clock;
	private Bucket[string] peers;
	private Bucket global;
	private bool inFlight;
	private MonoTime nextPeerCleanup;

	this(Clock clock)
	{
		this.clock = clock;
	}

	/// Charge the budgets and acquire the check slot. Zero means success.
	Duration tryBegin(string peer)
	{
		auto now = clock();
		if (now >= nextPeerCleanup)
		{
			foreach (key; peers.keys)
				if (peers[key].next <= now)
					peers.remove(key);
			nextPeerCleanup = now + peerInterval;
		}
		auto bucket = &peers.require(peer, Bucket(now));
		auto wait = consume(*bucket, now, peerInterval, peerBurst);
		if (wait > Duration.zero)
			return wait;
		wait = consume(global, now, globalInterval, globalBurst);
		if (wait > Duration.zero)
			return wait;
		if (inFlight)
			return 1.seconds;
		inFlight = true;
		return Duration.zero;
	}

	void finish()
	{
		assert(inFlight);
		inFlight = false;
	}

	private static Duration consume(ref Bucket bucket, MonoTime now, Duration interval, int burst)
	{
		auto next = (bucket.next > now ? bucket.next : now) + interval;
		auto wait = next - (now + interval * burst);
		if (wait > Duration.zero)
			return wait;
		bucket.next = next;
		return Duration.zero;
	}
}

unittest // A peer can burst ten times and refills one attempt every thirty seconds.
{
	auto now = MonoTime.currTime();
	auto limiter = LoginRateLimiter(() => now);
	foreach (i; 0 .. 10)
	{
		assert(limiter.tryBegin("peer") == Duration.zero);
		limiter.finish();
	}
	assert(limiter.tryBegin("peer") == 30.seconds);
	assert(limiter.tryBegin("another peer") == Duration.zero);
	limiter.finish();

	now += 29.seconds;
	assert(limiter.tryBegin("peer") == 1.seconds);
	now += 1.seconds;
	assert(limiter.tryBegin("peer") == Duration.zero);
	limiter.finish();
	assert(limiter.tryBegin("peer") == 30.seconds);
}

unittest // Thirty attempts exhaust the shared budget, which refills every ten seconds.
{
	import std.conv : to;

	auto now = MonoTime.currTime();
	auto limiter = LoginRateLimiter(() => now);
	foreach (i; 0 .. 30)
	{
		assert(limiter.tryBegin(i.to!string) == Duration.zero);
		limiter.finish();
	}
	assert(limiter.tryBegin("another peer") == 10.seconds);

	now += 9.seconds;
	assert(limiter.tryBegin("another peer") == 1.seconds);
	now += 1.seconds;
	assert(limiter.tryBegin("another peer") == Duration.zero);
	limiter.finish();
	assert(limiter.tryBegin("yet another peer") == 10.seconds);
}

unittest // Different peers share one in-flight password check slot.
{
	auto now = MonoTime.currTime();
	auto limiter = LoginRateLimiter(() => now);
	assert(limiter.tryBegin("first peer") == Duration.zero);
	assert(limiter.tryBegin("second peer") == 1.seconds);
	limiter.finish();
	assert(limiter.tryBegin("second peer") == Duration.zero);
	limiter.finish();
}
