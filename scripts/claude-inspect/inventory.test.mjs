import assert from "node:assert/strict";
import { test } from "node:test";
import { checkProtocol, observeProtocol } from "./inventory.mjs";

const reviewed = (kind, details = {}) => ({
  class: kind,
  sources: ["observed"],
  note: "Synthetic capture fixture",
  ...details,
});
const fields = (...names) =>
  Object.fromEntries(names.map((name) => [name, reviewed("read")]));
const manifest = {
  stdin: {
    control_request: fields("type", "request_id", "request"),
    control_response: fields("type", "response"),
    user: fields("type", "message"),
  },
  stdout: {
    "result/success": reviewed("translated"),
    stream_event: reviewed("partial", { fields: fields("type", "event") }),
    control_request: reviewed("partial", {
      fields: fields("type", "request_id", "request"),
    }),
    control_response: reviewed("partial", {
      fields: fields("type", "response"),
    }),
    transcript_mirror: reviewed("partial", {
      fields: fields("type", "filePath", "entries"),
    }),
  },
  control: {
    initialize: reviewed("sent", {
      direction: "host_to_cli",
      response: fields("commands"),
    }),
    get_usage: reviewed("sent", {
      direction: "host_to_cli",
      response: fields("usage"),
    }),
    hook_callback: reviewed("handled", {
      direction: "cli_to_host",
      request: fields("subtype", "input"),
    }),
    mcp_set_servers: { class: "unused", direction: "both", sources: ["sdk"] },
  },
  controlEnvelope: {
    success: fields("subtype", "request_id", "response"),
    error: fields("subtype", "request_id", "error"),
  },
  journal: { user: reviewed("translated") },
};

function request(subtype, body = {}, request_id = "request-1") {
  return { type: "control_request", request_id, request: { subtype, ...body } };
}

function response(body, envelope = {}) {
  return {
    type: "control_response",
    response: {
      subtype: "success",
      request_id: "request-1",
      response: body,
      ...envelope,
    },
  };
}

function mirror(type) {
  return {
    type: "transcript_mirror",
    filePath: "session.jsonl",
    entries: [{ type, extra: true }],
  };
}

function capture({ stdin = [], stdout = [] }) {
  const ndjson = (frames) =>
    frames.map((frame) => JSON.stringify(frame) + "\n").join("");
  return { stdin: ndjson(stdin), stdout: ndjson(stdout) };
}

function check(captures, expect) {
  return checkProtocol(
    manifest,
    observeProtocol(captures.map(capture)),
    expect
  );
}

function rejects(run, item, expect) {
  const diagnostics = check([run], expect);
  assert.equal(diagnostics.length, 1, JSON.stringify(diagnostics));
  assert.match(diagnostics[0], item);
}

test("accepts reviewed frames and resolves reused request IDs within each process", () => {
  assert.deepEqual(
    check(
      [
        {
          stdin: [request("initialize"), request("get_usage", {}, "request-2")],
          stdout: [
            response({ usage: {} }, { request_id: "request-2" }),
            response({ commands: [] }),
            { type: "result", subtype: "success", translated_by_d: true },
            { type: "stream_event", event: {} },
            mirror("user"),
          ],
        },
        { stdin: [request("get_usage")], stdout: [response({ usage: {} })] },
        { stdout: [request("hook_callback", { input: {} })] },
      ],
      ["result/success", "transcript_mirror"]
    ),
    []
  );
});

test("reports an unknown stdout kind", () => {
  rejects(
    { stdout: [{ type: "system", subtype: "unexpected" }] },
    /system\/unexpected/
  );
});

test("reports an unknown key on a partial stdout kind", () => {
  rejects(
    { stdout: [{ type: "stream_event", event: {}, unexpected_key: true }] },
    /unexpected_key/
  );
});

test("reports a host-to-CLI control observed on stdout", () => {
  rejects({ stdout: [request("initialize")] }, /initialize/);
});

test("reports a CLI-to-host control observed on stdin", () => {
  rejects(
    { stdin: [request("hook_callback", { input: {} })] },
    /hook_callback/
  );
});

test("reports an unknown CLI-sent control subtype", () => {
  rejects({ stdout: [request("unexpected_control")] }, /unexpected_control/);
});

test("reports an unknown host-sent control subtype", () => {
  rejects({ stdin: [request("unexpected_control")] }, /unexpected_control/);
});

test("reports an unknown handled request body key", () => {
  rejects(
    { stdout: [request("hook_callback", { input: {}, unexpected_key: true })] },
    /unexpected_key/
  );
});

