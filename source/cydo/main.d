module cydo.main;

import ae.utils.main : main;
import cydo.cli.program : run;

// Smaller GC pools reduce retained RSS after large history replays.
extern (C) __gshared string[] rt_options = ["gcopt=maxPoolSize:8M incPoolSize:1M"];

// Report uncaught exceptions with their stack trace in every build type,
// as debug builds do, instead of only their message.
mixin main!(run, true);
