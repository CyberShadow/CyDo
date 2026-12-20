module cydo.tls_smoke;

import ae.net.asockets : socketManager;
import ae.net.http.common : HttpRequest;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : HttpServerConnection;
import core.sys.windows.windows : ExitProcess;
import core.thread : Thread;
import core.time : seconds;
import cydo.web.tls : createHttpsServer, releaseHttpsContext;
import std.stdio : stderr, stdin, stdout, writeln;

void main(string[] args)
{
	assert(args.length == 3, "Expected a smoke mode and the test PFX path");

	auto watchdog = new Thread({
		Thread.sleep(30.seconds);
		stderr.writeln("Windows TLS server timed out");
		stderr.flush();
		ExitProcess(1);
	});
	watchdog.isDaemon = true;
	watchdog.start();

	auto server = createHttpsServer(args[2], "tls-smoke");
	scope (exit) releaseHttpsContext(server);

	switch (args[1])
	{
		case "serve":
			break;
		case "fail-after-import":
			server.listen(0, "256.256.256.256");
			assert(false, "Expected an address resolution failure");
		case "key-audit-control":
			writeln("Machine key imported");
			stdout.flush();
			assert(!stdin.readln().length, "Expected EOF after the machine-key snapshot");
			return;
		default:
			assert(false, "Unknown TLS smoke mode");
	}

	server.handleRequest = (HttpRequest request, HttpServerConnection connection) {
		assert(request.method == "GET" && request.resource == "/probe");
		connection.sendResponse((new HttpResponseEx).serveText("CyDo TLS smoke"));
		server.close();
	};
	auto port = server.listen(0, "127.0.0.1");
	writeln(port);
	stdout.flush();
	socketManager.loop();
}
