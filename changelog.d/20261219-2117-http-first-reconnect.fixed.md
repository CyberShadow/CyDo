CyDo avoids repeated WebSocket failures while the server is down

CyDo and its notification worker now wait for a successful HTTP response before reopening the live connection after a disconnect. The time between checks grows while the server is unavailable, so an outage is less likely to trigger browser connection throttling. The notification worker also stops retrying when the session ends.
