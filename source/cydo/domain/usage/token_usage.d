module cydo.domain.usage.token_usage;

import std.typecons : Nullable;

struct TokenCounts
{
	long input;
	long cacheRead;
	long cacheWrite;
	long output;
	long reasoning;
}

/// The browser's live usage events use signed 32-bit counts.
int tokenCountForDisplay(long count)
{
	import std.algorithm : clamp;
	return cast(int) clamp(count, cast(long) int.min, cast(long) int.max);
}

struct TokenUsageObservation
{
	enum Kind { delta, cumulative }
	Kind kind;
	string model;
	TokenCounts counts;
	string stream;
	TokenCounts total;
	TokenCounts last;

	static TokenUsageObservation delta(string model, TokenCounts counts)
	{
		return TokenUsageObservation(Kind.delta, model, counts);
	}

	static TokenUsageObservation cumulative(string stream, string model, TokenCounts total, TokenCounts last)
	{
		return TokenUsageObservation(Kind.cumulative, model, TokenCounts.init, stream, total, last);
	}
}

alias TokenUsageSink = void delegate(TokenUsageObservation);

interface TokenUsageProducer
{
	void onTokenUsage(TokenUsageSink sink);
}

TokenCounts accountCumulative(Nullable!TokenCounts watermark, TokenCounts total, TokenCounts last)
{
	if (watermark.isNull)
		return last;

	const previous = watermark.get;
	TokenCounts delta;
	static foreach (i; 0 .. total.tupleof.length)
	{
		if (total.tupleof[i] < previous.tupleof[i])
			return TokenCounts.init;
		delta.tupleof[i] = total.tupleof[i] - previous.tupleof[i];
	}
	return delta;
}
