module cydo.server.environment_test;

version (unittest):

import std.conv : ConvException;
import std.exception : assertThrown;

import cydo.protocol : NoticeLevel, NoticePart, NoticePartKind;
import cydo.server.environment : ServerEnvironment;
import cydo.server.notices : NoticeBoard, NoticeBoardHost;

unittest // Authenticated startup permits a content host and a non-loopback listener.
{
	assert(ServerEnvironment.init.startupRefusal() is null);
	assert(ServerEnvironment.init.authEnabled);

	auto env = ServerEnvironment(contentHost: "content.example.net", listenAddress: "0.0.0.0");
	assert(env.startupRefusal() is null);
}

unittest // Startup reports the first refusal when several settings are invalid.
{
	auto env = ServerEnvironment(legacyAuthVariablesSet: true, authMode: "yes",
		contentHost: "Content.example.net", listenAddress: "0.0.0.0");
	assert(env.startupRefusal() ==
		"CYDO_AUTH_USER/CYDO_AUTH_PASS are no longer supported: CyDo now uses a "
		~ "login page with server-side sessions. Set a password with cydo passwd "
		~ "(or log in locally via cydo open); to disable authentication set CYDO_AUTH=disabled.");

	env.legacyAuthVariablesSet = false;
	assert(env.startupRefusal() ==
		"Invalid CYDO_AUTH value 'yes'. Use CYDO_AUTH=disabled or unset CYDO_AUTH.");

	env.authMode = "disabled";
	assert(env.startupRefusal() ==
		"Invalid CYDO_CONTENT_HOST. Use a lowercase DNS hostname without a port.");

	env.contentHost = "content.example.net";
	assert(env.startupRefusal() == "CYDO_CONTENT_HOST cannot be set with CYDO_AUTH=disabled.");

	env.contentHost = null;
	assert(env.startupRefusal() ==
		"Authentication is disabled (CYDO_AUTH=disabled) but CYDO_LISTEN_ADDRESS is '0.0.0.0'. "
		~ "Without authentication CyDo only listens on localhost, 127.0.0.1 or ::1. "
		~ "Set a password with cydo passwd and unset CYDO_AUTH, or set CYDO_LISTEN_ADDRESS to a loopback address.");
}

unittest // Unauthenticated startup permits Unix sockets and loopback addresses.
{
	auto env = ServerEnvironment(authMode: "disabled", listenSocket: "/tmp/http.sock",
		listenAddress: "0.0.0.0");
	assert(!env.authEnabled);
	assert(env.startupRefusal() is null);

	env.listenSocket = null;
	foreach (address; ["::1", null])
	{
		env.listenAddress = address;
		assert(env.startupRefusal() is null, address);
	}
}

unittest // Listener settings supply defaults and preserve explicit values.
{
	assert(ServerEnvironment.init.listenAddressOrDefault == "localhost");
	assert(ServerEnvironment.init.listenPortOrDefault == 3940);

	auto env = ServerEnvironment(listenAddress: "*", listenPort: "0");
	assert(env.listenAddressOrDefault == "*");
	assert(env.listenPortOrDefault == 0);
}

unittest // Malformed port values fail conversion.
{
	auto env = ServerEnvironment(listenPort: "x");
	assertThrown!ConvException(env.listenPortOrDefault);
}

unittest // Reporting disabled authentication stores and broadcasts the warning.
{
	string[] broadcasts;
	auto board = new NoticeBoard(NoticeBoardHost(broadcast: (string payload) {
		broadcasts ~= payload;
	}));

	board.reportAuthDisabled();

	auto notice = "auth_disabled" in board;
	assert(notice !is null);
	assert(notice.level == NoticeLevel.warning);
	assert(notice.description == "Authentication is disabled.");
	assert(notice.action_parts == [
		NoticePart(NoticePartKind.text, "Unset "),
		NoticePart(NoticePartKind.code, "CYDO_AUTH"),
		NoticePart(NoticePartKind.text, " and run "),
		NoticePart(NoticePartKind.code, "cydo passwd"),
		NoticePart(NoticePartKind.text, " to enable authentication."),
	]);
	assert(broadcasts == [board.listMessage()]);
}

@("Windows startup refuses a configured Unix web listener")
unittest
{
	import cydo.foundation.platform.features : Platform;

	assert(ServerEnvironment.init.startupRefusal(Platform.windows) is null);

	foreach (socket; ["/tmp/http.sock", ""])
	{
		auto env = ServerEnvironment(listenSocket: socket);
		auto refusal = env.startupRefusal(Platform.windows);
		assert(refusal == "CYDO_LISTEN_SOCKET: public Unix web listener is unsupported on Windows", refusal);
	}
	assert(ServerEnvironment(listenSocket: "/tmp/http.sock").startupRefusal(Platform.linux) is null);
}
