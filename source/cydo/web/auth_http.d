/// HTTP password login and session enforcement, including live WebSocket revocation.
module cydo.web.auth_http;

import core.time : MonoTime, minutes, seconds;
import std.datetime : Clock;
import std.typecons : Nullable;

import ae.net.http.common : HttpRequest, HttpStatusCode, UrlParameters, encodeUrlParameter;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : HttpServerConnection;
import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.timing : TimerTask, setInterval;
import ae.utils.promise.concurrency : threadAsync;

import cydo.auth : defaultLifetimeSeconds, randomToken, tokenHash;
import cydo.auth.credential : PasswordCredential, verifyPassword;
import cydo.auth.rate_limit : LoginRateLimiter;
import cydo.auth.sessions : SessionStore;
import cydo.foundation.json : toJson;
import cydo.protocol : AuthMethod, CatalogKey;
import cydo.domain.storage.persistence : Persistence;
import cydo.protocol : serverPathPrefix;
import cydo.web.endpoints : Endpoint, EndpointKind;
import cydo.web.request_policy : parseOrigin;

package(cydo):

private enum lockedText = "No password is set. Run <code class=\"inline-code\">cydo passwd</code> on the server, " ~
	"or open CyDo with <code class=\"inline-code\">cydo open</code>.";

string sanitizeNext(string next)
{
	import std.algorithm : canFind;
	import std.string : startsWith;

	if (!next.startsWith("/") || next.startsWith("//", serverPathPrefix ~ "/auth/") || next.canFind('\\'))
		return "/";
	foreach (char c; next)
		if (c < 0x20 || c == 0x7f)
			return "/";
	return next;
}

final class AuthGate
{
	alias Verifier = bool delegate(string, PasswordCredential);

	const bool enabled;
	void delegate(string[] sessionHashes) onSessionsEnded;
	private SessionStore sessions;
	private long delegate() lifetime;
	private LoginRateLimiter limiter;
	private Nullable!PasswordCredential credential;
	private Verifier verify;
	private string[2] cookieNames;
	private string[WebSocketAdapter] sockets;
	private TimerTask sweepTimer;
	private MonoTime delegate() linkClock;
	/// Root of the per-session catalog cache keys. Never leaves memory.
	private immutable(ubyte)[32] catalogSecret;
	private struct LoginLink
	{
		string next;
		MonoTime expires;
	}
	private LoginLink[string] links;

	this(bool enabled, Persistence* persistence, Nullable!PasswordCredential credential,
		Verifier verify = null, MonoTime delegate() linkClock = null,
		long delegate() lifetime = null)
	{
		import ae.sys.osrng : genRandom;
		import std.digest : LetterCase, toHexString;
		import std.digest.sha : sha256Of;
		import std.path : absolutePath;

		ubyte[32] secret;
		genRandom(secret[]);
		catalogSecret = secret;
		this.enabled = enabled;
		if (!enabled)
			return;
		this.linkClock = linkClock is null ? () => MonoTime.currTime() : linkClock;
		this.verify = verify is null
			? (string password, PasswordCredential saved) => verifyPassword(password, saved)
			: verify;
		auto suffix = toHexString!(LetterCase.lower)(sha256Of(absolutePath(persistence.db.dbFileName)))[0 .. 8].idup;
		cookieNames[0] = "cydo-session-" ~ suffix;
		cookieNames[1] = "__Host-" ~ cookieNames[0];
		this.lifetime = lifetime is null ? () => cast(long) defaultLifetimeSeconds : lifetime;
		sessions = SessionStore(persistence, () => Clock.currTime(), this.lifetime);
		limiter = LoginRateLimiter(() => MonoTime.currTime());
		this.credential = credential;
		sessions.revokeOtherEpochs(epoch);
	}

	/**
	 * The catalog cache key of one session. With authentication disabled the
	 * session hash is empty, and every local client gets the same key.
	 */
	CatalogKey catalogKey(string sessionHash) const
	{
		import std.base64 : Base64;
		import std.digest : LetterCase, toHexString;
		import std.digest.hmac : hmac;
		import std.digest.sha : SHA256;
		import std.string : representation;

		auto derive(string label)
		{
			return hmac!SHA256((label ~ "\0" ~ sessionHash).representation, catalogSecret[]);
		}

		auto id = derive("catalog-key-id");
		auto key = derive("catalog-key");
		return CatalogKey(toHexString!(LetterCase.lower)(id[0 .. 8]).idup, Base64.encode(key[]).idup);
	}

