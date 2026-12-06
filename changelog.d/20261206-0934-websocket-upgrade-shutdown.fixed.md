The backend no longer crashes on shutdown after a WebSocket upgrade

CyDo can now shut down cleanly when a connection has been reused for both ordinary HTTP requests and a WebSocket. No user action is needed.
