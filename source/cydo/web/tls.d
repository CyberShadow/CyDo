module cydo.web.tls;

import ae.net.http.server : HttpsServer;

version (Posix)
{
	import ae.net.ssl.openssl;

	mixin SSLUseLib;

	HttpsServer createHttpsServer(string cert, string key)
	{
		auto server = new HttpsServer();
		server.ctx.setCertificate(cert);
		server.ctx.setPrivateKey(key);
		return server;
	}
}
else version (Windows)
{
	import ae.net.ssl.schannel;

	HttpsServer createHttpsServer(string pfx, string password)
	{
		auto server = new HttpsServer();
		server.ctx.setIdentityFromPKCS12(pfx, password);
		return server;
	}
}

/// Delete the imported machine key. The owner calls this once on normal or
/// exceptional exit, after the HTTPS connections drain on graceful shutdown.
void releaseHttpsContext(HttpsServer server)
{
	version (Windows)
	{
		destroy(server.ctx);
		server.ctx = null;
	}
}
