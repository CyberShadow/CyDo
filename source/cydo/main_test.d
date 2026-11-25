module cydo.main_test;

import cydo.cli.initialize : configTemplate, taskTypesTemplate;
import cydo.runtime.config.paths : configPath, userTaskTypesPath;

import std.algorithm : canFind, sort;
import std.conv : to;
import std.file : SpanMode, chdir, dirEntries, exists, getcwd, mkdirRecurse,
	read, rmdirRecurse, tempDir;
import std.path : buildPath, isAbsolute, relativePath;
import std.process : Config, environment, execute;

private string cydoCli()
{
	auto executable = environment.get("CYDO_TEST_CYDO_BIN", "");
	assert(isAbsolute(executable) && exists(executable),
		"CYDO_TEST_CYDO_BIN must name an existing absolute path. "
		~ "Run nix develop -ic dub build and set CYDO_TEST_CYDO_BIN=$PWD/build/cydo.");
	return executable;
}

private typeof(execute(["true"])) runCydo(string[] arguments)
{
	auto command = ["bash", "-c", "exec \"$1\" \"${@:2}\" 2>&1", "cydo", cydoCli()];
	command ~= arguments;
	return execute(command);
}

private string[string] startupEnvironment()
{
	auto env = environment.toAA();
	foreach (name; ["CYDO_AUTH", "CYDO_AUTH_USER", "CYDO_AUTH_PASS", "CYDO_LISTEN_SOCKET",
		"CYDO_LISTEN_ADDRESS", "CYDO_LISTEN_PORT", "CYDO_TLS_CERT", "CYDO_TLS_KEY"])
		env.remove(name);
	return env;
}

private typeof(execute(["true"])) runCydoServer(string[string] env)
{
	return execute(["timeout", "30", "bash", "-c", "exec \"$1\" server 2>&1", "cydo", cydoCli()],
		env, Config.newEnv);
}

private void withInitCliFixture(string name, void delegate(string root) body)
{
	auto root = buildPath(tempDir(), name);
	if (exists(root))
		rmdirRecurse(root);
	mkdirRecurse(root);
	scope (exit) if (exists(root)) rmdirRecurse(root);

	auto originalCwd = getcwd();
	scope (exit) chdir(originalCwd);
	auto cwd = buildPath(root, "cwd");
	mkdirRecurse(cwd);
	chdir(cwd);

	enum profileVariables = ["HOME", "CLAUDE_CONFIG_DIR", "CODEX_HOME",
		"COPILOT_HOME", "XDG_RUNTIME_DIR", "XDG_DATA_HOME"];
	string[string] originalValues;
	bool[string] originallyPresent;
	foreach (variable; profileVariables)
	{
		originallyPresent[variable] = variable in environment;
		if (originallyPresent[variable])
			originalValues[variable] = environment[variable];
	}
	scope (exit)
		foreach (variable; profileVariables)
			if (originallyPresent[variable])
				environment[variable] = originalValues[variable];
			else
				environment.remove(variable);

	environment["HOME"] = root;
	environment["XDG_RUNTIME_DIR"] = buildPath(root, "runtime");
	environment["XDG_DATA_HOME"] = buildPath(root, "data-home");
	foreach (variable; profileVariables[1 .. 4])
		environment.remove(variable);
	body(root);
}

private void assertFixtureContents(string root, string[] expected)
{
	string[] entries;
	foreach (entry; dirEntries(root, SpanMode.depth))
		entries ~= relativePath(entry.name, root);
	entries.sort;
	assert(entries == expected, "Unexpected fixture contents: " ~ entries.to!string);
}

unittest // The server refuses unauthenticated non-loopback TCP binds before opening the database.
{
	foreach (address; ["*", "0.0.0.0"])
	{
		withInitCliFixture("cydo-main-unauthenticated-bind", (string root)
		{
			auto env = startupEnvironment();
			env["CYDO_AUTH"] = "disabled";
			env["CYDO_LISTEN_ADDRESS"] = address;
			auto result = runCydoServer(env);
			assert(result.status != 0 && result.status != 124, result.output);
			assert(result.output.canFind("CYDO_LISTEN_ADDRESS is '" ~ address ~ "'")
				&& result.output.canFind("CYDO_AUTH=disabled") && result.output.canFind("cydo passwd"), result.output);
			assert(!exists(buildPath(root, "data-home", "cydo", "cydo.db")), result.output);
		});
	}
}