	bool setCredential(Nullable!PasswordCredential value)
	{
		auto previousEpoch = epoch;
		credential = value;
		if (epoch == previousEpoch)
			return false;
		disconnect(sessions.revokeOtherEpochs(epoch));
		return true;
	}

	string issueLink(string next)
	{
		auto now = linkClock();
		sweepLinks(now);
		auto token = randomToken();
		links[tokenHash(token)] = LoginLink(next, now + 60.seconds);
		return token;
	}

	private void sweepLinks(MonoTime now)
	{
		foreach (hash; links.keys)
			if (links[hash].expires <= now)
				links.remove(hash);
	}

	void startSweep()
	{
		if (enabled)
			sweepTimer = setInterval({
				sweepSessions();
				sweepLinks(linkClock());
			}, 10.minutes);
	}

	void sweepSessions()
	{
		if (enabled)
			disconnect(sessions.sweep());
	}

	void stopSweep()
	{
		if (sweepTimer)
			sweepTimer.cancel();
	}

	private string epoch() const
	{
		return credential.isNull ? "" : credential.get.epoch;
	}

	private alias CarriedCookies = string[][2];

	private CarriedCookies readCookies(HttpRequest request)
	{
		import std.algorithm : splitter;
		import std.string : indexOf, strip;

		CarriedCookies carried;
		foreach (field; request.headers.getAll("Cookie"))
			foreach (pair; field.splitter(';'))
			{
				auto segment = pair.strip();
				auto separator = segment.indexOf('=');
				if (separator <= 0)
					continue;
				foreach (index, name; cookieNames)
					if (segment[0 .. separator] == name)
						carried[index] ~= segment[separator + 1 .. $];
			}
		return carried;
	}

	Nullable!string authenticate(HttpRequest request, HttpResponseEx response, bool refresh = false)
	{
		return authenticate(readCookies(request), response, refresh);
	}

	private Nullable!string authenticate(CarriedCookies carried, HttpResponseEx response = null, bool refresh = false)
	{
		foreach (index, tokens; carried)
			foreach (token; tokens)
			{
				auto session = sessions.validate(token, epoch);
				if (!session.isNull)
				{
					if (response !is null && (sessions.touch(session.get.hash) || refresh)
						&& session.get.persistent)
						response.headers["Set-Cookie"] = cookie(index != 0, token, Nullable!long(lifetime()));
					return Nullable!string(session.get.hash);
				}
			}
		return Nullable!string.init;
	}

	void register(WebSocketAdapter ws, string hash)
	{
		sockets[ws] = hash;
		touch(ws);
	}

	void unregister(WebSocketAdapter ws)
	{
		sockets.remove(ws);
	}

	void touch(WebSocketAdapter ws)
	{
		sessions.touch(sockets[ws]);
	}

	private void disconnect(string[] hashes)
	{
		import std.algorithm : canFind;

		if (hashes.length && onSessionsEnded)
			onSessionsEnded(hashes);
		foreach (ws; sockets.keys)
			if (hashes.canFind(sockets[ws]))
				ws.disconnect("session ended");
	}

	private void revokeCarried(CarriedCookies carried)
	{
		foreach (tokens; carried)
			foreach (token; tokens)
				disconnect(sessions.revoke(token));
	}

	private string cookie(bool secure, string token, Nullable!long maxAge)
	{
		import std.conv : to;

		return cookieNames[secure] ~ "=" ~ token ~ "; Path=/; HttpOnly; SameSite=Strict"
			~ (maxAge.isNull ? "" : "; Max-Age=" ~ maxAge.get.to!string) ~ (secure ? "; Secure" : "");
	}

	HttpResponseEx reject(HttpRequest request, bool navigation)
	{
		auto response = new HttpResponseEx;
		response.headers["Cache-Control"] = "no-store";
		if (navigation)
			return response.redirect(serverPathPrefix ~ "/auth/login?next=" ~ encodeUrlParameter(request.resource));
		response.setStatus(HttpStatusCode.Unauthorized);
		return response;
	}

