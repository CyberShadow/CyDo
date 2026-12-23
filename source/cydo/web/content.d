module cydo.web.content;

import core.time : MonoTime, minutes;
import std.algorithm : all, canFind, splitter, startsWith;
import std.ascii : isAlphaNum, isASCII, isDigit, isHexDigit;
import std.conv : to;
import std.path : baseName;
import std.string : indexOf, lastIndexOf, representation;
import std.typecons : Nullable;
import std.uni : toLower;
import std.utf : validate, UTFException;

import ae.net.http.common : decodeUrlParameter, encodeUrlParameter;
import ae.net.ietf.url : encodeUrlPart;
import ae.utils.xml : encodeEntities;
import cydo.auth : randomToken, tokenHash;
import cydo.foundation.media_type : MediaKind, mediaTypeOf;
import cydo.protocol : serverPathPrefix;
import cydo.web.request_policy : Authority;

package(cydo):

enum loopbackContentHost = "cydo-content.localhost";

private bool validDnsLabels(string host)
{
	return host.length && host.length <= 253 && host.representation.splitter(cast(ubyte) '.').all!(label =>
		label.length && label.length <= 63 && label[0] != '-' && label[$ - 1] != '-'
		&& label.all!(c => (c >= 'a' && c <= 'z') || isDigit(c) || c == '-'));
}

bool parseContentHost(string host)
{
	if (!validDnsLabels(host))
		return false;
	auto dot = host.lastIndexOf('.');
	if (dot < 0)
		return false;

	// WHATWG URL “ends in a number” checker, steps 5–6.
	// https://url.spec.whatwg.org/#ends-in-a-number-checker
	auto last = host[dot + 1 .. $].representation;
	auto hexNumber = last.length >= 2 && last[0] == '0' && (last[1] == 'x' || last[1] == 'X')
		&& last[2 .. $].all!isHexDigit;
	return !last.all!isDigit && !hexNumber;
}

private bool validEmbeddedIpv4(const(ubyte)[] address)
{
	uint octets;
	foreach (octet; address.splitter(cast(ubyte) '.'))
	{
		if (!octet.length || octet.length > 3 || !octet.all!isDigit
			|| (octet.length > 1 && octet[0] == '0'))
			return false;
		uint value;
		foreach (digit; octet)
			value = value * 10 + digit - '0';
		if (value > 255)
			return false;
		++octets;
	}
	return octets == 4;
}

private int ipv6GroupCount(string part, bool allowIpv4)
{
	if (!part.length)
		return 0;
	int groups;
	foreach (group; part.representation.splitter(cast(ubyte) ':'))
	{
		if (group.length && group.length <= 4 && group.all!isHexDigit)
			++groups;
		else if (allowIpv4 && group.ptr + group.length == part.representation.ptr + part.length
			&& validEmbeddedIpv4(group))
			groups += 2;
		else
			return -1;
	}
	return groups;
}

private bool validIpv6Literal(string literal)
{
	auto compression = literal.indexOf("::");
	if (compression < 0)
		return ipv6GroupCount(literal, true) == 8;
	auto left = ipv6GroupCount(literal[0 .. compression], false);
	auto right = ipv6GroupCount(literal[compression + 2 .. $], true);
	return left >= 0 && right >= 0 && left + right < 8;
}

bool validPreviewHost(string host)
{
	if (host.length && host[0] == '[' && host[$ - 1] == ']')
	{
		auto literal = host[1 .. $ - 1];
		return literal.representation.all!isASCII && validIpv6Literal(literal);
	}
	return validDnsLabels(host);
}

Nullable!Authority contentAuthority(Authority mainHost, string configured)
{
	if (mainHost.host[0] == '[')
		return Nullable!Authority.init;
	auto host = mainHost.host == "localhost" || mainHost.host == "127.0.0.1"
		? loopbackContentHost : configured;
	if (!host.length)
		return Nullable!Authority.init;
	return Nullable!Authority(Authority(host, mainHost.port, mainHost.hasPort));
}

string formatAuthority(Authority authority)
{
	return authority.host ~ (authority.hasPort ? ":" ~ authority.port.to!string : "");
}

