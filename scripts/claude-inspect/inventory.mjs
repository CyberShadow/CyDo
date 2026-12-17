// Each LF-delimited record is strict UTF-8 JSON. An incomplete EOF tail or
// invalid record is diagnosed. Inventory validates only the values needed to
// derive names and attribute each response to one operation. An echo must
// match the whole host reply envelope. Expectations describe frames on the
// wire. Driver diagnostics separately cover frame validity and handling.
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { setTimeout } from "node:timers/promises";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";

export async function readCaptures(directory) {
  const processes = readdirSync(directory)
    .sort()
    .map((pid) => join(directory, pid));
  const deadline = Date.now() + 10_000;
  for (const process of processes) {
    for (const stream of ["stdin", "stdout"]) {
      while (!existsSync(join(process, stream + ".done"))) {
        if (Date.now() >= deadline)
          throw Error(`capture writer did not finish: ${process}/${stream}`);
        await setTimeout(10);
      }
    }
  }
  return processes.map((process) => ({
    directory: process,
    stdin: readFileSync(join(process, "stdin.ndjson")),
    stdout: readFileSync(join(process, "stdout.ndjson")),
  }));
}

const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
const object = (value) =>
  value !== null && typeof value === "object" && !Array.isArray(value);
const identifier = (value) => typeof value === "string" && value.length > 0;

function* frames(capture, stream, diagnostics) {
  const file = join(capture.directory ?? "", stream + ".ndjson");
  const bytes = Buffer.from(capture[stream]);
  for (let start = 0, number = 1; start < bytes.length; number++) {
    const newline = bytes.indexOf(10, start);
    const location = `${file} line ${number}`;
    const report = (message) => diagnostics.push(`${message} at ${location}`);
    if (newline < 0) {
      report("unterminated capture record");
      break;
    }
    const raw = bytes.subarray(start, newline);
    start = newline + 1;
    let line;
    try {
      line = decoder.decode(raw);
    } catch {
      report("invalid capture UTF-8");
      continue;
    }
    let frame;
    try {
      frame = JSON.parse(line);
    } catch {
      report("invalid capture JSON");
      continue;
    }
    if (!object(frame)) {
      report("expected capture JSON object");
      continue;
    }
    if (
      !identifier(frame.type) ||
      (["system", "result"].includes(frame.type) && !identifier(frame.subtype))
    ) {
      report("expected string type and subtype discriminants");
      continue;
    }
    if (frame.type.includes("/")) {
      report(
        "expected string type and subtype discriminants without '/' in type"
      );
      continue;
    }
    if (
      frame.type === "control_request" ||
      frame.type === "control_cancel_request"
    ) {
      if (!identifier(frame.request_id)) {
        report("expected non-empty string request_id");
        continue;
      }
    }
    if (
      frame.type === "control_request" &&
      (!object(frame.request) || !identifier(frame.request.subtype))
    ) {
      report("expected request object with string subtype");
      continue;
    }
    if (frame.type === "control_response") {
      const envelope = frame.response;
      if (
        !object(envelope) ||
        !["success", "error"].includes(envelope.subtype)
      ) {
        report("expected success or error response envelope");
        continue;
      }
      if (!identifier(envelope.request_id)) {
        report("expected non-empty string request_id");
        continue;
      }
      if (Object.hasOwn(envelope, "response") && !object(envelope.response)) {
        report("expected response body object");
        continue;
      }
    }
    if (
      frame.type === "transcript_mirror" &&
      (!Array.isArray(frame.entries) ||
        !frame.entries.every(
          (entry) => object(entry) && identifier(entry.type)
        ))
    ) {
      report("expected mirror entries with string types");
      continue;
    }
    yield { frame, report };
  }
}

function add(table, name, keys) {
  const members = table.get(name) ?? new Set();
  for (const key of keys) members.add(key);
  table.set(name, members);
}

