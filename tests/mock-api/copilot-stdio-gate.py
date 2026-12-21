"""Relay real Copilot stdio with gates for selected test prompts."""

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
steer_prompt = 'reply with "before-steer" copilot-response-gate=subagent-steer'
steer_tool = None
steer_agent = None
steer_startup = []
Thread(target=forward_requests, daemon=True).start()
for message, frame in frames(child.stdout):
    event = message.get("params", {}).get("event", {})
    data = event.get("data", {})
    if (
        event.get("type") == "tool.execution_start"
        and isinstance(data.get("arguments"), dict)
        and data["arguments"].get("prompt") == steer_prompt
    ):
        steer_tool = data["toolCallId"]
    if (
        steer_tool is not None
        and event.get("type") == "subagent.started"
        and data["toolCallId"] == steer_tool
    ):
        steer_agent = event["agentId"]
        steer_tool = None

    # Deliver the native startup events together, before CyDo can process
    # a task-list reply or the test's child subscription between them.
    if steer_agent is not None:
        steer_startup.append(frame)
        if (
            event.get("type") == "user.message"
            and event.get("agentId") == steer_agent
            and data["content"] == steer_prompt
        ):
            forward(b"".join(steer_startup))
            steer_startup.clear()
            steer_agent = None
        continue

    gate = gates.pop(message.get("id"), None) if "method" not in message else None
    if gate is not None or held:
        held.append(frame)
        if (
            event.get("type") == "permission.requested"
            and event["data"]["permissionRequest"]["kind"] == "mcp"
        ):
            forward(b"".join(held))
            held.clear()
    else:
        forward(frame)
sys.exit(child.wait())
