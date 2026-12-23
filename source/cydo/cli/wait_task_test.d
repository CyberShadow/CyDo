module cydo.cli.wait_task_test;

version (unittest):
version (linux):

import std.algorithm : canFind;
import std.path : buildPath;
import std.stdio : File;
import std.typecons : Nullable, nullable;

import ae.net.asockets : socketManager;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : Acceptor, HttpRequest, HttpServer, HttpServerConnection;
import ae.sys.dataset : joinData;

import cydo.cli.program : runCommandLine, waitTaskCommand;
import cydo.foundation.platform.local_endpoint : listenLocalEndpoint;
import cydo.foundation.testing : TestDir;
import cydo.runtime.launch.sandbox : selectRuntimeDirBase;
import cydo.runtime.launch.sandbox_materialization : runtimeDir;

private struct Outcome
{
	int status;
	string output;
	string errors;
	/// The lines of `errors` after the first.
	string rest;
}

private Outcome run(int delegate(File output, File errors) command)
{
	auto output = File.tmpfile();
	auto errors = File.tmpfile();
	auto status = command(output, errors);
	output.rewind();
	errors.rewind();
	auto first = errors.readln();
	string rest;
	foreach (line; errors.byLineCopy)
		rest ~= line;
	return Outcome(status, output.readln(), first, rest);
}

/// Run `wait-task` against a one-request server. A null `reply` drops the
/// connection. A null `envSocket` makes the client use the runtime directory.
private Outcome waitAgainst(string directory, string name, Nullable!string reply,
	string envSocket, string xdgRuntimeDir, File delegate(File) redirect = null)
{
	string requested;
	auto endpoint = listenLocalEndpoint(directory, name, (Acceptor acceptor) {
		auto server = new HttpServer(acceptor);
		server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
			requested = request.resource ~ " "
				~ cast(string) request.data[].joinData().toGC().idup;
			if (reply.isNull)
				conn.conn.disconnect("test drops the request");
			else
				conn.sendResponse((new HttpResponseEx).serveData(reply.get));
			server.close();
		};
		return server;
	});
	scope (exit) endpoint.close();

	auto outcome = run((output, errors) => waitTaskCommand("7",
		envSocket is null ? null : endpoint.address, xdgRuntimeDir,
		redirect is null ? output : redirect(output), errors));
	assert(requested == `/mcp/wait-task {"target":7}`, requested);
	return outcome;
}

@("wait-task prints the status of an ended task and exits 0")
unittest
{
	auto scratch = TestDir("w");
	auto outcome = waitAgainst(scratch.path, "s",
		nullable(`{"content":[{"type":"text","text":"failed"}],"isError":false}`), "set", null);
	assert(outcome == Outcome(0, "failed\n", null), outcome.errors);
}

@("wait-task exits 2 for a refused task")
unittest
{
	auto scratch = TestDir("w");
	auto outcome = waitAgainst(scratch.path, "s",
		nullable(`{"content":[{"type":"text","text":"No such task: 7"}],"isError":true}`),
		"set", null);
	assert(outcome == Outcome(2, null, "No such task: 7\n"), outcome.errors);
}

@("wait-task exits 2 when the connection closes during the wait")
unittest
{
	auto scratch = TestDir("w");
	auto outcome = waitAgainst(scratch.path, "s", Nullable!string.init, "set", null);
	assert(outcome.status == 2 && outcome.errors.canFind("Lost the connection"), outcome.errors);
}

@("wait-task without CYDO_SOCKET uses the socket of the runtime directory")
unittest
{
	auto scratch = TestDir("w");
	auto outcome = waitAgainst(runtimeDir(selectRuntimeDirBase(scratch.path)), "mcp.sock",
		nullable(`{"content":[{"type":"text","text":"completed"}],"isError":false}`),
		null, scratch.path);
	assert(outcome == Outcome(0, "completed\n", null), outcome.errors);
}

@("wait-task exits 2 for a missing socket and a non-numeric task ID")
unittest
{
	auto scratch = TestDir("w");
	auto socket = buildPath(scratch.path, "absent");
	// Each diagnostic names its own cause.
	foreach (tid, cause; ["7": "No such file", "seven": "converting"])
	{
		auto outcome = run((output, errors) =>
			waitTaskCommand(tid, socket, null, output, errors));
		assert(outcome.status == 2 && outcome.output is null);
		assert((outcome.errors ~ outcome.rest).canFind(cause), outcome.errors ~ outcome.rest);
	}
}

@("wait-task without a task ID is a usage error with exit status 2")
unittest
{
	auto outcome = run((output, errors) => runCommandLine(["cydo", "wait-task"], errors));
	assert(outcome.status == 2 && outcome.errors.canFind("tid"), outcome.errors);
}

@("wait-task exits 2 when it cannot write the status or a diagnostic")
unittest
{
	auto scratch = TestDir("w");
	auto reply = nullable(`{"content":[{"type":"text","text":"completed"}],"isError":false}`);
	// As with `>/dev/full`, only the flush fails.
	auto full = waitAgainst(scratch.path, "s", reply, "set", null,
		(File output) => File("/dev/full", "w"));
	assert(full.status == 2 && full.errors.length, full.errors);

	// As with `2>&-`, every write fails.
	auto unwritable = File("/dev/null", "r");
	auto socket = buildPath(scratch.path, "absent");
	assert(waitTaskCommand("7", socket, null, File.tmpfile(), unwritable) == 2);
	assert(runCommandLine(["cydo", "wait-task"], unwritable) == 2);
	assert(runCommandLine(["cydo", "wait-task", "7", "8"], unwritable) == 2);
}