// Store discriminants and key names only. Request IDs are process-local.
export function observeProtocol(captures) {
  const stdin = new Map();
  const stdout = new Map();
  const hostControls = new Map();
  const cliControls = new Map();
  const controlEnvelope = new Map();
  const responses = new Map();
  const journal = new Set();
  const echoes = new Map();
  const diagnostics = [];
  for (const capture of captures) {
    const requests = new Map();
    const cliRequests = new Map();
    const replies = new Map();
    const requestIds = new Set();
    function registerRequest(frame, report, operations) {
      if (requestIds.has(frame.request_id)) {
        report(`duplicate request_id ${frame.request_id}`);
        return false;
      }
      requestIds.add(frame.request_id);
      operations.set(frame.request_id, frame.request.subtype);
      return true;
    }
    for (const { frame, report } of frames(capture, "stdin", diagnostics)) {
      if (frame.type === "control_response") {
        const { request_id } = frame.response;
        if (replies.has(request_id)) {
          report(`duplicate host reply for request_id ${request_id}`);
          continue;
        }
        replies.set(request_id, { frame, report });
        continue;
      }
      if (frame.type === "control_request") {
        if (!registerRequest(frame, report, requests)) continue;
        add(hostControls, frame.request.subtype, Object.keys(frame.request));
      }
      add(stdin, frame.type, Object.keys(frame));
    }
    for (const { frame, report } of frames(capture, "stdout", diagnostics)) {
      const kind =
        frame.type === "system" || frame.type === "result"
          ? frame.type + "/" + frame.subtype
          : frame.type;
      if (frame.type === "control_request") {
        if (!registerRequest(frame, report, cliRequests)) continue;
        add(cliControls, frame.request.subtype, Object.keys(frame.request));
      } else if (frame.type === "control_response") {
        const { subtype, request_id, response } = frame.response;
        if (requests.has(request_id)) {
          add(responses, requests.get(request_id), Object.keys(response ?? {}));
        } else if (cliRequests.has(request_id) && replies.has(request_id)) {
          if (
            !isDeepStrictEqual(
              frame.response,
              replies.get(request_id).frame.response
            )
          ) {
            report(
              `mismatched control response echo for request_id ${request_id}`
            );
            continue;
          }
          add(echoes, cliRequests.get(request_id), Object.keys(response ?? {}));
        } else {
          report(
            `unmatched control response envelope for request_id ${request_id}`
          );
          continue;
        }
        add(controlEnvelope, subtype, Object.keys(frame.response));
      } else if (frame.type === "transcript_mirror") {
        for (const entry of frame.entries) journal.add(entry.type);
      }
      add(stdout, kind, Object.keys(frame));
    }
    for (const [id, { frame, report }] of replies) {
      if (!cliRequests.has(id)) {
        report(`unmatched host reply for request_id ${id}`);
        continue;
      }
      add(stdin, frame.type, Object.keys(frame));
      add(controlEnvelope, frame.response.subtype, Object.keys(frame.response));
    }
  }
  const sorted = (table) =>
    Object.fromEntries(
      [...table.keys()].sort().map((key) => [key, [...table.get(key)].sort()])
    );
  return {
    stdin: sorted(stdin),
    stdout: sorted(stdout),
    hostControls: sorted(hostControls),
    cliControls: sorted(cliControls),
    controlEnvelope: sorted(controlEnvelope),
    responses: sorted(responses),
    echoes: sorted(echoes),
    journal: [...journal].sort(),
    diagnostics,
  };
}

export function checkProtocol(manifest, inventory, expect = []) {
  const diagnostics = [...inventory.diagnostics];
  function checkFields(path, declared, observed) {
    for (const key of observed) {
      if (!Object.hasOwn(declared, key))
        diagnostics.push(`unknown ${path}.${key}`);
    }
  }

  for (const [kind, keys] of Object.entries(inventory.stdin)) {
    if (!Object.hasOwn(manifest.stdin, kind))
      diagnostics.push(`unknown stdin kind ${kind}`);
    else checkFields(`stdin ${kind}`, manifest.stdin[kind], keys);
  }
  for (const [kind, keys] of Object.entries(inventory.stdout)) {
    if (!Object.hasOwn(manifest.stdout, kind))
      diagnostics.push(`unknown stdout kind ${kind}`);
    else if (manifest.stdout[kind].class === "partial")
      checkFields(kind, manifest.stdout[kind].fields, keys);
  }
  for (const operation of Object.keys(inventory.hostControls)) {
    const entry = manifest.control[operation];
    if (entry?.class !== "sent" || entry.direction !== "host_to_cli") {
      diagnostics.push(`unexpected host control ${operation}`);
    }
  }
  for (const [operation, keys] of Object.entries(inventory.cliControls)) {
    const entry = manifest.control[operation];
    if (entry?.class !== "handled" || entry.direction !== "cli_to_host") {
      diagnostics.push(`unexpected CLI control ${operation}`);
    } else {
      checkFields(`${operation} request`, entry.request, keys);
    }
  }
  for (const [envelope, keys] of Object.entries(inventory.controlEnvelope)) {
    if (!Object.hasOwn(manifest.controlEnvelope, envelope))
      diagnostics.push(`unknown control envelope ${envelope}`);
    else
      checkFields(
        `control envelope ${envelope}`,
        manifest.controlEnvelope[envelope],
        keys
      );
  }
  for (const [operation, keys] of Object.entries(inventory.responses)) {
    const entry = manifest.control[operation];
    if (entry?.class === "sent")
      checkFields(`${operation} response`, entry.response, keys);
  }
  for (const [operation, keys] of Object.entries(inventory.echoes)) {
    const entry = manifest.control[operation];
    if (entry?.class === "handled")
      checkFields(`${operation} echoed response`, entry.echo ?? {}, keys);
  }
  for (const row of inventory.journal) {
    if (!Object.hasOwn(manifest.journal, row))
      diagnostics.push(`unknown mirror row ${row}`);
  }
  const observed = new Set([
    ...Object.keys(inventory.stdout),
    ...Object.keys(inventory.hostControls).map(
      (operation) => `stdin/control_request/${operation}`
    ),
    ...Object.keys(inventory.cliControls).map(
      (operation) => `control_request/${operation}`
    ),
    ...Object.keys(inventory.responses).map(
      (operation) => `control_response/${operation}`
    ),
    ...inventory.journal.map((row) => `journal/${row}`),
  ]);
  for (const kind of expect) {
    if (!observed.has(kind)) diagnostics.push(`expected ${kind} in capture`);
  }
  return diagnostics;
}
