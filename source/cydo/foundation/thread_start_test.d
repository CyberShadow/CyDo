module cydo.foundation.thread_start_test;

version (unittest):

version (linux)
@("a failed thread start does not block thread_joinAll")
unittest
{
	import core.sys.posix.sys.resource : getrlimit, rlimit, setrlimit;
	import core.thread : Thread, ThreadError, thread_joinAll;
	import std.exception : errnoEnforce;
	import std.stdio : stderr;

	// Linux defines RLIMIT_NPROC as 6, but druntime does not expose it.
	enum RLIMIT_NPROC = 6;
	auto worker = new Thread(() {});
	bool startFailed;
	{
		rlimit originalLimit;
		errnoEnforce(getrlimit(RLIMIT_NPROC, &originalLimit) == 0, "Read test process thread limit");
		auto limit = originalLimit;
		limit.rlim_cur = 0;
		errnoEnforce(setrlimit(RLIMIT_NPROC, &limit) == 0, "Lower test process thread limit");
		scope (exit)
			errnoEnforce(setrlimit(RLIMIT_NPROC, &originalLimit) == 0, "Restore test process thread limit");

		try
			worker.start();
		catch (ThreadError)
			startFailed = true;
	}

	if (!startFailed)
	{
		worker.join();
		stderr.writeln("Skipping failed thread start test: RLIMIT_NPROC was not enforced");
		return;
	}

	thread_joinAll();
}
