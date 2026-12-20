"""Relay real Copilot stdio, gating only marked session.send responses."""

import json
import re
import subprocess
import sys
from threading import Thread

child = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
gates = {}


def frames(stream):
    for header in stream:
        length = int(header.removeprefix(b"Content-Length: "))
        separator = stream.readline()
        assert separator == b"\r\n"
        payload = stream.read(length)
        assert len(payload) == length
        yield json.loads(payload), header + separator + payload


def forward_requests():
    with child.stdin:
        for message, frame in frames(sys.stdin.buffer):
            if message.get("method") == "session.send":
                # Only a prompt suffix arms the gate. Title generation quotes the prompt.
                match = re.search(r"\bcopilot-ack-gate=([a-z-]+)\Z", message["params"]["prompt"])
                if match:
                    gates[message["id"]] = match[1]
            child.stdin.write(frame)
            child.stdin.flush()


def forward(frame):
    sys.stdout.buffer.write(frame)
    sys.stdout.buffer.flush()


# Forward the real acknowledgement first, preserving frame order, but pack
# it together with the corresponding tool request in one stdio write.
held = []
Thread(target=forward_requests, daemon=True).start()
for message, frame in frames(child.stdout):
    gate = gates.pop(message.get("id"), None) if "method" not in message else None
    if gate is not None or held:
        held.append(frame)
        event = message.get("params", {}).get("event", {})
        if (
            event.get("type") == "permission.requested"
            and event["data"]["permissionRequest"]["kind"] == "mcp"
        ):
            forward(b"".join(held))
            held.clear()
    else:
        forward(frame)
sys.exit(child.wait())
