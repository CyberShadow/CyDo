Sign in to CyDo in the browser and manage signed-in devices

Remove `CYDO_AUTH_USER` and `CYDO_AUTH_PASS` from your environment. Run `cydo passwd` to set a password, or use `cydo open` on the host for a one-time sign-in link. Use `cydo open <path>` to open a specific project. For an unauthenticated local deployment, set `CYDO_AUTH=disabled`. Without authentication, TCP listeners must bind to `localhost`, `127.0.0.1`, or `::1`. Unix sockets are exempt from the bind-address restriction. Main app requests and WebSocket upgrades must use `localhost`, `127.0.0.1`, or `[::1]` as the Host, with an optional port.

Open **Sessions…** in the account menu to see signed-in devices and revoke their sessions. Set `auth.session_lifetime` to change how long an unused session stays valid. The default is seven days.

Custom clients must send a single `Origin` matching the request’s public authority on unsafe HTTP requests, including on the Unix HTTP listener. Reverse proxies must preserve the public Host or authority and forward the client’s Origin.

Commits: a50cded0..b2b615f8 aee1ed3a ac764c5a 5e5bcab6 cfe65367 76fa6ea7
