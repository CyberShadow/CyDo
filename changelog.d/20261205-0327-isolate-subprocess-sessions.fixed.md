Isolate backend subprocesses from the server terminal

CyDo starts workspace discovery, Claude file rewind, and other backend subprocesses in separate sessions. This prevents those subprocesses from using the server’s controlling terminal to inject input.
