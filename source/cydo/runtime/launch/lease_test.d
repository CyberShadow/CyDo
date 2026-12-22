module cydo.runtime.launch.lease_test;

version (unittest):

import core.exception : AssertError;
import std.exception : assertThrown;
import std.file : exists, write;
import std.path : buildPath;

import cydo.foundation.testing : TestDir;
import cydo.foundation.platform.process : ProcessSpec;
import cydo.runtime.launch.types : LaunchIsolation, LaunchLease, NativeHistoryProfile,
	NativeHistoryRule, ProcessLaunch, ResolvedSandbox, testLaunch;

// The control for the outside-package asserts in cydo.agent.null_launch_test.
static assert(__traits(compiles, new ProcessLaunch(ResolvedSandbox.init, ResolvedSandbox.init,
	NativeHistoryRule.init, NativeHistoryProfile.init, ProcessSpec.init, LaunchIsolation.init,
	"", "", "")));

@("Launch files survive until the last of three leases is released in every order")
unittest
{
	foreach (order; [[0, 1, 2], [0, 2, 1], [1, 0, 2],
		[1, 2, 0], [2, 0, 1], [2, 1, 0]])
	{
		auto scratch = TestDir("launch-lease");
		auto paths = [buildPath(scratch.path, "first"), buildPath(scratch.path, "second")];
		auto owner = testLaunch();
		auto launch = owner.launch;
		LaunchLease[3] leases = [owner, launch.hold(), launch.hold()];
		foreach (path; paths)
		{
			write(path, "launch artifact");
			launch.artifacts.adopt(path);
		}

		foreach (step, holder; order)
		{
			leases[holder].release();
			foreach (path; paths)
				assert(exists(path) == (step < order.length - 1));
		}
	}
}

@("Releasing a launch lease twice asserts while another lease is active")
unittest
{
	auto owner = testLaunch();
	auto other = owner.launch.hold();

	owner.release();
	assertThrown!AssertError(owner.release());
	other.release();
}

@("Holding a launch after its last lease is released asserts")
unittest
{
	auto owner = testLaunch();
	auto launch = owner.launch;
	owner.release();

	assertThrown!AssertError(launch.hold());
}
