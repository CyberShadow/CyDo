Running Claude tasks no longer keep whole transcript read buffers in server memory

The server tracks rows using compact fingerprints and keeps its own copies of the identifiers it needs. Each running Claude task retains less memory, especially when its transcript contains large tool results.
