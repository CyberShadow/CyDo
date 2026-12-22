module cydo.web.endpoints;

import std.algorithm : canFind;
import std.string : startsWith;

import cydo.protocol : serverPathPrefix;

package(cydo):

enum webSocketResource = serverPathPrefix ~ "/ws";

immutable pwaPublicFiles = [
	"manifest.json",
	"icon-192.png",
	"icon-512.png",
	"apple-touch-icon.png",
	"favicon.svg",
	"logo-banner.svg",
	"login.css",
	"login.js",
];

enum EndpointKind
{
	site,
	publicFile,
	asset,
	reserved,
	webSocket,
	webSocketAttempt,
	preview,
	rawSource,
	liveFile,
	usageHistory,
	usageCapacity,
	gitCommit,
	gitCommitFile,
	gitSubjects,
	draftImage,
	loginPage,
	login,
	loginLink,
	authStatus,
	authSessions,
	revokeSession,
	logout,
	logoutAll,
}

struct Endpoint
{
	EndpointKind kind;
	bool navigation;
}

Endpoint classifyEndpoint(string path, string method)
{
	with (EndpointKind)
	{
		const readsFile = method == "GET" || method == "HEAD";
		if (path == serverPathPrefix)
			return Endpoint(reserved);
		if (!path.startsWith(serverPathPrefix ~ "/"))
		{
			if (readsFile && path.length > 1 && pwaPublicFiles.canFind(path[1 .. $]))
				return Endpoint(publicFile);
			return Endpoint(site, method == "GET");
		}

		if (readsFile && path.startsWith(serverPathPrefix ~ "/assets/"))
			return Endpoint(asset);

		switch (method ~ " " ~ path)
		{
			case "GET " ~ webSocketResource: return Endpoint(webSocket);
			case "GET " ~ serverPathPrefix ~ "/api/websocket-attempt": return Endpoint(webSocketAttempt);
			case "GET " ~ serverPathPrefix ~ "/preview": return Endpoint(preview, true);
			case "GET " ~ serverPathPrefix ~ "/api/raw-source":
			case "HEAD " ~ serverPathPrefix ~ "/api/raw-source": return Endpoint(rawSource);
			case "GET " ~ serverPathPrefix ~ "/api/live-file":
			case "HEAD " ~ serverPathPrefix ~ "/api/live-file":
			case "PUT " ~ serverPathPrefix ~ "/api/live-file": return Endpoint(liveFile);
			case "GET " ~ serverPathPrefix ~ "/api/usage-history": return Endpoint(usageHistory);
			case "GET " ~ serverPathPrefix ~ "/api/usage-capacity": return Endpoint(usageCapacity);
			case "GET " ~ serverPathPrefix ~ "/api/git-commit":
			case "HEAD " ~ serverPathPrefix ~ "/api/git-commit": return Endpoint(gitCommit);
			case "GET " ~ serverPathPrefix ~ "/api/git-commit-file":
			case "HEAD " ~ serverPathPrefix ~ "/api/git-commit-file": return Endpoint(gitCommitFile);
			case "POST " ~ serverPathPrefix ~ "/api/git-commit-subjects": return Endpoint(gitSubjects);
			case "GET " ~ serverPathPrefix ~ "/api/draft-image":
			case "POST " ~ serverPathPrefix ~ "/api/draft-image": return Endpoint(draftImage);
			case "GET " ~ serverPathPrefix ~ "/auth/login": return Endpoint(loginPage, true);
			case "POST " ~ serverPathPrefix ~ "/auth/login": return Endpoint(login);
			case "GET " ~ serverPathPrefix ~ "/auth/link": return Endpoint(loginLink, true);
			case "GET " ~ serverPathPrefix ~ "/auth/status": return Endpoint(authStatus);
			case "GET " ~ serverPathPrefix ~ "/auth/sessions": return Endpoint(authSessions);
			case "POST " ~ serverPathPrefix ~ "/auth/sessions/revoke": return Endpoint(revokeSession);
			case "POST " ~ serverPathPrefix ~ "/auth/logout": return Endpoint(logout);
			case "POST " ~ serverPathPrefix ~ "/auth/logout-all": return Endpoint(logoutAll);
			default: return Endpoint(reserved);
		}
	}
}

unittest // Page navigation and data endpoints share the dispatch classification.
{
	with (EndpointKind)
	{
		assert(classifyEndpoint("/_/preview", "GET") == Endpoint(preview, true));
		assert(classifyEndpoint("/_/preview", "HEAD") == Endpoint(reserved));
		assert(classifyEndpoint("/_/auth/login", "GET") == Endpoint(loginPage, true));
		assert(classifyEndpoint("/_/auth/login", "POST") == Endpoint(login));
		assert(classifyEndpoint("/_/auth/link", "GET") == Endpoint(loginLink, true));
		assert(classifyEndpoint("/_/auth/status", "GET") == Endpoint(authStatus));
		assert(classifyEndpoint("/_/auth/logout", "GET") == Endpoint(reserved));
		assert(classifyEndpoint("/_/api/live-file", "GET") == Endpoint(liveFile));
		assert(classifyEndpoint("/_/assets/app.js", "GET") == Endpoint(asset));
		assert(classifyEndpoint("/_/assets/app.js", "POST") == Endpoint(reserved));
		assert(classifyEndpoint("/_/api/not-real", "GET") == Endpoint(reserved));
		assert(classifyEndpoint("/_", "GET") == Endpoint(reserved));
		assert(classifyEndpoint("/_example/project", "GET") == Endpoint(site, true));
		assert(classifyEndpoint("/_/ws", "GET") == Endpoint(webSocket));
		assert(classifyEndpoint("/_/api/websocket-attempt", "GET") == Endpoint(webSocketAttempt));
		assert(classifyEndpoint("/_/api/websocket-attempt", "HEAD") == Endpoint(reserved));
		assert(classifyEndpoint("/_/api/websocket-attempt", "POST") == Endpoint(reserved));
		assert(classifyEndpoint("/manifest.json", "GET") == Endpoint(publicFile));
		assert(classifyEndpoint("/api/project", "GET") == Endpoint(site, true));
	}
}
