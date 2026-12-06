Shutdown no longer hangs after a failed or interrupted agent launch

The backend restarts interrupted system calls during agent launch when it receives a shutdown signal. CyDo now sets up process tracking and I/O before starting the agent, so a setup failure leaves no untracked agent process for shutdown to wait on.
