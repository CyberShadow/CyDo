module cydo.main;

import ae.utils.main : main;
import cydo.cli.program : run;

// Report uncaught exceptions with their stack trace in every build type,
// as debug builds do, instead of only their message.
mixin main!(run, true);