struct ContentScope
{
	int tid;
	string root;
	string mainAuthority;
	string sessionHash;
}

struct ContentGrants
{
	private struct Grant
	{
		ContentScope access;
		string token;
		MonoTime expires;
	}

	private Grant[string] grants;
	private enum idle = 30.minutes;

	string mint(ContentScope access, MonoTime now)
	{
		foreach (hash; grants.keys)
			if (grants[hash].expires <= now)
				grants.remove(hash);

		foreach (ref grant; grants)
			if (grant.access == access)
			{
				grant.expires = now + idle;
				return grant.token;
			}

		auto token = randomToken();
		grants[tokenHash(token)] = Grant(access, token, now + idle);
		return token;
	}

	Nullable!ContentScope lookup(string token, MonoTime now)
	{
		auto grant = tokenHash(token) in grants;
		return grant is null || grant.expires <= now
			? Nullable!ContentScope.init : Nullable!ContentScope(grant.access);
	}

	Nullable!ContentScope use(string token, MonoTime now)
	{
		auto grant = tokenHash(token) in grants;
		if (grant is null || grant.expires <= now)
			return Nullable!ContentScope.init;
		grant.expires = now + idle;
		return Nullable!ContentScope(grant.access);
	}

	void revoke(string[] sessionHashes)
	{
		foreach (hash; grants.keys)
			if (sessionHashes.canFind(grants[hash].access.sessionHash))
				grants.remove(hash);
	}
}

struct ContentPath
{
	string token;
	string[] segments;
}

private bool validComponent(string component)
{
	return component.length && component != "." && component != ".."
		&& !component.representation.canFind(cast(ubyte) '/') && !component.representation.canFind(cast(ubyte) 0);
}

bool validPreviewPath(string path)
{
	return path.length > 1 && path[0] == '/'
		&& path[1 .. $].representation.splitter(cast(ubyte) '/').all!(part => validComponent(cast(string) part));
}

Nullable!ContentPath parseContentPath(string path)
{
	if (path.length < 46 || path[0] != '/' || path[44] != '/')
		return Nullable!ContentPath.init;
	auto token = path[1 .. 44];
	if (!token.representation.all!(c => isAlphaNum(c) || c == '-' || c == '_'))
		return Nullable!ContentPath.init;

	string[] segments;
	try
	{
		foreach (encoded; path[45 .. $].representation.splitter(cast(ubyte) '/'))
		{
			foreach (i, byteValue; encoded)
				if (byteValue == '%' && (encoded.length - i < 3
					|| !isHexDigit(encoded[i + 1]) || !isHexDigit(encoded[i + 2])))
					return Nullable!ContentPath.init;
			auto segment = decodeUrlParameter!false(cast(string) encoded);
			validate(segment);
			if (!validComponent(segment))
				return Nullable!ContentPath.init;
			segments ~= segment;
		}
	}
	catch (UTFException)
		return Nullable!ContentPath.init;
	return Nullable!ContentPath(ContentPath(token, segments));
}

struct ContentType
{
	string mediaType;
	bool document;
	bool svg;
	bool font;
}

ContentType contentType(string path)
{
	auto name = path.baseName;
	auto dot = name.lastIndexOf('.');
	if (dot < 0 || !name[dot .. $].representation.all!isASCII)
		return ContentType.init;
	auto media = mediaTypeOf(path);
	if (!media.isNull && media.get.kind == MediaKind.image)
		return ContentType(media.get.mediaType);
	switch (name[dot .. $].toLower)
	{
	case ".html", ".htm": return ContentType("text/html; charset=utf-8", true);
	case ".svg": return ContentType("image/svg+xml", true, true);
	case ".css": return ContentType("text/css");
	case ".woff2": return ContentType("font/woff2", false, false, true);
	case ".woff": return ContentType("font/woff", false, false, true);
	case ".ttf": return ContentType("font/ttf", false, false, true);
	case ".otf": return ContentType("font/otf", false, false, true);
	default: return ContentType.init;
	}
}