private void assertServerRejectsConfig(string diagnostic)
{
	auto result = runCydoServer(startupEnvironment());
	assert(result.status != 0 && result.status != 124 && result.status != 137, result.output);
	assert(result.output.canFind(configPath() ~ ": " ~ diagnostic ~ ":"), result.output);
	assert(!exists(buildPath(environment["XDG_DATA_HOME"], "cydo", "cydo.db")));
	// The runtime directory would remain even if shutdown removed the PID file.
	assert(!exists(buildPath(environment["XDG_RUNTIME_DIR"], "cydo")));
}

unittest // Malformed YAML aborts startup before creating server state.
{
	import std.file : write;
	import std.path : dirName;

	withInitCliFixture("cydo-main-server-malformed-config", (string root)
	{
		auto path = configPath();
		mkdirRecurse(dirName(path));
		write(path, "x: ]\n");
		assertServerRejectsConfig("syntax error");
	});
}

unittest // A config that exists without read permission also aborts startup.
{
	import core.sys.posix.sys.stat : chmod;
	import core.sys.posix.unistd : geteuid;
	import std.file : write;
	import std.path : dirName;
	import std.string : toStringz;

	if (geteuid() == 0)
		return;

	withInitCliFixture("cydo-main-server-unreadable-config", (string root)
	{
		auto path = configPath();
		mkdirRecurse(dirName(path));
		write(path, "workspaces: {}\n");
		assert(chmod(path.toStringz(), 0) == 0);
		assertServerRejectsConfig("cannot be read");
	});
}

unittest // Startup rejects legacy auth variables, including empty values.
{
	foreach (name; ["CYDO_AUTH_USER", "CYDO_AUTH_PASS"])
		foreach (value; ["", "x"])
			withInitCliFixture("cydo-main-legacy-auth", (string root) {
				auto env = startupEnvironment();
				env[name] = value;
				auto result = runCydoServer(env);
				assert(result.status != 0 && result.status != 124, result.output);
				assert(result.output.canFind(name) && result.output.canFind("cydo passwd")
					&& result.output.canFind("CYDO_AUTH=disabled"), result.output);
				assert(!exists(buildPath(root, "data-home", "cydo", "cydo.db")), result.output);
			});
}

unittest // Only the documented authentication opt-out is accepted.
{
	withInitCliFixture("cydo-main-invalid-auth", (string root) {
		auto env = startupEnvironment();
		env["CYDO_AUTH"] = "yes";
		auto result = runCydoServer(env);
		assert(result.status != 0 && result.status != 124, result.output);
		assert(result.output.canFind("Invalid CYDO_AUTH value 'yes'"), result.output);
	});
}

unittest // A Unix listener starts without any extra authentication settings.
{
	import std.file : symlink;
	import std.path : absolutePath;

	auto defs = absolutePath(environment.get("CYDO_TEST_DEFS", "defs"));
	foreach (disabled; [false, true])
		withInitCliFixture("cydo-main-unix-auth", (string root) {
			import std.file : write;
			import cydo.runtime.config.paths : configDir;

			symlink(defs, "defs");
			mkdirRecurse(configDir());
			write(configPath(), "workspaces: {}\nsandbox: {isolate_filesystem: false, isolate_processes: false}\n");
			auto env = startupEnvironment();
			env["CYDO_LISTEN_SOCKET"] = "http.sock";
			if (disabled)
				env["CYDO_AUTH"] = "disabled";
			enum waitForSocket = `
				"$1" server 2>&1 &
				pid=$!
				trap 'kill "$pid" 2>/dev/null; wait "$pid"' EXIT
				until [ -S http.sock ]; do
					kill -0 "$pid" 2>/dev/null || exit 1
					sleep 0.05
				done
			`;
			auto result = execute(["timeout", "30", "bash", "-c", waitForSocket, "cydo", cydoCli()],
				env, Config.newEnv);
			assert(result.status == 0, result.output);
			assert(result.output.canFind("No password is set") == !disabled, result.output);
		});
}

