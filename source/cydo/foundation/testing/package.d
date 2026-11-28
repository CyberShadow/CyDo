/// Helpers for unit tests.
module cydo.foundation.testing;

version (unittest):

package bool runExternalTests;
package size_t externalTestsSkipped;

bool externalTestsEnabled(string what, string file = __FILE__, size_t line = __LINE__)
{
	import std.stdio : writefln;

	if (runExternalTests)
		return true;
	writefln("SKIP %s:%s: %s (set CYDO_TEST_EXTERNAL=1)", file, line, what);
	++externalTestsSkipped;
	return false;
}

enum PinKind { file, directory }

string requiredPin(string name, PinKind kind = PinKind.file)
{
	import core.sys.posix.sys.stat : S_ISDIR, S_ISREG, stat, stat_t;
	import std.path : isAbsolute;
	import std.process : environment;
	import std.string : toStringz;

	auto path = environment.get(name, "");
	stat_t metadata;
	assert(isAbsolute(path) && stat(path.toStringz, &metadata) == 0
		&& (kind == PinKind.file ? S_ISREG(metadata.st_mode) : S_ISDIR(metadata.st_mode)),
		name ~ " must name an existing absolute " ~ (kind == PinKind.file ? "file" : "directory"));
	return path;
}

/// Run what has been scheduled for the next event-loop tick, and whatever
/// that schedules in turn, without running the event loop itself: promise
/// handlers, in tests that own no sockets or timers.
void drainNextTicks()
{
	import ae.net.asockets : socketManager;

	// Use ae's batch drain so callbacks scheduled during a drain stay queued
	// for the next batch. Tests using this helper intentionally leave I/O alone.
	while (__traits(getMember, socketManager, "nextTickHandlers").length)
		__traits(getMember, socketManager, "nextTickHandlers").drain();
}

/// Drain promise callbacks and run timers already due without waiting for I/O
/// or advancing the clock to a future deadline.
void drainNextTicksAndDueTimers()
{
	import core.time : MonoTime;
	import ae.sys.timing : mainTimer;

	do
		drainNextTicks();
	while (mainTimer.prod(MonoTime.currTime()));
}