for (const direction of ["stdin", "stdout"]) {
  test(`reports an unused control observed on ${direction}`, () => {
    rejects({ [direction]: [request("mcp_set_servers")] }, /mcp_set_servers/);
  });
}

test("reports a response key under the operation identified by the stdin request ID", () => {
  rejects(
    {
      stdin: [request("initialize")],
      stdout: [response({ usage: {} })],
    },
    /initialize.*usage/
  );
});

test("reports an unknown success envelope key", () => {
  rejects(
    {
      stdin: [request("initialize")],
      stdout: [response({ commands: [] }, { unexpected_key: true })],
    },
    /unexpected_key/
  );
});

test("reports an unknown error envelope key", () => {
  rejects(
    {
      stdin: [request("initialize")],
      stdout: [
        {
          type: "control_response",
          response: {
            subtype: "error",
            request_id: "request-1",
            error: "failed",
            unexpected_key: true,
          },
        },
      ],
    },
    /unexpected_key/
  );
});

test("reports an unknown mirrored journal row type", () => {
  rejects({ stdout: [mirror("unexpected_row")] }, /unexpected_row/);
});

test("reports an expected kind when the capture never produced it", () => {
  rejects(
    { stdout: [{ type: "stream_event", event: {} }] },
    /result\/success/,
    ["result/success"]
  );
});

test("parses capture JSON preceded by whitespace", () => {
  const inventory = observeProtocol([
    {
      stdin: "",
      stdout: ' \t{"type":"result","subtype":"success"}\r\n',
    },
  ]);
  assert.deepEqual(checkProtocol(manifest, inventory, ["result/success"]), []);
});

test("an EOF tail is diagnosed and does not satisfy expect", () => {
  const inventory = observeProtocol([
    { stdin: "", stdout: '{"type":"result","subtype":"success"}' },
  ]);
  assert.deepEqual(checkProtocol(manifest, inventory, ["result/success"]), [
    "unterminated capture record at stdout.ndjson line 1",
    "expected result/success in capture",
  ]);
});

test("reports a truncated final capture line", () => {
  const inventory = observeProtocol([
    { stdin: "", stdout: '{"type":"result"' },
  ]);
  assert.deepEqual(checkProtocol(manifest, inventory), [
    "unterminated capture record at stdout.ndjson line 1",
  ]);
});

test("reports non-JSON and non-object lines", () => {
  const inventory = observeProtocol([
    { stdin: "", stdout: "plain text\n[]\n" },
  ]);
  assert.deepEqual(checkProtocol(manifest, inventory), [
    "invalid capture JSON at stdout.ndjson line 1",
    "expected capture JSON object at stdout.ndjson line 2",
  ]);
});

test("reports an unmatched response body", () => {
  rejects(
    { stdout: [response({ commands: [] })] },
    /unmatched control response envelope/
  );
});

test("reviews an echoed host reply against its CLI-initiated operation", () => {
  const review = structuredClone(manifest);
  review.control.hook_callback.echo = fields("hookSpecificOutput");
  const inventory = observeProtocol([
    capture({
      stdin: [response({ hookSpecificOutput: {} })],
      stdout: [
        request("hook_callback", { input: {} }),
        response({ hookSpecificOutput: {} }),
      ],
    }),
  ]);
  assert.deepEqual(checkProtocol(review, inventory), []);
  assert.deepEqual(checkProtocol(manifest, inventory), [
    "unknown hook_callback echoed response.hookSpecificOutput",
  ]);
});

test("reports an unknown stdin kind", () => {
  rejects({ stdin: [{ type: "surprise" }] }, /unknown stdin kind surprise/);
});

test("reviews outer stdin control envelope keys in both directions", () => {
  rejects(
    { stdin: [{ ...request("initialize"), extra: true }] },
    /unknown stdin control_request.extra/
  );
  rejects(
    {
      stdin: [{ ...response({}), extra: true }],
      stdout: [request("hook_callback", { input: {} })],
    },
    /unknown stdin control_response.extra/
  );
});

test("rejects missing and malformed IDs before correlating requests", () => {
  for (const id of [null, 123, ""]) {
    rejects(
      { stdin: [{ ...request("initialize"), request_id: id }] },
      /request_id at stdin.ndjson line 1/
    );
    rejects(
      { stdout: [response({}, { request_id: id })] },
      /request_id at stdout.ndjson line 1/
    );
  }
  rejects(
    {
      stdin: [{ type: "control_request", request: { subtype: "initialize" } }],
    },
    /request_id at stdin.ndjson line 1/
  );
  rejects(
    {
      stdout: [{ type: "control_response", response: { subtype: "success" } }],
    },
    /request_id at stdout.ndjson line 1/
  );
});

