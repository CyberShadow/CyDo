module cydo.server.environment;

import std.conv : to;
import std.format : format;
import std.process : environment;

import cydo.foundation.platform.features : Feature, Platform, currentPlatform, unsupportedFeatureReason;
import cydo.web.content : parseContentHost;
import cydo.web.request_policy : isLoopbackListenAddress;

/// Server-level settings taken from the process environment.
///
/// These variables address the CyDo server itself (where to listen, how to
/// authenticate clients). Nothing CyDo spawns — agent harnesses, the
/// subprocesses they run, git, bwrap — has any use for them, and
/// `CYDO_AUTH_PASS` in particular must not leak there. They are therefore
/// removed from the environment as they are read, before any child process
/// exists, so that every spawn path inherits a clean environ regardless of
/// whether it goes through the sandbox.
///
/// A `null` string means the variable was not set; an empty string means it
/// was set to the empty value (the distinction matters for `CYDO_AUTH_PASS`).
struct ServerEnvironment
{
	string tlsCert;
	string tlsKey;
	string tlsPfx;
	string tlsPfxPassword;
	string authMode;
	bool legacyAuthVariablesSet;
	string listenSocket;
	string listenAddress;
	string listenPort;
	string contentHost;

	@property string tlsIdentity() const => currentPlatform == Platform.windows ? tlsPfx : tlsCert;
	@property string tlsKeyOrPassword() const => currentPlatform == Platform.windows ? tlsPfxPassword : tlsKey;

	/// Authentication is on unless CYDO_AUTH=disabled.
	@property bool authEnabled() const => authMode is null;

	/// CYDO_LISTEN_ADDRESS, defaulting to localhost. "*" means every address.
	@property string listenAddressOrDefault() const => listenAddress is null ? "localhost" : listenAddress;

	/// CYDO_LISTEN_PORT, defaulting to 3940. Throws ConvException on a malformed value.
	@property ushort listenPortOrDefault() const => to!ushort(listenPort is null ? "3940" : listenPort);

	/// Why the server must not start with these settings, or null.
	string startupRefusal(Platform platform = currentPlatform) const
	{
		if (legacyAuthVariablesSet)
			return "CYDO_AUTH_USER/CYDO_AUTH_PASS are no longer supported: CyDo now uses a "
				~ "login page with server-side sessions. Set a password with cydo passwd "
				~ "(or log in locally via cydo open); to disable authentication set CYDO_AUTH=disabled.";
		if (authMode !is null && authMode != "disabled")
			return format("Invalid CYDO_AUTH value '%s'. Use CYDO_AUTH=disabled or unset CYDO_AUTH.", authMode);
		if (contentHost !is null)
		{
			if (!parseContentHost(contentHost))
				return "Invalid CYDO_CONTENT_HOST. Use a lowercase DNS hostname without a port.";
			if (!authEnabled)
				return "CYDO_CONTENT_HOST cannot be set with CYDO_AUTH=disabled.";
		}

		if (platform == Platform.windows)
		{
			if (tlsCert !is null || tlsKey !is null)
				return "CYDO_TLS_CERT and CYDO_TLS_KEY are unsupported on Windows. "
					~ "Use CYDO_TLS_PFX and optionally CYDO_TLS_PFX_PASSWORD.";
			if (tlsPfxPassword !is null && !tlsPfx.length)
				return "CYDO_TLS_PFX_PASSWORD requires a PFX path in CYDO_TLS_PFX.";
			if (tlsPfx !is null && !tlsPfx.length)
				return "CYDO_TLS_PFX must name a PFX file.";
		}
		else if (tlsPfx !is null || tlsPfxPassword !is null)
			return "CYDO_TLS_PFX and CYDO_TLS_PFX_PASSWORD are unsupported on Linux. "
				~ "Use CYDO_TLS_CERT and CYDO_TLS_KEY.";

		if (listenSocket !is null)
			if (auto reason = unsupportedFeatureReason(Feature.publicUnixListener, "CYDO_LISTEN_SOCKET", platform))
				return reason;

		if (!authEnabled && listenSocket is null && !isLoopbackListenAddress(listenAddressOrDefault))
			return format("Authentication is disabled (CYDO_AUTH=disabled) but CYDO_LISTEN_ADDRESS is '%s'. "
				~ "Without authentication CyDo only listens on localhost, 127.0.0.1 or ::1. "
				~ "Set a password with cydo passwd and unset CYDO_AUTH, or set CYDO_LISTEN_ADDRESS to a loopback address.",
				listenAddressOrDefault);
		return null;
	}
}

