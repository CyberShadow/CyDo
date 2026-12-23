module cydo.runtime.launch.environment_transfer_test;

version (unittest):
version (linux):

import std.algorithm : canFind, find, splitter, startsWith;
import std.conv : octal, to;
import std.exception : collectException;
import std.file : exists, read, readText, setAttributes, thisExePath, write;
import std.path : buildPath;
import std.process : Config, execute;

import cydo.foundation.platform.process : closeProcessFd, createMemoryFile, EnvironmentEntry,
	inheritReportPipes, ProcessSpec;
import cydo.foundation.testing : ScopedEnv, TestDir;
import cydo.runtime.launch.invocation : invocationIdentity, lowerInvocation, SetupPhase,
	SpawnInvocation, TaskSpawnOptions;
import cydo.runtime.launch.sandbox_init : encodeEnvironment;
import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch, transferredEnvironment;
import cydo.runtime.launch.types : LinuxLaunchRecipe, ResolvedSandbox, RuntimeDirBase;

private ResolvedSandbox testSandbox(string root, bool sandboxed)
{
	ResolvedSandbox sandbox;
	if (sandboxed)
	{
		auto bwrap = buildPath(root, "bwrap");
		write(bwrap, "");
		setAttributes(bwrap, octal!700);
		sandbox.isolate_processes = true;
		sandbox.bwrapCandidates = [bwrap];
		sandbox.runtimeBase = RuntimeDirBase(root, "cydo");
	}
	return sandbox;
}

@("No environment value appears on the lowered command line")
unittest
{
	auto scratch = TestDir("environment-argv");
	enum secrets = ["sentinel-env", "sentinel-home", "sentinel-nix-path", "sentinel-driver",
		"sentinel-default", "sentinel-option"];
	auto backendEnv = ScopedEnv(["HOME": "/sentinel-home", "NIX_PATH": "sentinel-nix-path"]);
	foreach (sandboxed; [false, true])
	foreach (explicitCwd; [false, true])
	{
		auto sandbox = testSandbox(scratch.path, sandboxed);
		sandbox.isolate_environment = true;
		sandbox.env["CYDO_TEST_TOKEN"] = "sentinel-env";
		sandbox.env["PWD"] = "/sentinel-pwd";
		sandbox.driverEnv = [EnvironmentEntry("CYDO_TEST_DRIVER", "sentinel-driver")];
		auto lease = prepareCommandLaunch(sandbox, explicitCwd ? scratch.path : "");
		scope (exit) lease.release();

		auto phase = SetupPhase.preparing;
		auto lowered = lowerInvocation(SpawnInvocation.forTask(lease.launch, ["/bin/true"],
			TaskSpawnOptions(
				driverEnvDefaults: [EnvironmentEntry("CYDO_TEST_DEFAULT", "sentinel-default")],
				driverEnv: [EnvironmentEntry("CYDO_TEST_OPTION", "sentinel-option")])),
			ProcessSpec.init.stdin, ProcessSpec.init.stdout, ProcessSpec.init.stderr, phase);
		scope (exit) lowered.closeReportPipes();
		assert(lowered.process.argv.canFind("--clearenv") == sandboxed);

		auto argv = lowered.process.argv;
		assert(argv.canFind("--env-fd"));
		auto envFd = argv[argv.length - argv.find("--env-fd").length + 1];
		auto records = cast(string) read("/proc/self/fd/" ~ envFd);
		foreach (secret; secrets)
		{
			// The value is transferred, so its absence from argv is meaningful.
			assert(records.canFind(secret), secret);
			foreach (arg; argv)
				assert(!arg.canFind(secret), arg);
		}
		foreach (arg; argv)
			assert(!arg.canFind("sentinel-pwd"), arg);
		// bwrap sets PWD itself, so a configured one is not transferred to it.
		if (sandboxed)
			assert(!records.splitter('\0').canFind!(record => record.startsWith("PWD=")));
		else
			assert(records.splitter('\0').canFind("PWD=/sentinel-pwd"));
	}
}