string contentDisposition(ContentType type, string destination)
{
	return type.document && destination != "iframe" && !(type.svg && destination == "image")
		? "attachment" : null;
}

string[string] contentHeaders(string mainAuthority)
{
	return [
		"Content-Security-Policy": "sandbox; default-src 'none'; img-src 'self' data:; "
			~ "style-src 'self' 'unsafe-inline'; font-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors "
			~ (mainAuthority.length ? mainAuthority : "'none'"),
		"Referrer-Policy": "no-referrer",
		"X-Content-Type-Options": "nosniff",
		"X-DNS-Prefetch-Control": "off",
		"Cache-Control": "no-store",
	];
}

string[string] wrapperHeaders(string authority)
{
	return [
		"Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; "
			~ (authority.length ? "frame-src " ~ authority ~ "; " : "")
			~ "base-uri 'none'; form-action 'none'; frame-ancestors 'self'",
		"Referrer-Policy": "no-referrer",
		"X-Content-Type-Options": "nosniff",
		"Cache-Control": "no-store",
	];
}

private alias encodePathSegment = encodeUrlPart!(c => isAlphaNum(c) || c == '-' || c == '_'
	|| c == '.' || c == '~');

/// Headers for a regular file served by the live-file route.
string[string] shownFileHeaders(string path, string mediaType)
{
	auto playable = mediaType.startsWith("video/") || mediaType.startsWith("audio/");
	auto disposition = mediaType == "application/octet-stream" ? "attachment" : "inline";
	// A media file opened in its own tab needs CyDo's origin, or the browser
	// sends the media request without the SameSite=Strict login cookie.
	// Never add allow-scripts: combined with allow-same-origin it would run
	// file content with CyDo's privileges.
	return [
		"Content-Security-Policy": playable
			? "sandbox allow-same-origin; default-src 'none'; media-src 'self'"
			: "sandbox; default-src 'none'",
		"Content-Disposition": disposition ~ "; filename*=UTF-8''" ~ encodePathSegment(path.baseName),
		"X-Content-Type-Options": "nosniff",
		"Cache-Control": "no-store",
	];
}

string renderWrapper(string authority, string token, string path)
{
	auto name = path.baseName;
	auto urlName = encodePathSegment(name);
	return "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>"
		~ encodeEntities(name) ~ " · CyDo</title>"
		~ "<style>html,body{margin:0;height:100%}iframe{display:block;border:0;width:100%;height:100%;background:#fff}</style>"
		~ "</head><body><iframe sandbox=\"\" referrerpolicy=\"no-referrer\" title=\""
		~ encodeEntities(path) ~ "\" src=\"//" ~ authority ~ "/" ~ token ~ "/" ~ urlName ~ "\"></iframe></body></html>";
}

private string renderSourceLink(int tid, string path, string message)
{
	return "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>"
		~ encodeEntities(path.baseName) ~ " · CyDo</title></head><body><p>" ~ message
		~ "</p><a href=\"" ~ serverPathPrefix ~ "/api/live-file?tid=" ~ tid.to!string ~ "&amp;path=" ~ encodeUrlParameter(path)
		~ "\">View source</a></body></html>";
}

string renderWrapperDisabled(int tid, string path)
{
	return renderSourceLink(tid, path,
		"Rendering HTML/SVG is disabled for this address. Set <code>CYDO_CONTENT_HOST</code> (see docs/deployment.md in the CyDo repository).");
}

string renderWrapperUnavailable(int tid, string path, string reason)
{
	return renderSourceLink(tid, path, "Unavailable: " ~ encodeEntities(reason));
}

unittest
{
	import std.array : array;
	import std.range : repeat;

	auto label = 'a'.repeat(63).array.idup;
	auto prefix = label ~ "." ~ label ~ "." ~ label ~ ".";
	foreach (host; ["cydo-content.example.net", "a.localhost", "a.0xg", "0x1.example", prefix ~ label[0 .. 61]])
		assert(parseContentHost(host), host);
	foreach (host; ["", "localhost", "Example.net", "http://x.y", "x.y:443", "x.y.",
		"-a.b", "a-.b", "a..b", "1.2.3.4", "a.09",
		"preview.0x1", "192.0.2.0x1", "0x7f.0x1", "a.0x", "a.0X1", label ~ "a.b", prefix ~ label[0 .. 62], "[::1]"])
		assert(!parseContentHost(host), host);
}