/// Read the server-level settings from the process environment and unset
/// them so that they are not inherited by any child process.
ServerEnvironment consumeServerEnvironment()
{
	static string take(string name)
	{
		auto value = environment.get(name, null);
		environment.remove(name);
		return value;
	}

	auto legacyUser = take("CYDO_AUTH_USER");
	auto legacyPassword = take("CYDO_AUTH_PASS");
	return ServerEnvironment(
		tlsCert: take("CYDO_TLS_CERT"),
		tlsKey: take("CYDO_TLS_KEY"),
		tlsPfx: take("CYDO_TLS_PFX"),
		tlsPfxPassword: take("CYDO_TLS_PFX_PASSWORD"),
		authMode: take("CYDO_AUTH"),
		legacyAuthVariablesSet: legacyUser !is null || legacyPassword !is null,
		listenSocket: take("CYDO_LISTEN_SOCKET"),
		listenAddress: take("CYDO_LISTEN_ADDRESS"),
		listenPort: take("CYDO_LISTEN_PORT"),
		contentHost: take("CYDO_CONTENT_HOST"),
	);
}

unittest
{
	version (Posix) import std.process : execute;

	import cydo.foundation.testing : ScopedEnv;

	auto env = ScopedEnv([
		"CYDO_AUTH_USER": "alice",
		"CYDO_AUTH_PASS": "",
		"CYDO_AUTH": "disabled",
		"CYDO_LISTEN_PORT": "4000",
		"CYDO_CONTENT_HOST": "content.example.net",
		"CYDO_TLS_CERT": null,
		"CYDO_TLS_KEY": null,
		"CYDO_TLS_PFX": "server.pfx",
		"CYDO_TLS_PFX_PASSWORD": "test password",
		"CYDO_LISTEN_SOCKET": null,
		"CYDO_LISTEN_ADDRESS": null,
	]);

	auto serverEnv = consumeServerEnvironment();
	assert(serverEnv.legacyAuthVariablesSet);
	assert(serverEnv.authMode == "disabled");
	assert(serverEnv.listenPort == "4000");
	assert(serverEnv.contentHost == "content.example.net");
	assert(serverEnv.tlsCert is null);
	assert(serverEnv.tlsKey is null);
	assert(serverEnv.tlsPfx == "server.pfx");
	assert(serverEnv.tlsPfxPassword == "test password");
	assert(serverEnv.listenSocket is null);
	assert(serverEnv.listenAddress is null);

	// Nothing consumed remains visible to the backend or to its children.
	foreach (name; [
		"CYDO_AUTH_USER", "CYDO_AUTH_PASS", "CYDO_AUTH", "CYDO_LISTEN_PORT", "CYDO_CONTENT_HOST",
		"CYDO_TLS_PFX", "CYDO_TLS_PFX_PASSWORD",
	])
	{
		assert(name !in environment, name);
		version (Posix)
			assert(execute(["sh", "-c", "printf %s \"${" ~ name ~ "+set}\""]).output == "", name);
	}
}

unittest
{
	import std.algorithm.searching : canFind;

	assert(ServerEnvironment().startupRefusal(Platform.windows) is null);
	assert(ServerEnvironment(tlsPfx: "server.pfx").startupRefusal(Platform.windows) is null);
	assert(ServerEnvironment(tlsPfx: "server.pfx", tlsPfxPassword: "test password")
		.startupRefusal(Platform.windows) is null);

	foreach (settings; [ServerEnvironment(tlsCert: "cert.pem"), ServerEnvironment(tlsKey: "key.pem")])
	{
		auto reason = settings.startupRefusal(Platform.windows);
		assert(reason.canFind("unsupported on Windows") && reason.canFind("CYDO_TLS_PFX"), reason);
	}
	assert(ServerEnvironment(tlsPfxPassword: "test password").startupRefusal(Platform.windows)
		.canFind("requires a PFX path"));
	assert(ServerEnvironment(tlsPfx: "").startupRefusal(Platform.windows)
		.canFind("CYDO_TLS_PFX must name a PFX file"));

	assert(ServerEnvironment(tlsCert: "cert.pem", tlsKey: "key.pem").startupRefusal(Platform.linux) is null);
	foreach (settings; [ServerEnvironment(tlsPfx: "server.pfx"), ServerEnvironment(tlsPfxPassword: "")])
	{
		auto reason = settings.startupRefusal(Platform.linux);
		assert(reason.canFind("unsupported on Linux") && reason.canFind("CYDO_TLS_CERT"), reason);
	}
}
