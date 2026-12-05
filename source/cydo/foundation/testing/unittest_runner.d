module cydo.foundation.testing.unittest_runner;

version (unittest):

import ae.sys.timing : mainTimer;
import core.exception : AssertError;
import core.runtime : Runtime, UnitTestResult;
import core.stdc.stdio : fprintf, printf, stderr;
import std.process : environment;

import cydo.foundation.testing : externalTestsSkipped, runExternalTests;
import cydo.foundation.platform.signals : initializeProcessSignals;

private extern (C) void _d_print_throwable(Throwable throwable);

shared static this()
{
	Runtime.extendedModuleUnitTester = &runUnitTests;
}

private enum inheritedInputs = [
	"PATH",
	"CYDO_TEST_EXTERNAL",
	"CYDO_TEST_CLAUDE_BIN",
	"CYDO_TEST_CYDO_BIN",
	"CYDO_TEST_GIT_BIN",
	"CYDO_TEST_NIX_BIN",
	"CYDO_TEST_NIX_STATE_DIR",
	"CYDO_TEST_NIX_STORE_FIXTURE",
];

private UnitTestResult runUnitTests()
{
	version (linux)
	{
		if (Runtime.args.length > 1 && (Runtime.args[1] == "sandbox-init" || Runtime.args[1] == "scope-holder"))
		{
			import cydo.cli.program : run;
			run(Runtime.args);
			assert(0);
		}
	}

	import core.sys.posix.stdlib : mkdtemp;
	import std.algorithm : canFind;
	import std.exception : enforce, errnoEnforce;
	import std.file : chdir, exists, getcwd, mkdir, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import ae.sys.file : realPath;

	auto callerCwd = getcwd();
	auto original = environment.toAA();

	// Select the temp parent without initializing Phobos' cached tempDir().
	string parent = "/tmp";
	foreach (name; ["TMPDIR", "TEMP", "TMP"])
	{
		auto candidate = original.get(name, null);
		if (candidate.length && exists(candidate))
		{
			parent = candidate;
			break;
		}
	}
	parent = realPath(parent);
	enforce(!parent.canFind(':'), "Cannot set GIT_CEILING_DIRECTORIES: unittest temp parent contains ':': " ~ parent);
	auto templateName = (buildPath(parent, "cu-XXXXXX") ~ '\0').dup;
	errnoEnforce(mkdtemp(templateName.ptr) !is null, "Cannot create private unittest root");
	auto root = templateName[0 .. $ - 1].idup;
	scope (exit) rmdirRecurse(root);
	auto privateTmp = buildPath(root, "tmp");
	auto privateCwd = buildPath(root, "cwd");
	mkdir(privateTmp);
	mkdir(privateCwd);

	foreach (key; original.byKey)
		if (!inheritedInputs.canFind(key))
			environment.remove(key);
	environment["TMPDIR"] = privateTmp;
	environment["GIT_CONFIG_NOSYSTEM"] = "1";
	// The caller's temp parent may be inside a Git checkout.
	environment["GIT_CEILING_DIRECTORIES"] = root;
	auto baseline = environment.toAA();

	chdir(privateCwd);
	scope (exit) chdir(callerCwd);
	assert(tempDir() == privateTmp ~ "/", "tempDir() was cached before the unittest baseline");

	if ("CYDO_TEST_EXTERNAL" in environment)
	{
		assert(environment["CYDO_TEST_EXTERNAL"] == "1", "CYDO_TEST_EXTERNAL must be unset or 1");
		runExternalTests = true;
	}

	// The server sets this disposition, and Nix builder inheritance can hide its absence.
	initializeProcessSignals();

	UnitTestResult result;
	result.summarize = true;
	foreach (moduleInfo; ModuleInfo)
	{
		if (!moduleInfo)
			continue;
		// Calling moduleInfo.unitTest directly would only invoke the accessor.
		auto testModule = moduleInfo.unitTest;
		if (!testModule)
			continue;

		++result.executed;
		bool passed;
		try
		{
			testModule();
			passed = true;
		}
		catch (Throwable throwable)
		{
			// Match druntime's compact diagnostic for assertions in the tested module.
			auto name = moduleInfo.name;
			auto file = throwable.file;
			if (typeid(throwable) == typeid(AssertError) && name.length
				&& file.length > name.length && file[0 .. name.length] == name)
			{
				auto message = throwable.message;
				printf("%.*s(%llu): [unittest] %.*s\n", cast(int) file.length,
					file.ptr, cast(ulong) throwable.line, cast(int) message.length, message.ptr);
			}
			else
				_d_print_throwable(throwable);
		}

		if (!checkTestBaseline(moduleInfo.name, baseline, privateCwd))
			passed = false;
		if (!checkNoLeakedLoopWork(moduleInfo.name))
			break;
		if (passed)
			++result.passed;
	}
	printf("%llu external tests skipped\n", cast(ulong) externalTestsSkipped);
	return result;
}

