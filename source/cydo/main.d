module cydo.main;

import ae.utils.main : main;
import cydo.cli.program : run;

version (unittest) {}
else version (linux) debug (AE_DEBUG_DATA_GUARD)
{
	shared static this()
	{
		import cydo.foundation.platform.signals : initializeDataGuardSignals;
		initializeDataGuardSignals();
	}
}

// Smaller GC pools reduce retained RSS after large history replays.
extern (C) __gshared string[] rt_options = ["gcopt=maxPoolSize:8M incPoolSize:1M"];

// Report uncaught exceptions with their stack trace in every build type,
// as debug builds do, instead of only their message.
mixin main!(run, true);
