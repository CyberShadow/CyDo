CyDo can exit and restart after a worker thread fails to start

When a system limit prevents CyDo from starting a worker thread, the server can now exit cleanly from the runtime shutdown path so systemd can restart it.
