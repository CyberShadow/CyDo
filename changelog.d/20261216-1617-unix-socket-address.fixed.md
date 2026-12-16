Log the bound Unix socket address at startup

On Linux, set `CYDO_LISTEN_SOCKET` to an empty value to let the kernel choose an abstract socket name. CyDo logs the assigned name with a `unix:@` prefix.
