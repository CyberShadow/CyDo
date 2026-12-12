Lower backend memory use after sending images

The backend no longer keeps whole WebSocket messages and agent output lines in memory because a small identifier from them was still referenced. Tasks that sent or received images could previously hold many megabytes per message until restart.
