Reduce initial downloads on slow or metered connections

CyDo compresses the initial task list and other WebSocket messages when the client offers `permessage-deflate`. HTTP clients that advertise gzip or deflate can also receive compressed text and JSON responses.