	void handleRequest(Endpoint endpoint, HttpRequest request, HttpServerConnection conn, bool tls)
	{
		switch (endpoint.kind)
		{
			case EndpointKind.loginPage:
				if (!enabled)
					conn.sendResponse((new HttpResponseEx).redirect("/"));
				else
				{
					string next;
					try
						next = sanitizeNext(request.urlParameters.get("next", ""));
					catch (Exception)
					{
						next = "/";
					}
					auto response = (new HttpResponseEx).redirect(next);
					response.headers["Cache-Control"] = "no-store";
					conn.sendResponse(authenticate(request, response, endpoint.navigation).isNull
						? loginPage(next, HttpStatusCode.OK) : response);
				}
				return;
			case EndpointKind.loginLink:
				conn.sendResponse(redeemLink(request, conn, tls));
				return;
			case EndpointKind.login:
				login(request, conn);
				return;
			case EndpointKind.authStatus:
				auto response = new HttpResponseEx;
				response.headers["Cache-Control"] = "no-store";
				response.setStatus(!enabled || !authenticate(request, response, true).isNull
					? HttpStatusCode.NoContent : HttpStatusCode.Unauthorized);
				conn.sendResponse(response);
				return;
			case EndpointKind.authSessions:
			case EndpointKind.revokeSession:
				handleSessions(request, conn);
				return;
			case EndpointKind.logout:
			case EndpointKind.logoutAll:
			{
				auto carried = enabled ? readCookies(request) : CarriedCookies.init;
				if (enabled && authenticate(carried).isNull)
				{
					conn.sendResponse(reject(request, false));
					return;
				}
				auto response = (new HttpResponseEx).redirect(serverPathPrefix ~ "/auth/login");
				response.headers["Cache-Control"] = "no-store";
				if (enabled)
				{
					if (endpoint.kind == EndpointKind.logoutAll)
						disconnect(sessions.revokeAll());
					else
						revokeCarried(carried);
					foreach (secure, tokens; carried)
						if (tokens.length)
							response.headers.add("Set-Cookie", cookie(secure != 0, "", Nullable!long(0)));
				}
				conn.sendResponse(response);
				return;
			}
			default:
				assert(0, "Expected an auth endpoint");
		}
	}

	private void handleSessions(HttpRequest request, HttpServerConnection conn)
	{
		auto response = new HttpResponseEx;
		response.headers["Cache-Control"] = "no-store";
		auto current = enabled ? authenticate(request, response) : Nullable!string.init;
		if (current.isNull)
		{
			conn.sendResponse(reject(request, false));
			return;
		}
		if (request.method == "GET")
		{
			conn.sendResponse(response.serveData(toJson(sessions.list(epoch, current.get)), "application/json"));
			return;
		}
		string id;
		try
			id = request.decodePostData().get("id", "");
		catch (Exception)
		{
			response.setStatus(HttpStatusCode.BadRequest);
			conn.sendResponse(response);
			return;
		}
		auto revoked = sessions.revokeById(id, current.get);
		disconnect(revoked);
		response.setStatus(revoked.length ? HttpStatusCode.NoContent : HttpStatusCode.NotFound);
		conn.sendResponse(response);
	}

	private HttpResponseEx redeemLink(HttpRequest request, HttpServerConnection conn, bool secure)
	{
		string token;
		try
			token = request.urlParameters.get("token", "");
		catch (Exception) {}

		auto hash = tokenHash(token);
		if (auto link = hash in links)
		{
			auto issued = *link;
			links.remove(hash);
			if (linkClock() < issued.expires)
			{
				auto response = startSession(request, conn, issued.next, AuthMethod.login_link, secure, true);
				response.headers["Referrer-Policy"] = "no-referrer";
				return response;
			}
		}

		auto response = (new HttpResponseEx).redirect(serverPathPrefix ~ "/auth/login");
		response.headers["Referrer-Policy"] = "no-referrer";
		response.headers["Cache-Control"] = "no-store";
		return response;
	}