unittest
{
	import cydo.web.request_policy : parseHostHeader;

	static struct Case
	{
		string mainHost;
		string configured;
		string expected;
	}
	foreach (test; [
		Case("localhost:3940", null, "cydo-content.localhost:3940"),
		Case("localhost:3940", "c.example", "cydo-content.localhost:3940"),
		Case("127.0.0.1", null, "cydo-content.localhost"),
		Case("cydo.example", "c.example", "c.example"),
		Case("cydo.example:8443", "c.example", "c.example:8443"),
		Case("cydo.example", null, null),
		Case("[::1]:3940", null, null),
		Case("[::1]:3940", "c.example", null),
	])
	{
		auto authority = contentAuthority(parseHostHeader(test.mainHost).get, test.configured);
		assert(authority.isNull == (test.expected is null), test.mainHost);
		if (!authority.isNull)
			assert(formatAuthority(authority.get) == test.expected, test.mainHost);
	}
}

unittest
{
	enum token = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmn-_0";
	enum prefix = "/" ~ token ~ "/";
	auto entry = parseContentPath(prefix ~ "a.html").get;
	assert(entry.token == token);
	assert(entry.segments == ["a.html"]);
	assert(parseContentPath(prefix ~ "sub/b%20c.png").get.segments == ["sub", "b c.png"]);
	assert(parseContentPath(prefix ~ "caf%C3%A9+%252F.svg").get.segments == ["café+%2F.svg"]);
	assert(parseContentPath(prefix ~ "café.svg").get.segments == ["café.svg"]);
	assert(parseContentPath(prefix ~ "caf\xC3%A9.svg").get.segments == ["café.svg"]);
	assert(parseContentPath(prefix ~ "\xFF.png").isNull);
	assert(parseContentPath(prefix ~ "%C0%AF.png").isNull);

	foreach (path; [prefix, "/" ~ token, prefix ~ "/a", prefix ~ "a/", prefix ~ "a//b",
		prefix ~ "%2e%2e/a", prefix ~ "../a", prefix ~ "./a", prefix ~ "a%2Fb", prefix ~ "a%00",
		prefix ~ "%ff", prefix ~ "a%2", "/" ~ token[1 .. $] ~ "/a", "/" ~ token ~ "A/a",
		"/" ~ token[1 .. $] ~ "=/a"])
		assert(parseContentPath(path).isNull, path);
}

unittest
{
	foreach (path; ["page.html", "page.HTM", "image.svg", "/dir/.html", ".HTM", ".svg"])
		assert(contentType(path).document, path);
	foreach (path; ["page.xhtml", "page.xml", "script.js", "page.pdf", "clip.mp4", "song.mp3", "README"])
		assert(contentType(path).mediaType is null, path);
	foreach (path; ["image.png", "style.css", "font.woff2"])
		assert(contentType(path).mediaType !is null && !contentType(path).document, path);
}

unittest
{
	ContentGrants grants;
	auto start = MonoTime.currTime;
	auto gallery = ContentScope(7, "/w/gallery", "localhost:3940", null);
	auto token = grants.mint(gallery, start);
	assert(grants.use(token, start + 29.minutes).get == gallery);
	assert(grants.use(token, start + 58.minutes).get == gallery);
	assert(grants.use(token, start + 88.minutes).isNull);
	assert(grants.mint(gallery, start + 88.minutes) != token);

	auto current = grants.mint(gallery, start + 88.minutes);
	auto forged = (current[0] == 'A' ? "B" : "A") ~ current[1 .. $];
	assert(grants.use(forged, start + 88.minutes).isNull);
	assert(grants.lookup(current, start + 117.minutes).get == gallery);
	assert(grants.use(current, start + 118.minutes).isNull);
}

