module cydo.web.websocket_attempts;

import std.algorithm : all;
import std.ascii : isAlphaNum;
import std.string : representation;

package(cydo):

struct RecentWebSocketAttempts
{
	private string[32] ids;
	private size_t next;

	void record(string id)
	{
		ids[next] = id;
		next = (next + 1) % ids.length;
	}

	bool seen(string id) const
	{
		import std.algorithm : canFind;

		return ids[].canFind(id);
	}
}

bool isValidWebSocketAttempt(string id)
{
	return id.length >= 1 && id.length <= 64
		&& id.representation.all!(c => isAlphaNum(c) || c == '_' || c == '-');
}

@("Keep only the 32 most recent WebSocket attempts")
unittest
{
	import std.conv : to;

	RecentWebSocketAttempts attempts;
	assert(!attempts.seen("oldest"));
	attempts.record("oldest");
	assert(attempts.seen("oldest"));
	foreach (i; 0 .. 32)
		attempts.record(i.to!string);
	assert(!attempts.seen("oldest"));
	foreach (i; 0 .. 32)
		assert(attempts.seen(i.to!string));
}

@("Validate WebSocket attempt IDs")
unittest
{
	import std.array : replicate;

	foreach (id; ["", "a".replicate(65), "/", "%", "é"])
		assert(!isValidWebSocketAttempt(id));
	assert(isValidWebSocketAttempt("e7f7ff44-ab85-42af-b6ae-018db9d9655c"));
}
