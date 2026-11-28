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

/// An owned temporary directory for fixtures.
struct TestDir
{
	private string root;

	@disable this(this);

	this(string name)
	{
		import core.sys.posix.stdlib : mkdtemp;
		import std.exception : errnoEnforce;
		import std.file : tempDir;
		import std.path : absolutePath, buildPath;

		auto templateName = (buildPath(absolutePath(tempDir()), name ~ "-XXXXXX") ~ '\0').dup;
		errnoEnforce(mkdtemp(templateName.ptr) !is null, "Cannot create test directory");
		root = templateName[0 .. $ - 1].idup;
	}

	string path() const
	{
		assert(root.length);
		return root;
	}

	string sub(string child) const
	{
		import std.file : mkdirRecurse;
		import std.path : buildPath;

		auto result = buildPath(path, child);
		mkdirRecurse(result);
		return result;
	}

	~this()
	{
		import std.file : rmdirRecurse;

		if (root.length)
			rmdirRecurse(root);
	}
}

struct ScopedEnv
{
	private string[string] previous;

	@disable this(this);

	this(string[string] values)
	{
		import std.process : environment;

		foreach (key, value; values)
		{
			previous[key] = environment.get(key);
			if (value is null)
				environment.remove(key);
			else
				environment[key] = value;
		}
	}

	~this()
	{
		import std.process : environment;

		foreach (key, value; previous)
		{
			if (value is null)
				environment.remove(key);
			else
				environment[key] = value;
		}
	}
}

unittest
{
	import std.process : environment;

	enum key = "CYDO_TEST_SCOPED_ENV";
	auto initialEnv = ScopedEnv([key: "original"]);
	{
		auto env = ScopedEnv([key: "temporary"]);
		assert(environment.get(key) == "temporary");
	}
	assert(environment.get(key) == "original");
}

unittest
{
	import std.process : environment;

	enum key = "CYDO_TEST_SCOPED_ENV";
	auto initialEnv = ScopedEnv([key: cast(string) null]);
	{
		auto env = ScopedEnv([key: "temporary"]);
		assert(environment.get(key) == "temporary");
	}
	assert(key !in environment);
}

unittest
{
	import std.process : environment;

	auto initialEnv = ScopedEnv(["HOME": cast(string) null]);
	{
		auto env = ScopedEnv(["HOME": cast(string) null]);
		assert("HOME" !in environment);
	}
	assert("HOME" !in environment);
}

unittest
{
	import std.process : environment;

	enum key = "CYDO_TEST_SCOPED_ENV";
	auto initialEnv = ScopedEnv([key: ""]);
	{
		auto env = ScopedEnv([key: "temporary"]);
		assert(environment.get(key) == "temporary");
	}
	assert(key in environment);
	assert(environment[key].length == 0);
}

string repositoryTestPath(string relativePath)
{
	import std.file : exists, thisExePath;
	import std.path : buildPath, dirName;

	auto directory = dirName(thisExePath());
	while (true)
	{
		auto path = buildPath(directory, relativePath);
		if (exists(path))
			return path;
		auto parent = dirName(directory);
		if (parent == directory)
			break;
		directory = parent;
	}
	assert(false, "Cannot locate repository fixture " ~ relativePath);
}

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import std.file : chdir, getcwd, mkdir, mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto name = "cydo-decoy-" ~ randomUUID().toString();
	auto root = buildPath(tempDir(), name);
	mkdir(root);
	scope (exit) rmdirRecurse(root);
	mkdirRecurse(buildPath(root, "defs"));
	auto decoy = buildPath("defs", name);
	write(buildPath(root, decoy), "");
	auto cwd = getcwd();
	chdir(root);
	scope (exit) chdir(cwd);
	assertThrown!AssertError(repositoryTestPath(decoy));
}

string checkedTestGit(string[] args, int expectedStatus = 0)
{
	import std.array : join;
	import std.conv : to;
	import std.process : execute;

	auto result = execute(["git"] ~ args);
	assert(result.status == expectedStatus,
		"git " ~ args.join(" ") ~ " exited " ~ result.status.to!string
		~ ", expected " ~ expectedStatus.to!string ~ ": " ~ result.output);
	return result.output;
}

ScopedEnv testGitEnvironment()
{
	import std.string : splitLines;

	// Interim until the U4 runner baseline unsets HOME and XDG variables
	// and sets GIT_CONFIG_NOSYSTEM. U4 removes this config suppression.
	string[string] overrides = [
		"GIT_CONFIG_GLOBAL": "/dev/null",
		"GIT_CONFIG_NOSYSTEM": "1",
		"GIT_CONFIG": null,
		"GIT_CONFIG_COUNT": null,
		"GIT_CONFIG_PARAMETERS": null,
		"GIT_ATTR_NOSYSTEM": "1",
	];
	string[] localVars;
	{
		auto discoveryEnv = ScopedEnv(overrides);
		localVars = checkedTestGit(["rev-parse", "--local-env-vars"]).splitLines();
	}
	foreach (name; localVars)
		overrides[name] = null;
	overrides["GIT_NAMESPACE"] = null;
	overrides["GIT_CEILING_DIRECTORIES"] = null;
	return ScopedEnv(overrides);
}

void requireUnprivilegedTestRunner()
{
	import core.sys.posix.unistd : geteuid;

	assert(geteuid() != 0, "Permission tests need a non-root runner to observe filesystem access denial");
}

void initTestRepo(scope ref const(ScopedEnv) gitEnv, string path, string[] initOptions = [])
{
	checkedTestGit(["-C", path, "init", "-q", "--template=", "-b", "master"] ~ initOptions);
	foreach (key, value; [
		"user.name": "CyDo Test",
		"user.email": "test@example.com",
		"commit.gpgsign": "false",
	])
		checkedTestGit(["-C", path, "config", "--local", key, value]);
}
