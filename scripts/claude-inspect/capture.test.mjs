import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { observeProtocol } from "./inventory.mjs";

test("diff reports prototype-named additions and removals", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "claude-capture-diff-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const withNames = observeProtocol([
    {
      stdin:
        '{"type":"control_request","request_id":"1","request":{"subtype":"constructor"}}\n',
      stdout: '{"type":"__proto__"}\n',
    },
  ]);
  const before = join(dir, "before.json");
  const after = join(dir, "after.json");
  writeFileSync(before, JSON.stringify(observeProtocol([])));
  writeFileSync(after, JSON.stringify(withNames));
  const script = fileURLToPath(new URL("./capture.mjs", import.meta.url));
  for (const [from, to, sign] of [
    [before, after, "+"],
    [after, before, "-"],
  ]) {
    const result = execFileSync(
      process.execPath,
      [script, "--diff", from, to],
      { encoding: "utf8" }
    );
    assert.ok(result.includes(`${sign} stdout __proto__.type\n`));
    assert.ok(result.includes(`${sign} hostControls constructor.subtype\n`));
  }
});