test("rejects duplicate IDs across requests within one process", () => {
  rejects(
    { stdin: [request("initialize"), request("get_usage")] },
    /duplicate request_id request-1 at stdin.ndjson line 2/
  );
  rejects(
    {
      stdin: [request("initialize")],
      stdout: [request("hook_callback", { input: {} })],
    },
    /duplicate request_id request-1 at stdout.ndjson line 1/
  );
});

test("rejects numeric and array request and response bodies", () => {
  for (const body of [42, []]) {
    rejects(
      { stdin: [{ ...request("initialize"), request: body }] },
      /request object.*at stdin.ndjson line 1/
    );
    rejects(
      { stdin: [request("initialize")], stdout: [response(body)] },
      /response body object at stdout.ndjson line 1/
    );
  }
});

test("rejects unmatched envelopes without bodies and host replies without CLI requests", () => {
  for (const envelope of [
    { subtype: "success", request_id: "missing" },
    { subtype: "error", request_id: "missing", error: "failure" },
  ]) {
    rejects(
      { stdout: [{ type: "control_response", response: envelope }] },
      /unmatched control response envelope.*stdout.ndjson line 1/
    );
  }
  rejects(
    { stdin: [response({})] },
    /unmatched host reply.*stdin.ndjson line 1/
  );
});

test("an echo must match values as well as keys", () => {
  rejects(
    {
      stdin: [response({ hookSpecificOutput: { permissionDecision: "deny" } })],
      stdout: [
        request("hook_callback", { input: {} }),
        response({ hookSpecificOutput: { permissionDecision: "allow" } }),
      ],
    },
    /mismatched control response echo.*stdout.ndjson line 2/
  );
});

test("rejects non-string discriminants before checking expectations", () => {
  rejects(
    { stdout: [{ type: "result", subtype: ["success"] }] },
    /string type and subtype.*stdout.ndjson line 1/
  );
  rejects(
    { stdin: [{ type: ["user"], message: {} }] },
    /string type and subtype.*stdin.ndjson line 1/
  );
});

test("diagnoses invalid UTF-8 by capture file and line", () => {
  for (const stream of ["stdin", "stdout"]) {
    const inventory = observeProtocol([
      {
        directory: "/capture/123",
        stdin: "",
        stdout: "",
        [stream]: Buffer.from([10, 0xff, 10]),
      },
    ]);
    assert.deepEqual(checkProtocol(manifest, inventory), [
      `invalid capture JSON at /capture/123/${stream}.ndjson line 1`,
      `invalid capture UTF-8 at /capture/123/${stream}.ndjson line 2`,
    ]);
  }
});

test("only trims JSON parser whitespace", () => {
  const inventory = observeProtocol([
    { stdin: "", stdout: '\u00a0{"type":"result","subtype":"success"}\n' },
  ]);
  assert.deepEqual(checkProtocol(manifest, inventory), [
    "invalid capture JSON at stdout.ndjson line 1",
  ]);
});

test("reports a whitespace-only LF record", () => {
  const inventory = observeProtocol([{ stdin: "", stdout: " \t\n" }]);
  assert.deepEqual(checkProtocol(manifest, inventory), [
    "invalid capture JSON at stdout.ndjson line 1",
  ]);
});

test("a slash in a wire type is diagnosed and does not satisfy expect", () => {
  const inventory = observeProtocol([
    capture({ stdout: [{ type: "result/success" }] }),
  ]);
  assert.deepEqual(checkProtocol(manifest, inventory, ["result/success"]), [
    "expected string type and subtype discriminants without '/' in type at stdout.ndjson line 1",
    "expected result/success in capture",
  ]);
});

test("an echo whose envelope gains a classified member is a mismatch", () => {
  const review = structuredClone(manifest);
  review.control.hook_callback.echo = fields("hookSpecificOutput");
  review.controlEnvelope.success.pending_permission_requests =
    reviewed("ignored");
  const reply = response({ hookSpecificOutput: {} });
  const echo = response(
    { hookSpecificOutput: {} },
    { pending_permission_requests: [] }
  );
  const inventory = observeProtocol([
    capture({
      stdin: [reply],
      stdout: [request("hook_callback", { input: {} }), echo],
    }),
  ]);
  assert.deepEqual(checkProtocol(review, inventory), [
    "mismatched control response echo for request_id request-1 at stdout.ndjson line 2",
  ]);
});

test("every duplicate CLI response body is checked against its operation", () => {
  rejects(
    {
      stdin: [request("initialize")],
      stdout: [
        response({ commands: [] }),
        response({ commands: [], extra: true }),
      ],
    },
    /unknown initialize response.extra/
  );
});
