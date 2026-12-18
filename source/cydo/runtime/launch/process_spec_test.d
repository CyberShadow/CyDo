module cydo.runtime.launch.process_spec_test;

version (unittest):

import std.path : buildPath;

import cydo.foundation.platform.process : EnvironmentEntry, spawnDetached;
import cydo.foundation.testing : ScopedEnv, TestDir;
import cydo.runtime.config : AgentDriver;
import cydo.runtime.launch.environment : resolveNativeHistoryProfile;
import cydo.runtime.launch.sandbox_renderer : prepareProcessLaunch, resolvedProcessSpec;
import cydo.runtime.launch.types : NativeHistoryRule, ResolvedSandbox;

@("Direct Codex process spec preserves argv, cwd and resolved environment")
unittest
{
	auto scratch = TestDir("process-spec");
	auto backendHome = scratch.sub("backend home");
	auto workDir = scratch.sub("working directory");
	auto profileRoot = buildPath(scratch.path, "configured codex profile");
	enum token = "CYDO_TEST_LAUNCH_TOKEN";
	enum backendOnly = "CYDO_TEST_BACKEND_ONLY";
	enum nixPath = "nixpkgs=/fixture/nixpkgs";
	auto backendEnv = ScopedEnv([
		"HOME": backendHome,
		"CODEX_HOME": null,
		"NIX_PATH": nixPath,
		"GIT_CONFIG_GLOBAL": null,
		"XDG_CONFIG_HOME": null,
		token: "backend value",
		backendOnly: "backend only",
	]);

	auto rule = NativeHistoryRule(AgentDriver.codex, "CODEX_HOME", ".codex", null);
	enum executable = "/bin/sh";
	enum configuredToken = "child value with spaces=and equals";
	auto result = buildPath(workDir, "launch-result");
	auto argv = [executable, "-c", `
		{
			pwd -P
			printf '%s\n' "$#" "$@" "$HOME" "$NIX_PATH" "$CODEX_HOME" \
				"$CYDO_TEST_LAUNCH_TOKEN" "${CYDO_TEST_BACKEND_ONLY-unset}"
		} > "$0"
	`, result, "argument with spaces=and equals", "", "last argument"];
	foreach (isolateEnvironment; [false, true])
	{
		ResolvedSandbox sandbox;
		sandbox.isolate_filesystem = false;
		sandbox.isolate_processes = false;
		sandbox.isolate_environment = isolateEnvironment;
		sandbox.env["CODEX_HOME"] = profileRoot;
		sandbox.env[token] = configuredToken;
		auto profile = resolveNativeHistoryProfile(sandbox, rule);
		auto launch = prepareProcessLaunch(sandbox, rule, profile, workDir);
		auto spec = resolvedProcessSpec(launch, argv);

		assert(spec.argv == argv);
		assert(spec.cwd == workDir);
		assert(spec.replaceEnvironment == isolateEnvironment);
		assert(spec.env == ["CODEX_HOME": profileRoot, token: configuredToken]);
		EnvironmentEntry[] expectedBaseline = isolateEnvironment
			? [EnvironmentEntry("HOME", backendHome), EnvironmentEntry("NIX_PATH", nixPath)]
			: null;
		assert(spec.baselineEnv == expectedBaseline);

		version (linux)
		{
			import std.array : join;
			import std.file : readText, remove;
			import ae.sys.file : realPath;
			import std.process : wait;

			auto child = spawnDetached(spec);
			assert(wait(child) == 0);
			auto expected = [realPath(workDir), "3", "argument with spaces=and equals", "",
				"last argument", backendHome, nixPath, profileRoot, configuredToken,
				isolateEnvironment ? "unset" : "backend only"];
			assert(readText(result) == expected.join("\n") ~ "\n");
			remove(result);
		}
	}
}

version (linux)
@("Detached process discards stdin and merges stdout and stderr into one pipe")
unittest
{
	import std.process : wait;
	import cydo.foundation.platform.process : ProcessSpec, ProcessStream, prepareProcessStdio;

	auto spec = ProcessSpec(["/bin/sh", "-ec", `
		test /proc/self/fd/0 -ef /dev/null
		if read -r line; then exit 1; fi
		printf 'stdout\n'
		printf 'stderr\n' >&2
	`], stdin: ProcessStream.discard, stdout: ProcessStream.pipe,
		stderr: ProcessStream.otherOutput);
	auto io = prepareProcessStdio(spec);
	auto child = spawnDetached(spec, io);
	io.closeChildStreams();

	assert(wait(child) == 0);
	assert(!io.parentStdin.isOpen && !io.parentStderr.isOpen);
	assert(io.parentStdout.readln() == "stdout\n");
	assert(io.parentStdout.readln() == "stderr\n");
	assert(io.parentStdout.readln() == "");
}