private bool checkTestBaseline(string moduleName, const string[string] baseline, string privateCwd)
{
	import std.exception : enforce;
	import std.file : FileException, chdir, getcwd, mkdirRecurse;
	import std.process : environment;
	import std.stdio : diagnostic = stderr;

	const(string[string]) current = environment.toAA();
	foreach (key, value; current)
	{
		auto expected = key in baseline;
		if (expected is null)
		{
			diagnostic.writefln("%s: [unittest] added environment key %s", moduleName, key);
			environment.remove(key);
		}
		else if (value != *expected)
		{
			diagnostic.writefln("%s: [unittest] changed environment key %s", moduleName, key);
			environment[key] = *expected;
		}
	}
	foreach (key, value; baseline)
	{
		if (key !in current)
		{
			diagnostic.writefln("%s: [unittest] removed environment key %s", moduleName, key);
			environment[key] = value;
		}
	}

	auto environmentIntact = current == baseline;
	if (!environmentIntact)
	{
		const(string[string]) restored = environment.toAA();
		enforce(restored == baseline, "Cannot restore unittest environment after " ~ moduleName);
	}

	string cwd;
	try
		cwd = getcwd();
	catch (FileException error)
		diagnostic.writefln("%s: [unittest] cannot read cwd (expected %s): %s",
			moduleName, privateCwd, error.msg);

	if (cwd != privateCwd)
	{
		if (cwd !is null)
			diagnostic.writefln("%s: [unittest] changed cwd to %s (expected %s)", moduleName, cwd, privateCwd);
		mkdirRecurse(privateCwd);
		chdir(privateCwd);
		enforce(getcwd() == privateCwd, "Cannot restore unittest cwd after " ~ moduleName);
	}
	return environmentIntact && cwd == privateCwd;
}

private bool checkNoLeakedLoopWork(string where)
{
	import core.sys.posix.signal : SIGCHLD, SIG_DFL, sigaction, sigaction_t;
	import std.exception : errnoEnforce;

	// ae installs the SIGCHLD handler exactly while asyncWait registrations exist.
	// CyDo installs no SIGCHLD handler in this process.
	sigaction_t action;
	errnoEnforce(sigaction(SIGCHLD, null, &action) == 0, "query SIGCHLD");
	if (action.sa_handler != SIG_DFL)
	{
		fprintf(stderr, "%.*s: [unittest] a test left a child process unawaited (ae asyncWait "
			~ "outstanding), which would stall the next socketManager.loop() and can crash "
			~ "runtime shutdown\n", cast(int) where.length, where.ptr);
		return false;
	}
	if (mainTimer.hasNonDaemonTasks())
	{
		fprintf(stderr, "%.*s: [unittest] a test left a non-daemon ae timer pending, "
			~ "which would stall the next socketManager.loop()\n",
			cast(int) where.length, where.ptr);
		return false;
	}
	return true;
}

unittest
{
	import std.algorithm : canFind, startsWith;
	import std.file : SpanMode, dirEntries, getcwd, isDir, tempDir;
	import std.path : baseName, buildPath, dirName;
	import std.process : environment;
	import cydo.foundation.testing : checkedTestGit;

	assert("HOME" !in environment, "The unittest environment must omit HOME");
	auto cwd = getcwd();
	auto root = dirName(cwd);
	assert(baseName(root).startsWith("cu-"), "Expected a private unittest run root");
	assert(baseName(cwd) == "cwd", "Expected the private unittest working directory");
	assert(dirEntries(cwd, SpanMode.shallow).empty, "The unittest working directory must be empty");

	auto tmp = environment["TMPDIR"];
	assert(tmp == buildPath(root, "tmp"), "TMPDIR must be a sibling of the working directory");
	assert(isDir(tmp), "The private temporary directory must exist");
	assert(tempDir() == tmp ~ "/", "tempDir() must use the private temporary directory");

	assert(environment["GIT_CONFIG_NOSYSTEM"] == "1");
	assert(environment["GIT_CEILING_DIRECTORIES"] == root);
	foreach (key; environment.toAA().byKey)
		assert(inheritedInputs.canFind(key) || key == "TMPDIR" || key == "GIT_CONFIG_NOSYSTEM"
			|| key == "GIT_CEILING_DIRECTORIES",
			"Unexpected key in the unittest environment: " ~ key);

	auto config = checkedTestGit(["config", "--show-scope", "--list"]);
	assert(config.length == 0, "Unexpected Git configuration: " ~ config);
	checkedTestGit(["rev-parse", "--git-dir"], 128);
}