unittest // Actual Program/FunOpt root help documents init.
{
	withInitCliFixture("cydo-main-init-cli-root-help", (string root)
	{
		auto result = runCydo(["--help"]);
		assert(result.status == 0, result.output);
		assert(result.output.canFind("init") && result.output.canFind("Install documented"));
		assertFixtureContents(root, ["cwd"]);
	});
}

unittest // Actual init dispatch writes its canonical pair.
{
	withInitCliFixture("cydo-main-init-cli-success", (string root)
	{
		auto result = runCydo(["init"]);
		assert(result.status == 0, result.output);
		assertFixtureContents(root, [".config", ".config/cydo", ".config/cydo/config.yaml",
			".config/cydo/task-types.yaml", "cwd"]);
		assert(cast(string) read(configPath()) == configTemplate);
		assert(cast(string) read(userTaskTypesPath()) == taskTypesTemplate);
	});
}

unittest // Action help and rejected arguments leave the fixture untouched.
{
	withInitCliFixture("cydo-main-init-cli-no-side-effects", (string root)
	{
		auto help = runCydo(["init", "--help"]);
		assert(help.status == 0, help.output);
		assert(help.output.canFind("Usage: cydo init")
			&& help.output.canFind("Install documented user configuration templates."), help.output);
		assertFixtureContents(root, ["cwd"]);

		auto option = runCydo(["init", "--unknown"]);
		assert(option.status != 0 && option.output.canFind("Unrecognized option"), option.output);
		assertFixtureContents(root, ["cwd"]);

		auto positional = runCydo(["init", "unexpected"]);
		assert(positional.status != 0 && positional.output.canFind("Extra parameters"), positional.output);
		assertFixtureContents(root, ["cwd"]);
	});
}

unittest // Init rejects invalid native history profile overrides before writing.
{
	withInitCliFixture("cydo-main-init-cli-invalid-profiles", (string root)
	{
		foreach (name; ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "COPILOT_HOME"])
		{
			environment[name] = "";
			auto empty = runCydo(["init"]);
			assert(empty.status != 0 && empty.output.canFind(name ~ " must not be empty"), empty.output);
			assertFixtureContents(root, ["cwd"]);

			environment[name] = "relative";
			auto relative = runCydo(["init"]);
			assert(relative.status != 0 && relative.output.canFind(name ~ " must be an absolute path"),
				relative.output);
			assertFixtureContents(root, ["cwd"]);
			environment.remove(name);
		}
	});
}

unittest // Init requires an existing absolute HOME before writing.
{
	withInitCliFixture("cydo-main-init-cli-invalid-home", (string root)
	{
		environment.remove("HOME");
		auto missing = runCydo(["init"]);
		assert(missing.status != 0 && missing.output.canFind("requires a nonempty effective HOME"),
			missing.output);
		assertFixtureContents(root, ["cwd"]);

		environment["HOME"] = "relative";
		auto relative = runCydo(["init"]);
		assert(relative.status != 0 && relative.output.canFind("requires an absolute effective HOME"),
			relative.output);
		assertFixtureContents(root, ["cwd"]);

		environment["HOME"] = buildPath(root, "missing-home");
		auto nonexistent = runCydo(["init"]);
		assert(nonexistent.status != 0 && nonexistent.output.canFind("project path must be an existing directory"),
			nonexistent.output);
		assertFixtureContents(root, ["cwd"]);
	});
}

unittest // Passwd stores a verifier for the password read from stdin.
{
	import cydo.auth.credential : loadCredential, verifyPassword;

	withInitCliFixture("cydo-main-passwd-cli-success", (string root)
	{
		enum password = "test password from stdin";
		auto result = execute(["bash", "-c", "exec \"$1\" passwd <<< \"$2\" 2>&1",
			"cydo", cydoCli(), password]);
		assert(result.status == 0, result.output);

		auto path = buildPath(root, "data-home", "cydo", "password.json");
		assert(!(cast(string) read(path)).canFind(password));
		auto credential = loadCredential(path).get;
		assert(verifyPassword(password, credential));
	});
}