@("The launch identity follows every environment value")
unittest
{
	auto scratch = TestDir("environment-identity");
	foreach (sandboxed; [false, true])
	{
		string identity(string baseline, string configured, string driver, string pwd = "/pwd")
		{
			auto backendEnv = ScopedEnv(["HOME": baseline, "NIX_PATH": null]);
			auto sandbox = testSandbox(scratch.path, sandboxed);
			sandbox.isolate_environment = true;
			sandbox.env["CYDO_TEST_TOKEN"] = configured;
			sandbox.env["PWD"] = pwd;
			sandbox.driverEnv = [EnvironmentEntry("CYDO_TEST_DRIVER", driver)];
			auto lease = prepareCommandLaunch(sandbox, scratch.path);
			scope (exit) lease.release();
			// Lowering allocates descriptors, which are not part of the identity.
			// Both stay open, so that the two launches get different numbers.
			auto first = SpawnInvocation.forTask(lease.launch, ["/bin/true"]);
			auto second = SpawnInvocation.forTask(lease.launch, ["/bin/true"]);
			auto phase = SetupPhase.preparing;
			auto firstLowered = lowerInvocation(first, ProcessSpec.init.stdin,
				ProcessSpec.init.stdout, ProcessSpec.init.stderr, phase);
			scope (exit) firstLowered.closeReportPipes();
			auto secondLowered = lowerInvocation(second, ProcessSpec.init.stdin,
				ProcessSpec.init.stdout, ProcessSpec.init.stderr, phase);
			scope (exit) secondLowered.closeReportPipes();
			assert(firstLowered.childFds != secondLowered.childFds);
			assert(firstLowered.process.argv != secondLowered.process.argv);
			auto result = invocationIdentity(first);
			assert(invocationIdentity(second) == result);
			return result;
		}

		auto original = identity("/base", "configured", "driver");
		assert(identity("/base", "configured", "driver") == original);
		assert(identity("/changed", "configured", "driver") != original);
		assert(identity("/base", "changed", "driver") != original);
		assert(identity("/base", "configured", "changed") != original);
		// Under bwrap PWD is not transferred, but it is still configuration.
		assert(identity("/base", "configured", "driver", "/changed") != original);
	}
}

@("A configured PWD is dropped only under bwrap, which sets its own")
unittest
{
	auto child = ProcessSpec(env: ["PWD": "/env", "B": "2", "A": "1"], replaceEnvironment: true,
		baselineEnv: [EnvironmentEntry("PWD", "/baseline")],
		driverEnv: [EnvironmentEntry("PWD", "/driver"), EnvironmentEntry("A", "driver")]);

	LinuxLaunchRecipe direct;
	assert(transferredEnvironment(direct, child) == [
		EnvironmentEntry("PWD", "/baseline"), EnvironmentEntry("A", "1"), EnvironmentEntry("B", "2"),
		EnvironmentEntry("PWD", "/env"), EnvironmentEntry("PWD", "/driver"),
		EnvironmentEntry("A", "driver"),
	]);

	LinuxLaunchRecipe sandboxed;
	sandboxed.bwrapArgs = ["bwrap"];
	assert(transferredEnvironment(sandboxed, child) == [
		EnvironmentEntry("A", "1"), EnvironmentEntry("B", "2"), EnvironmentEntry("A", "driver"),
	]);
}

@("The baseline environment is only transferred when it replaces the inherited one")
unittest
{
	LinuxLaunchRecipe recipe;
	auto child = ProcessSpec(baselineEnv: [EnvironmentEntry("HOME", "/baseline")]);
	assert(transferredEnvironment(recipe, child).length == 0);
}

@("Environment records reject invalid names and values without disclosing values")
unittest
{
	assert(encodeEnvironment([EnvironmentEntry("A", "x=y"), EnvironmentEntry("B", "")])
		== "A=x=y\0B=\0");

	foreach (entry; [EnvironmentEntry("", "secret-value"), EnvironmentEntry("A=B", "secret-value"),
		EnvironmentEntry("A\0B", "secret-value"), EnvironmentEntry("NAME", "secret-value\0tail")])
	{
		auto error = collectException(encodeEnvironment([entry]));
		assert(error !is null, entry.name);
		assert(!error.msg.canFind("secret-value"), error.msg);
	}
}

@("sandbox-init runs no command on malformed environment records")
unittest
{
	auto scratch = TestDir("environment-records");
	auto marker = buildPath(scratch.path, "ran");

	auto run(string records)
	{
		auto fd = createMemoryFile(records, "Create test environment file");
		scope (exit) closeProcessFd(fd);
		inheritReportPipes([fd]);
		return execute([thisExePath(), "sandbox-init", "--env-fd", fd.to!string, "--",
			"/bin/sh", "-c", `printf '%s' "$A" > "$0"`, marker], null, Config.inheritFDs);
	}

	foreach (records; ["A=1", "A=1\0B=2", "NOVALUE\0", "=value\0", "A=1\0\0"])
	{
		auto result = run(records);
		assert(result.status != 0, records);
		assert(result.output.canFind("environment record"), result.output);
		assert(!exists(marker), records);
	}

	auto result = run("A=applied\0");
	assert(result.status == 0, result.output);
	assert(readText(marker) == "applied");
}
