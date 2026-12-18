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
	HttpsServer createHttpsServer(string cert, string key)
	{
		throw new Exception("TLS on Windows is not implemented yet");
	}
}
