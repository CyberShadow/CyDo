module cydo.main_test;

version (unittest) import cydo.foundation.testing : ScopedEnv, repositoryTestPath, requireUnprivilegedTestRunner, TestDir;

import cydo.cli.initialize : configTemplate, taskTypesTemplate;
import cydo.runtime.config.paths : configPath, userTaskTypesPath;

import std.algorithm : canFind, sort;
import std.conv : to;
import std.file : SpanMode, chdir, dirEntries, exists, getcwd, mkdirRecurse,
	read, rmdirRecurse, tempDir;
import std.path : buildPath, relativePath;
import std.process : Config, environment, execute;

version (unittest):

import cydo.foundation.testing : externalTestsEnabled, HangGuard, hangTimeout, requiredPin, testGitEnvironment;

private typeof(execute(["true"])) runCydo(string cli, string[] arguments)
{
	auto command = ["bash", "-c", "exec \"$1\" \"${@:2}\" 2>&1", "cydo", cli];
	command ~= arguments;
	return execute(command);
}

unittest // MCP reports an unknown version when only the working directory supplies one.
{
	if (!externalTestsEnabled("MCP reports an unknown version when only the working directory supplies one"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	import ae.net.asockets : socketManager;
	import ae.sys.process : asyncWait;
	import core.sys.posix.signal : signalChild = kill, SIGKILL;
	import std.exception : errnoEnforce;
	import std.file : copy, mkdir, write;
	import std.json : parseJSON;
	import std.path : absolutePath;
	import std.process : Redirect, pipeProcess, wait;
	import std.typecons : Yes;

	auto scratch = TestDir("v");
	auto root = scratch.path;

	auto executableDir = buildPath(root, "bin");
	auto cwd = buildPath(root, "cwd");
	mkdir(executableDir);
	mkdir(cwd);
	auto executable = buildPath(executableDir, "cydo");
	copy(cli, executable, Yes.preserveAttributes);
	write(buildPath(cwd, "cydo-version.txt"), "0.0.987");

	enum initialize = `{"jsonrpc":"2.0","id":1,"method":"initialize","params":`
		~ `{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"cydo-cli-test","version":"1"}}}`;
	auto pipes = pipeProcess([executable, "mcp-server"], Redirect.all, null, Config.newEnv, cwd);
	auto child = pipes.pid;
	auto pid = child.processID;
	bool awaiting, reaped;
	scope (failure)
		if (!reaped)
		{
			signalChild(pid, SIGKILL);
			if (awaiting)
				socketManager.loop();
			else
				wait(child);
		}
	auto guard = HangGuard("MCP server exit after stdin closed", {
		signalChild(pid, SIGKILL);
	});
	scope (exit) guard.cancel();
	int status;
	asyncWait(child, (int code) {
		reaped = true;
		status = code;
		guard.cancel();
	});
	awaiting = true;

	pipes.stdin.writeln(initialize);
	pipes.stdin.close();
	socketManager.loop();
	guard.assertNotFired();
	assert(status == 0, "MCP server failed: " ~ pipes.stderr.readln());
	auto output = pipes.stdout.readln();
	auto response = parseJSON(output);
	assert(response["id"].integer == 1, output);
	assert(response["result"]["serverInfo"]["version"].str == "unknown",
		"Expected unknown MCP version: " ~ output);
}

private string[string] startupEnvironment()
{
	auto env = environment.toAA();
	foreach (name; ["CYDO_AUTH", "CYDO_AUTH_USER", "CYDO_AUTH_PASS", "CYDO_LISTEN_SOCKET",
		"CYDO_LISTEN_ADDRESS", "CYDO_LISTEN_PORT", "CYDO_TLS_CERT", "CYDO_TLS_KEY", "CYDO_CONTENT_HOST"])
		env.remove(name);
	return env;
}

// Kill the process group on timeout, since startup defers SIGTERM.
private typeof(execute(["true"])) runCydoServer(string cli, string[string] env)
{
	return execute(["timeout", "--signal=KILL", hangTimeout.total!"seconds".to!string, "bash", "-c", "exec \"$1\" server 2>&1", "cydo", cli],
		env, Config.newEnv);
}

private void withInitCliFixture(void delegate(string root) body)
{
	// The 48-byte /cu-XXXXXX/tmp/-XXXXXX/cydo/control/control.sock suffix leaves 59 bytes for the caller parent.
	auto scratch = TestDir("");
	auto root = scratch.path;

	auto originalCwd = getcwd();
	scope (exit) chdir(originalCwd);
	auto cwd = buildPath(root, "cwd");
	mkdirRecurse(cwd);
	chdir(cwd);

	auto env = ScopedEnv([
		"HOME": root,
		"XDG_RUNTIME_DIR": root,
		"XDG_DATA_HOME": buildPath(root, "data-home"),
		"CLAUDE_CONFIG_DIR": null,
		"CODEX_HOME": null,
		"COPILOT_HOME": null,
	]);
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
	if (!externalTestsEnabled("The server refuses unauthenticated non-loopback TCP binds before opening the database"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	foreach (address; ["*", "0.0.0.0"])
	{
		withInitCliFixture((string root)
		{
			auto env = startupEnvironment();
			env["CYDO_AUTH"] = "disabled";
			env["CYDO_LISTEN_ADDRESS"] = address;
			auto result = runCydoServer(cli, env);
			assert(result.status != 0 && result.status != 124, result.output);
			assert(result.output.canFind("CYDO_LISTEN_ADDRESS is '" ~ address ~ "'")
				&& result.output.canFind("CYDO_AUTH=disabled") && result.output.canFind("cydo passwd"), result.output);
			assert(!exists(buildPath(root, "data-home", "cydo", "cydo.db")), result.output);
		});
	}
}

unittest // Startup rejects an invalid or unauthenticated content host.
{
	if (!externalTestsEnabled("Startup rejects an invalid or unauthenticated content host")) return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");

	withInitCliFixture((string root)
	{
		auto env = startupEnvironment();
		foreach (host; ["content.example:443", "content.\xFFexample"])
		{
			env["CYDO_CONTENT_HOST"] = host;
			auto invalid = runCydoServer(cli, env);
			assert(invalid.status != 0 && invalid.status != 124, invalid.output);
			assert(invalid.output.canFind("Invalid CYDO_CONTENT_HOST. Use a lowercase DNS hostname without a port."),
				invalid.output);
			assert(!exists(buildPath(root, "data-home", "cydo", "cydo.db")), invalid.output);
		}

		env["CYDO_AUTH"] = "disabled";
		env["CYDO_CONTENT_HOST"] = "content.example";
		auto unauthenticated = runCydoServer(cli, env);
		assert(unauthenticated.status != 0 && unauthenticated.status != 124, unauthenticated.output);
		assert(unauthenticated.output.canFind("CYDO_CONTENT_HOST cannot be set with CYDO_AUTH=disabled"),
			unauthenticated.output);
		assert(!exists(buildPath(root, "data-home", "cydo", "cydo.db")), unauthenticated.output);
	});
}

private void assertServerRejectsConfig(string cli, string path, string diagnostic)
{
	auto result = runCydoServer(cli, startupEnvironment());
	assert(result.status != 0 && result.status != 124 && result.status != 137, result.output);
	assert(result.output.canFind(path ~ ": " ~ diagnostic ~ ":"), result.output);
	assert(!exists(buildPath(environment["XDG_DATA_HOME"], "cydo", "cydo.db")));
	// The runtime directory would remain even if shutdown removed the PID file.
	assert(!exists(buildPath(environment["XDG_RUNTIME_DIR"], "cydo")));
}

unittest // Malformed YAML aborts startup before creating server state.
{
	if (!externalTestsEnabled("Malformed YAML aborts startup before creating server state"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import std.file : write;
	import std.path : dirName;

	withInitCliFixture((string root)
	{
		auto path = configPath(buildPath(root, ".config", "cydo"));
		mkdirRecurse(dirName(path));
		write(path, "x: ]\n");
		assertServerRejectsConfig(cli, path, "syntax error");
	});
}

unittest // A config that exists without read permission also aborts startup.
{
	if (!externalTestsEnabled("A config that exists without read permission also aborts startup"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import core.sys.posix.sys.stat : chmod;

	import std.file : write;
	import std.path : dirName;
	import std.string : toStringz;

	requireUnprivilegedTestRunner();

	withInitCliFixture((string root)
	{
		auto path = configPath(buildPath(root, ".config", "cydo"));
		mkdirRecurse(dirName(path));
		write(path, "workspaces: {}\n");
		assert(chmod(path.toStringz(), 0) == 0);
		assertServerRejectsConfig(cli, path, "cannot be read");
	});
}

unittest // Startup rejects legacy auth variables, including empty values.
{
	if (!externalTestsEnabled("Startup rejects legacy auth variables, including empty values"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	foreach (name; ["CYDO_AUTH_USER", "CYDO_AUTH_PASS"])
		foreach (value; ["", "x"])
			withInitCliFixture((string root) {
				auto env = startupEnvironment();
				env[name] = value;
				auto result = runCydoServer(cli, env);
				assert(result.status != 0 && result.status != 124, result.output);
				assert(result.output.canFind(name) && result.output.canFind("cydo passwd")
					&& result.output.canFind("CYDO_AUTH=disabled"), result.output);
				assert(!exists(buildPath(root, "data-home", "cydo", "cydo.db")), result.output);
			});
}

unittest // Only the documented authentication opt-out is accepted.
{
	if (!externalTestsEnabled("Only the documented authentication opt-out is accepted"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	withInitCliFixture((string root) {
		auto env = startupEnvironment();
		env["CYDO_AUTH"] = "yes";
		auto result = runCydoServer(cli, env);
		assert(result.status != 0 && result.status != 124, result.output);
		assert(result.output.canFind("Invalid CYDO_AUTH value 'yes'"), result.output);
	});
}

unittest // A Unix listener starts without any extra authentication settings.
{
	if (!externalTestsEnabled("A Unix listener starts without any extra authentication settings"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import std.file : symlink;
	import std.path : absolutePath;

	auto defs = repositoryTestPath("defs");
	foreach (disabled; [false, true])
		withInitCliFixture((string root) {
			import std.file : write;

			symlink(defs, "defs");
			mkdirRecurse(buildPath(root, ".config", "cydo"));
			write(configPath(buildPath(root, ".config", "cydo")), "workspaces: {}\nsandbox: {isolate_filesystem: false, isolate_processes: false}\n");
			auto socketPath = makeStaleControlSocket(root);
			auto env = startupEnvironment();
			env["CYDO_LISTEN_SOCKET"] = "http.sock";
			env["TMPDIR"] = root;
			if (disabled)
				env["CYDO_AUTH"] = "disabled";
			enum waitForSocket = `
				ln "$2" stale-control.sock || exit 1
				"$1" server 2>&1 &
				pid=$!
				trap 'kill "$pid" 2>/dev/null; wait "$pid"' EXIT
				until [[ -S "$2" && ! "$2" -ef stale-control.sock ]]; do
					kill -0 "$pid" 2>/dev/null || exit 1
					sleep 0.05
				done
				"$1" open 2>&1
				test "$?" -eq 1
			`;
			auto result = execute(["timeout", "--signal=KILL", hangTimeout.total!"seconds".to!string, "bash", "-c", waitForSocket, "cydo", cli, socketPath],
				env, Config.newEnv);
			assert(result.status == 0, result.output);
			assert(result.output.canFind("No password is set") == !disabled, result.output);
			enum diagnostic = "CyDo is listening on a unix socket (CYDO_LISTEN_SOCKET), so "
				~ "`cydo open` cannot know its address. Open CyDo through your reverse proxy and log in "
				~ "with the password set by `cydo passwd`.";
			import std.string : splitLines;
			assert(result.output.splitLines.canFind(diagnostic), result.output);
			assert(!result.output.canFind("Unknown field") && !result.output.canFind("Exception@"),
				result.output);
			assert(!exists(socketPath), "Graceful shutdown must remove the replacement control socket.");
		});
}

unittest // Actual Program/FunOpt root help documents init.
{
	if (!externalTestsEnabled("Actual Program/FunOpt root help documents init"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	withInitCliFixture((string root)
	{
		auto result = runCydo(cli, ["--help"]);
		assert(result.status == 0, result.output);
		assert(result.output.canFind("init") && result.output.canFind("Install documented"));
		assertFixtureContents(root, ["cwd"]);
	});
}

unittest // Actual init dispatch writes its canonical pair.
{
	if (!externalTestsEnabled("Actual init dispatch writes its canonical pair"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	withInitCliFixture((string root)
	{
		auto result = runCydo(cli, ["init"]);
		assert(result.status == 0, result.output);
		assertFixtureContents(root, [".config", ".config/cydo", ".config/cydo/config.yaml",
			".config/cydo/task-types.yaml", "cwd"]);
		assert(cast(string) read(configPath(buildPath(root, ".config", "cydo"))) == configTemplate);
		assert(cast(string) read(userTaskTypesPath(buildPath(root, ".config", "cydo"))) == taskTypesTemplate);
	});
}

unittest // Action help and rejected arguments leave the fixture untouched.
{
	if (!externalTestsEnabled("Action help and rejected arguments leave the fixture untouched"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	withInitCliFixture((string root)
	{
		auto help = runCydo(cli, ["init", "--help"]);
		assert(help.status == 0, help.output);
		assert(help.output.canFind("Usage: cydo init")
			&& help.output.canFind("Install documented user configuration templates."), help.output);
		assertFixtureContents(root, ["cwd"]);

		auto option = runCydo(cli, ["init", "--unknown"]);
		assert(option.status != 0 && option.output.canFind("Unrecognized option"), option.output);
		assertFixtureContents(root, ["cwd"]);

		auto positional = runCydo(cli, ["init", "unexpected"]);
		assert(positional.status != 0 && positional.output.canFind("Extra parameters"), positional.output);
		assertFixtureContents(root, ["cwd"]);
	});
}

unittest // Init rejects invalid native history profile overrides before writing.
{
	if (!externalTestsEnabled("Init rejects invalid native history profile overrides before writing"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	withInitCliFixture((string root)
	{
		foreach (name; ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "COPILOT_HOME"])
		{
			environment[name] = "";
			auto empty = runCydo(cli, ["init"]);
			assert(empty.status != 0 && empty.output.canFind(name ~ " must not be empty"), empty.output);
			assertFixtureContents(root, ["cwd"]);

			environment[name] = "relative";
			auto relative = runCydo(cli, ["init"]);
			assert(relative.status != 0 && relative.output.canFind(name ~ " must be an absolute path"),
				relative.output);
			assertFixtureContents(root, ["cwd"]);
			environment.remove(name);
		}
	});
}

unittest // Init requires an existing absolute HOME before writing.
{
	if (!externalTestsEnabled("Init requires an existing absolute HOME before writing"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	withInitCliFixture((string root)
	{
		environment.remove("HOME");
		auto missing = runCydo(cli, ["init"]);
		assert(missing.status != 0 && missing.output.canFind("requires a nonempty HOME"),
			missing.output);
		assertFixtureContents(root, ["cwd"]);

		environment["HOME"] = "relative";
		auto relative = runCydo(cli, ["init"]);
		assert(relative.status != 0 && relative.output.canFind("requires an absolute HOME"),
			relative.output);
		assertFixtureContents(root, ["cwd"]);

		environment["HOME"] = buildPath(root, "missing-home");
		auto nonexistent = runCydo(cli, ["init"]);
		assert(nonexistent.status != 0 && nonexistent.output.canFind("project path must be an existing directory"),
			nonexistent.output);
		assertFixtureContents(root, ["cwd"]);
	});
}

version (unittest) private string makeStaleControlSocket(string root)
{
	import cydo.runtime.launch.types : RuntimeDirBase;
	import cydo.runtime.launch.control_directory : prepareControlDirectory;
	import std.socket : AddressFamily, Socket, SocketType, UnixAddress;

	auto directory = prepareControlDirectory(RuntimeDirBase(root, "cydo"));
	assert(directory == buildPath(root, "cydo", "control"));
	auto path = buildPath(directory, "control.sock");
	auto listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
	listener.bind(new UnixAddress(path));
	listener.listen(1);
	listener.close();
	assert(exists(path));
	return path;
}

unittest // Open reports a stopped server for both missing and stale control sockets.
{
	if (!externalTestsEnabled("Open reports a stopped server for both missing and stale control sockets"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import cydo.runtime.launch.control_directory : prepareControlDirectory;
	import cydo.runtime.launch.types : RuntimeDirBase;
	import std.file : write;
	import std.string : strip;

	foreach (stale; [false, true])
		withInitCliFixture((string root) {
			mkdirRecurse(buildPath(root, ".config", "cydo"));
			write(configPath(buildPath(root, ".config", "cydo")), "workspaces: {}\n");
			auto path = stale ? makeStaleControlSocket(root)
				: buildPath(prepareControlDirectory(RuntimeDirBase(root, "cydo")), "control.sock");
			auto result = runCydo(cli, ["open"]);
			assert(result.status == 1 && result.output.strip()
				== "CyDo server is not running (no control socket at " ~ path ~ ")", result.output);
		});
}

unittest // Open reports a control socket symlink loop as a connection failure.
{
	if (!externalTestsEnabled("Open reports a control socket symlink loop as a connection failure"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import cydo.runtime.launch.control_directory : prepareControlDirectory;
	import cydo.runtime.launch.types : RuntimeDirBase;
	import std.algorithm : startsWith;
	import std.file : symlink, write;

	withInitCliFixture((string root) {
		mkdirRecurse(buildPath(root, ".config", "cydo"));
		write(configPath(buildPath(root, ".config", "cydo")), "workspaces: {}\n");
		auto directory = prepareControlDirectory(RuntimeDirBase(root, "cydo"));
		auto path = buildPath(directory, "control.sock");
		symlink("control.sock", path);
		auto result = runCydo(cli, ["open"]);
		assert(result.status == 1 && result.output.startsWith(
			"Could not connect to the CyDo control socket at " ~ path ~ ": "), result.output);
	});
}

unittest // Open creates a missing XDG runtime directory and its CyDo child with mode 0700.
{
	if (!externalTestsEnabled("Open creates a missing XDG runtime directory and its CyDo child with mode 0700"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import std.conv : octal;
	import std.file : getAttributes, write;
	import std.string : strip;

	foreach (mask; ["0002", "0777"])
		withInitCliFixture((string root) {
			mkdirRecurse(buildPath(root, ".config", "cydo"));
			write(configPath(buildPath(root, ".config", "cydo")), "workspaces: {}\n");
			auto xdg = buildPath(root, "r");
			environment["XDG_RUNTIME_DIR"] = xdg;
			auto runtime = buildPath(xdg, "cydo");
			auto socketPath = buildPath(runtime, "control", "control.sock");
			assert(!exists(xdg));
			auto result = execute(["bash", "-c", "umask \"$2\" && exec \"$1\" open 2>&1",
				"cydo", cli, mask]);
			assert(result.status == 1 && result.output.strip()
				== "CyDo server is not running (no control socket at " ~ socketPath ~ ")", result.output);
			assert((getAttributes(xdg) & octal!7777) == octal!700);
			assert((getAttributes(runtime) & octal!7777) == octal!700);
		});
}

unittest // A missing XDG runtime parent is a CLI error and no ancestors are created.
{
	if (!externalTestsEnabled("A missing XDG runtime parent is a CLI error and no ancestors are created"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import std.file : write;
	import std.string : strip;

	withInitCliFixture((string root) {
		mkdirRecurse(buildPath(root, ".config", "cydo"));
		write(configPath(buildPath(root, ".config", "cydo")), "workspaces: {}\n");
		auto parent = buildPath(root, "missing");
		auto xdg = buildPath(parent, "runtime");
		environment["XDG_RUNTIME_DIR"] = xdg;
		auto expected = "XDG_RUNTIME_DIR requires an existing parent directory: "
			~ parent ~ " (for " ~ xdg ~ ")";
		auto opened = runCydo(cli, ["open"]);
		assert(opened.status == 1 && opened.output.strip() == expected, opened.output);
		auto saved = execute(["bash", "-c", "exec \"$1\" passwd <<< 'test password' 2>&1", "cydo", cli]);
		assert(saved.status == 1 && saved.output.strip() == expected, saved.output);
		assert(!exists(parent));
	});
}

unittest // Passwd stores a verifier from stdin even with a missing or stale control socket.
{
	if (!externalTestsEnabled("Passwd stores a verifier from stdin even with a missing or stale control socket"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import cydo.auth.credential : loadCredential, verifyPassword;

	foreach (stale; [false, true])
		withInitCliFixture((string root) {
			if (stale)
				makeStaleControlSocket(root);
			enum password = "test password from stdin";
			auto result = execute(["bash", "-c", "exec \"$1\" passwd <<< \"$2\" 2>&1",
				"cydo", cli, password]);
			assert(result.status == 0, result.output);
			assert(result.output.canFind("Password saved. Start the server to apply it."),
				result.output);

			auto path = buildPath(root, "data-home", "cydo", "password.json");
			assert(!(cast(string) read(path)).canFind(password));
			auto credential = loadCredential(path).get;
			assert(verifyPassword(password, credential));
		});
}

unittest // First startup uses private directories under a user-private-group umask.
{
	if (!externalTestsEnabled("First startup uses private directories under a user-private-group umask"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import std.conv : octal;
	import std.file : getAttributes, symlink, write;
	import std.path : absolutePath;
	import std.string : splitLines;

	auto defs = repositoryTestPath("defs");
	foreach (disabled; [false, true])
		withInitCliFixture((string root) {
			symlink(defs, "defs");
			mkdirRecurse(buildPath(root, ".config", "cydo"));
			write(configPath(buildPath(root, ".config", "cydo")), "workspaces: {}\nsandbox: {isolate_filesystem: false, isolate_processes: false}\n");
			auto env = startupEnvironment();
			env["CYDO_LISTEN_SOCKET"] = "http.sock";
			env["TMPDIR"] = root;
			if (disabled)
				env["CYDO_AUTH"] = "disabled";
			auto runtime = buildPath(root, "cydo");
			auto control = buildPath(runtime, "control");
			enum launch = `
				set -e
				umask 0002
				"$1" server 2>&1 &
				pid=$!
				trap 'kill "$pid" 2>/dev/null; wait "$pid"' EXIT
				until [[ -S "$2" ]]; do
					kill -0 "$pid" 2>/dev/null || exit 1
					sleep 0.05
				done
				XDG_DATA_HOME="$3" "$1" passwd <<< 'different data dir'
				"$1" passwd <<< 'test password'
			`;
			auto result = execute(["timeout", "--signal=KILL", hangTimeout.total!"seconds".to!string, "bash", "-c", launch, "cydo", cli,
				buildPath(control, "control.sock"), buildPath(root, "other-data")], env, Config.newEnv);
			assert(result.status == 0, result.output);
			assert((getAttributes(runtime) & octal!7777) == octal!700);
			assert((getAttributes(control) & octal!7777) == octal!700);
			auto lines = result.output.splitLines;
			if (disabled)
			{
				enum warning = "Password saved. The server is running with CYDO_AUTH=disabled. "
					~ "Restart it without CYDO_AUTH=disabled to use the password.";
				assert(lines.canFind(warning), result.output);
			}
			else
			{
				assert(lines.canFind("Password saved. The running server's credential is unchanged."),
					result.output);
				assert(lines.canFind("Password saved and applied to the running server. "
					~ "Other sessions were signed out."), result.output);
			}
		});
}

unittest // Open and passwd report unsafe pre-existing directories without a stack trace.
{
	if (!externalTestsEnabled("Open and passwd report unsafe pre-existing directories without a stack trace"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.file : getAttributes, write;
	import std.string : strip, toStringz;

	foreach (unsafeRuntime; [true, false])
		withInitCliFixture((string root) {
			mkdirRecurse(buildPath(root, ".config", "cydo"));
			write(configPath(buildPath(root, ".config", "cydo")), "workspaces: {}\n");
			auto runtime = buildPath(root, "cydo");
			auto control = buildPath(runtime, "control");
			mkdirRecurse(control);
			assert(chmod(runtime.toStringz, unsafeRuntime ? octal!770 : octal!700) == 0);
			assert(chmod(control.toStringz, octal!750) == 0);
			auto expected = unsafeRuntime
				? "CyDo runtime directory must be owned by the current user and not writable by group or others: "
					~ runtime
				: "CyDo control directory must be owned by the current user and have mode 0700: " ~ control;
			auto opened = runCydo(cli, ["open"]);
			assert(opened.status == 1 && opened.output.strip() == expected, opened.output);
			auto saved = execute(["bash", "-c", "exec \"$1\" passwd <<< 'test password' 2>&1", "cydo", cli]);
			assert(saved.status == 1 && saved.output.strip() == expected, saved.output);
			assert((getAttributes(runtime) & octal!7777) == (unsafeRuntime ? octal!770 : octal!700));
			assert((getAttributes(control) & octal!7777) == octal!750);
		});
}

unittest // Passwd rejects an empty input line without creating a credential.
{
	if (!externalTestsEnabled("Passwd rejects an empty input line without creating a credential"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	withInitCliFixture((string root)
	{
		auto result = execute(["bash", "-c", "exec \"$1\" passwd <<< '' 2>&1",
			"cydo", cli]);
		assert(result.status != 0 && result.output.canFind("Password must not be empty."),
			result.output);
		assert(!exists(buildPath(root, "data-home", "cydo", "password.json")));
	});
}

unittest // Interrupting passwd at either prompt restores terminal echo.
{
	if (!externalTestsEnabled("Interrupting passwd at either prompt restores terminal echo"))
		return;
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto gitEnv = testGitEnvironment();
	import ae.net.asockets : socketManager;
	import ae.sys.process : asyncWait;
	import ae.sys.timing : setInterval, TimerTask;
	import core.sys.posix.fcntl : O_CLOEXEC, O_NOCTTY, O_RDWR, open;
	import core.sys.posix.poll : POLLIN, poll, pollfd;
	import core.sys.posix.signal : signalChild = kill, SIGHUP, SIGINT, SIGKILL, SIGPIPE, SIGQUIT, SIGTERM;
	import core.sys.posix.stdlib : grantpt, posix_openpt, ptsname, unlockpt;
	import core.sys.posix.termios : ECHO, tcgetattr, termios;
	import core.sys.posix.unistd : close, read, write;
	import core.time : msecs;
	import std.exception : errnoEnforce;
	import std.process : kill, spawnProcess, wait;
	import std.stdio : File;

	withInitCliFixture((string root)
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

			auto child = spawnProcess([cli, "passwd"], terminal, terminal, terminal, null,
				Config.retainStdin | Config.retainStdout | Config.retainStderr);
			bool reaped;
			scope (exit)
				if (!reaped)
				{
					kill(child, SIGKILL);
					wait(child);
				}

			string output, promptError;
			auto pid = child.processID;
			TimerTask promptPoll;
			auto promptGuard = HangGuard("passwd prompt " ~ prompt, {
				promptPoll.cancel();
				signalChild(pid, SIGKILL);
			});
			scope (exit) promptGuard.cancel();
			promptPoll = setInterval({
				auto descriptor = pollfd(master, POLLIN, 0);
				auto ready = poll(&descriptor, 1, 0);
				if (ready == 0)
					return;
				if (ready < 0 || !(descriptor.revents & POLLIN))
					promptError = "PTY poll failed waiting for " ~ prompt;
				else
				{
					char[256] buffer;
					auto size = read(master, buffer.ptr, buffer.length);
					if (size <= 0)
						promptError = "PTY read failed waiting for " ~ prompt;
					else
						output ~= buffer[0 .. size];
				}
				if (prompt == "Confirm password: " && output.canFind("New password: "))
				{
					enum input = "first password\n";
					if (write(master, input.ptr, input.length) != input.length)
						promptError = "Could not enter the first password";
					output = "";
				}
				if (promptError.length || output.canFind(prompt))
				{
					promptPoll.cancel();
					promptGuard.cancel();
				}
			}, 10.msecs);
			scope (exit) if (promptPoll.isWaiting()) promptPoll.cancel();
			socketManager.loop();
			promptGuard.assertNotFired();
			assert(!promptError.length, promptError);
			errnoEnforce(tcgetattr(terminal.fileno, &settings) == 0, "Read hidden PTY settings");
			assert(!(settings.c_lflag & ECHO));

			auto exitGuard = HangGuard("passwd exit after signal " ~ signal.to!string, {
				signalChild(pid, SIGKILL);
			});
			scope (exit) exitGuard.cancel();
			int status;
			kill(child, signal);
			asyncWait(child, (int code) {
				reaped = true;
				status = code;
				exitGuard.cancel();
			});
			scope (failure)
				if (!reaped)
				{
					exitGuard.cancel();
					signalChild(pid, SIGKILL);
					socketManager.loop();
				}
			socketManager.loop();
			exitGuard.assertNotFired();
			assert(reaped && status == -signal);
			errnoEnforce(tcgetattr(terminal.fileno, &settings) == 0, "Read restored PTY settings");
			assert(settings.c_lflag & ECHO, "passwd left echo disabled after signal " ~ signal.to!string);
			assert(!exists(buildPath(root, "data-home", "cydo", "password.json")));
		}
	});
}

@("An explicit task directory suppresses the migration notice at startup")
unittest
{
	if (!externalTestsEnabled("Legacy task directory notice at startup"))
		return;
	import std.file : symlink, write;

	import cydo.domain.storage.persistence : Durability, openDatabase;

	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto defs = repositoryTestPath("defs");
	auto gitEnv = testGitEnvironment();
	foreach (pinned; [false, true])
		withInitCliFixture((string root) {
			symlink(defs, "defs");
			auto workspace = buildPath(root, "ws");
			{
				auto persistence = openDatabase(Durability.fast);
				auto tid = persistence.createTask("local", workspace);
				mkdirRecurse(buildPath(workspace, ".cydo", "tasks", tid.to!string));
			}
			auto configDir = buildPath(root, ".config", "cydo");
			mkdirRecurse(configDir);
			auto config = "workspaces:\n  local: {root: " ~ workspace ~ "}\n"
				~ "sandbox: {isolate_filesystem: false, isolate_processes: false}\n";
			if (pinned)
				config ~= `task_dir: "{{ workspace_root }}/.cydo/tasks/{{ tid }}"` ~ "\n";
			write(configPath(configDir), config);

			auto env = startupEnvironment();
			env["CYDO_LISTEN_SOCKET"] = "http.sock";
			env["TMPDIR"] = root;
			enum launch = `
				set -e
				"$1" server 2>&1 &
				pid=$!
				trap 'kill "$pid" 2>/dev/null; wait "$pid"' EXIT
				until [[ -S "$2" ]]; do
					kill -0 "$pid" 2>/dev/null || exit 1
					sleep 0.05
				done
			`;
			auto result = execute(["timeout", "--signal=KILL", hangTimeout.total!"seconds".to!string,
				"bash", "-c", launch, "cydo", cli, buildPath(root, "cydo", "control", "control.sock")],
				env, Config.newEnv);
			assert(result.status == 0, result.output);
			assert(result.output.canFind("NOTICE [legacy_task_dirs]") == !pinned, result.output);
		});
}

@("SIGTERM during startup shuts the server down gracefully")
unittest
{
	if (!externalTestsEnabled("SIGTERM during startup shuts the server down gracefully"))
		return;
	import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
	import std.exception : errnoEnforce;
	import std.file : rename, symlink, write;
	import std.string : toStringz;

	import cydo.auth.credential : hashPassword, saveCredential;

	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto defs = repositoryTestPath("defs");
	withInitCliFixture((string root) {
		symlink(defs, "defs");
		auto configDir = buildPath(root, ".config", "cydo");
		mkdirRecurse(configDir);
		write(configPath(configDir), "workspaces: {}\n"
			~ "sandbox: {isolate_filesystem: false, isolate_processes: false}\n");

		auto passwordPath = buildPath(root, "data-home", "cydo", "password.json");
		auto savedPasswordPath = buildPath(root, "saved-password.json");
		auto credential = hashPassword("test password");
		saveCredential(credential, passwordPath);
		rename(passwordPath, savedPasswordPath);
		errnoEnforce(mkfifo(passwordPath.toStringz, S_IRUSR | S_IWUSR) == 0, passwordPath);

		auto env = startupEnvironment();
		env["CYDO_LISTEN_SOCKET"] = "http.sock";
		env["TMPDIR"] = root;
		enum launch = `
			"$1" server 2>&1 &
			pid=$!
			exec 3> "$2"      # returns once the server has opened the credential
			kill "$pid"
			cat "$3" >&3
			exec 3>&-
			wait "$pid"
		`;
		auto result = execute(["timeout", "--signal=KILL", hangTimeout.total!"seconds".to!string,
			"bash", "-c", launch, "cydo", cli, passwordPath, savedPasswordPath], env, Config.newEnv);
		assert(result.status == 0, "Server exit status " ~ result.status.to!string ~ "\n" ~ result.output);
		assert(result.output.canFind("shutdown() complete"), result.output);
	});
}