unittest
{
	ContentGrants grants;
	auto start = MonoTime.currTime;
	auto gallery = ContentScope(7, "/w/gallery", "localhost:3940", "session-a");
	auto token = grants.mint(gallery, start);
	assert(grants.mint(gallery, start + 29.minutes) == token);
	assert(grants.lookup(token, start + 58.minutes).get == gallery);
	foreach (other; [
		ContentScope(8, gallery.root, gallery.mainAuthority, gallery.sessionHash),
		ContentScope(gallery.tid, "/w/other", gallery.mainAuthority, gallery.sessionHash),
		ContentScope(gallery.tid, gallery.root, "localhost:8443", gallery.sessionHash),
		ContentScope(gallery.tid, gallery.root, gallery.mainAuthority, "session-b"),
		ContentScope(gallery.tid, gallery.root, gallery.mainAuthority, null),
	])
	{
		auto otherToken = grants.mint(other, start + 58.minutes);
		assert(otherToken != token);
		assert(grants.lookup(otherToken, start + 58.minutes).get == other);
	}

	auto otherSession = grants.mint(ContentScope(7, "/w/gallery", "localhost:3940", "session-b"), start + 58.minutes);
	grants.revoke(["session-a"]);
	assert(grants.use(token, start + 58.minutes).isNull);
	assert(grants.use(otherSession, start + 58.minutes).get.sessionHash == "session-b");
}

unittest
{
	assert(!parseContentHost("content.\xFFexample"));
	assert(!validPreviewHost("content.\xFFexample"));
	assert(!validPreviewHost("[::1\0junk]"));
}

unittest
{
	// Preserve Linux's former inet_pton classification for bracketed literals
	// and its DNS-label classification for other hosts.
	foreach (host; [
		"[::]", "[::1]", "[2001:DB8::a]", "[1:2:3:4:5:6:7:8]",
		"[::ffff:1.2.3.4]", "[1:2:3:4:5:6:0.255.0.255]",
		"127.0.0.1", "999.1.2.3", "localhost", "preview-host.example",
	])
		assert(validPreviewHost(host), host);

	foreach (host; [
		"::1", "::ffff:1.2.3.4", "[fe80::1%eth0]", "[fe80::1%25eth0]", "[fe80::1%3]",
		"[]", "[::1", "[::1]:80", "[127.0.0.1]", "[1:2:3:4:5:6:7]",
		"[1:2:3:4:5:6:7:8:9]", "[1:2:3:4:5:6:7::8]", "[1::2::3]", "[:::1]",
		"[::10000]", "[::g]", "[::ffff:1.2.3]", "[::ffff:1.2.3.256]",
		"[::ffff:1.2.3.04]", "[1.2.3.4::]", "", "preview..example", "preview.example.",
		"Preview.example", "-preview.example",
	])
		assert(!validPreviewHost(host), host);
}

unittest // Live-file headers never let file content run, and name the download.
{
	static struct Case
	{
		string mediaType;
		string policy;
		string disposition;
	}
	enum strict = "sandbox; default-src 'none'";
	enum playable = "sandbox allow-same-origin; default-src 'none'; media-src 'self'";
	foreach (test; [
		Case("video/mp4", playable, "inline"),
		Case("audio/wav", playable, "inline"),
		Case("image/png", strict, "inline"),
		Case("application/pdf", strict, "inline"),
		Case("text/plain; charset=utf-8", strict, "inline"),
		Case("application/octet-stream", strict, "attachment"),
	])
	{
		auto headers = shownFileHeaders("/dir/a \"b\"\r\nc\u00e9'.x", test.mediaType);
		assert(headers["Content-Security-Policy"] == test.policy, test.mediaType);
		assert(!headers["Content-Security-Policy"].canFind("allow-scripts"), test.mediaType);
		assert(headers["Content-Disposition"]
			== test.disposition ~ "; filename*=UTF-8''a%20%22b%22%0D%0Ac%C3%A9%27.x",
			headers["Content-Disposition"]);
		assert(headers["X-Content-Type-Options"] == "nosniff");
		assert(headers["Cache-Control"] == "no-store");
	}
}