unittest // Passwd rejects an empty input line without creating a credential.
{
	withInitCliFixture("cydo-main-passwd-cli-empty", (string root)
	{
		auto result = execute(["bash", "-c", "exec \"$1\" passwd <<< '' 2>&1",
			"cydo", cydoCli()]);
		assert(result.status != 0 && result.output.canFind("Password must not be empty."),
			result.output);
		assert(!exists(buildPath(root, "data-home", "cydo", "password.json")));
	});
}

unittest // Interrupting passwd at either prompt restores terminal echo.
{
	import core.sys.posix.fcntl : O_CLOEXEC, O_NOCTTY, O_RDWR, open;
	import core.sys.posix.poll : POLLIN, poll, pollfd;
	import core.sys.posix.signal : SIGHUP, SIGINT, SIGKILL, SIGPIPE, SIGQUIT, SIGTERM;
	import core.sys.posix.stdlib : grantpt, posix_openpt, ptsname, unlockpt;
	import core.sys.posix.termios : ECHO, tcgetattr, termios;
	import core.sys.posix.unistd : close, read, write;
	import core.thread : Thread;
	import core.time : MonoTime, msecs, seconds;
	import std.exception : errnoEnforce;
	import std.process : kill, spawnProcess, tryWait, wait;
	import std.stdio : File;

	withInitCliFixture("cydo-main-passwd-cli-interrupt", (string root)
	{
		foreach (signal; [SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGPIPE])
		foreach (prompt; ["New password: ", "Confirm password: "])
		{
			auto master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
			errnoEnforce(master >= 0, "Open PTY master");
			scope (exit) close(master);
			errnoEnforce(grantpt(master) == 0 && unlockpt(master) == 0, "Unlock PTY slave");
			auto path = ptsname(master);
			errnoEnforce(path !is null, "Find PTY slave");
			auto slave = open(path, O_RDWR | O_NOCTTY | O_CLOEXEC);
			errnoEnforce(slave >= 0, "Open PTY slave");
			File terminal;
			terminal.fdopen(slave, "r+");
			termios settings;
			errnoEnforce(tcgetattr(terminal.fileno, &settings) == 0, "Read initial PTY settings");
			assert(settings.c_lflag & ECHO);

			auto child = spawnProcess([cydoCli(), "passwd"], terminal, terminal, terminal, null,
				Config.retainStdin | Config.retainStdout | Config.retainStderr);
			bool reaped;
			scope (exit)
				if (!reaped)
				{
					kill(child, SIGKILL);
					wait(child);
				}

			string output;
			auto deadline = MonoTime.currTime + 5.seconds;
			while (!output.canFind(prompt))
			{
				auto remaining = deadline - MonoTime.currTime;
				assert(remaining.total!"msecs" > 0, "Timed out waiting for " ~ prompt);
				auto descriptor = pollfd(master, POLLIN, 0);
				auto ready = poll(&descriptor, 1, cast(int) remaining.total!"msecs");
				assert(ready == 1 && (descriptor.revents & POLLIN), "Waiting for " ~ prompt);
				char[256] buffer;
				auto size = read(master, buffer.ptr, buffer.length);
				assert(size > 0);
				output ~= buffer[0 .. size];
				if (prompt == "Confirm password: " && output.canFind("New password: "))
				{
					enum input = "first password\n";
					assert(write(master, input.ptr, input.length) == input.length);
					output = "";
				}
			}
			errnoEnforce(tcgetattr(terminal.fileno, &settings) == 0, "Read hidden PTY settings");
			assert(!(settings.c_lflag & ECHO));

			kill(child, signal);
			auto exitDeadline = MonoTime.currTime + 5.seconds;
			while (MonoTime.currTime < exitDeadline)
			{
				auto result = tryWait(child);
				if (result.terminated)
				{
					reaped = true;
					assert(result.status == -signal);
					break;
				}
				Thread.sleep(10.msecs);
			}
			assert(reaped, "passwd did not terminate after signal");
			errnoEnforce(tcgetattr(terminal.fileno, &settings) == 0, "Read restored PTY settings");
			assert(settings.c_lflag & ECHO, "passwd left echo disabled after signal " ~ signal.to!string);
			assert(!exists(buildPath(root, "data-home", "cydo", "password.json")));
		}
	});
}