	private HttpResponseEx startSession(HttpRequest request, HttpServerConnection conn, string next, AuthMethod method, bool secure, bool persistent)
	{
		revokeCarried(readCookies(request));
		auto token = sessions.create(method, epoch, persistent,
			request.headers.get("User-Agent", ""), conn.remoteAddressStr(null));
		auto response = (new HttpResponseEx).redirect(next);
		response.headers["Cache-Control"] = "no-store";
		response.headers["Set-Cookie"] = cookie(secure, token, persistent ? Nullable!long(lifetime()) : Nullable!long.init);
		return response;
	}

	private void login(HttpRequest request, HttpServerConnection conn)
	{
		if (!enabled)
		{
			conn.sendResponse((new HttpResponseEx).redirect("/"));
			return;
		}
		if (credential.isNull)
		{
			conn.sendResponse(loginPage("/", HttpStatusCode.Forbidden));
			return;
		}

		UrlParameters form;
		try
			form = request.decodePostData();
		catch (Exception)
		{
			conn.sendResponse(loginPage("/", HttpStatusCode.BadRequest, "Invalid login form."));
			return;
		}
		auto next = sanitizeNext(form.get("next", ""));
		auto persistent = form.get("persistent", "") == "on";
		auto wait = limiter.tryBegin(conn.remoteAddressStr(null));
		if (wait > typeof(wait).zero)
		{
			import std.conv : to;

			auto hnsecs = wait.total!"hnsecs";
			enum perSecond = 10_000_000;
			auto seconds = ((hnsecs + perSecond - 1) / perSecond).to!string;
			auto response = loginPage(next, HttpStatusCode.TooManyRequests,
				"Too many attempts; try again in " ~ seconds ~ " s", persistent);
			response.headers["Retry-After"] = seconds;
			conn.sendResponse(response);
			return;
		}
		auto saved = credential.get;
		auto password = form.get("password", "");
		auto secure = parseOrigin(request.headers.getAll("Origin")[0]).get.scheme == "https";

		conn.conn.handleReadData = null;
		threadAsync(() => verify(password, saved)).then((bool valid) {
			limiter.finish();
			if (!conn.connected)
				return;
			if (saved.epoch != epoch)
			{
				conn.sendResponse(loginPage(next, HttpStatusCode.Unauthorized, "The password was changed; try again.", persistent));
				return;
			}
			if (!valid)
			{
				conn.sendResponse(loginPage(next, HttpStatusCode.Unauthorized, "Incorrect password.", persistent));
				return;
			}

			conn.sendResponse(startSession(request, conn, next, AuthMethod.password, secure, persistent));
		}, (Exception e) {
			limiter.finish();
			if (conn.connected)
				conn.sendResponse(null);
			throw e;
		}).ignoreResult();
	}

	private HttpResponseEx loginPage(string next, HttpStatusCode status, string error = "", bool persistent = false)
	{
		import std.format : format;
		import ae.utils.xml : encodeEntities;

		enum form = `<form action="` ~ serverPathPrefix ~ `/auth/login" method="post">
<input type="hidden" name="username" value="cydo" autocomplete="username">
<input type="hidden" name="next" value="%s">
<label for="password">Password</label>
<input class="text-input" id="password" name="password" type="password" autocomplete="current-password" required autofocus>
<label class="keep-signed-in"><input class="checkbox" name="persistent" type="checkbox"%s>Keep me signed in</label>
<button class="btn" type="submit">Log in</button>
</form>`;
		auto encodedNext = encodeEntities(next);
		auto content = credential.isNull
			? "<p>" ~ lockedText ~ "</p>"
			: form.format(encodedNext, persistent ? " checked" : "");
		auto response = new HttpResponseEx;
		response.setStatus(status);
		response.headers["Content-Security-Policy"] = "default-src 'none'; style-src 'self'; "
			~ "script-src 'self'; connect-src 'self'; img-src 'self'; manifest-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'";
		response.headers["Cache-Control"] = "no-store";
		response.headers["Referrer-Policy"] = "same-origin";
		return response.serveData(import("login.html").format(
			encodedNext, error.length ? " data-login-error" : "",
			error.length ? "<p role=\"alert\">" ~ encodeEntities(error) ~ "</p>" : "", content));
	}
}
