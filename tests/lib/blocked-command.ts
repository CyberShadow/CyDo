import { randomUUID } from "node:crypto";
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";

export function blockedCommand(
  workspace: string,
  label: string,
  commandLabel?: string,
) {
  const started = join(workspace, `${label}-${randomUUID()}.started`);
  const release = `${started}.release`;
  // Mapped restart cases still display the original command in the tool row.
  const labelCommand = commandLabel ? `: '${commandLabel}' && ` : "";
  // The tool timeout is a backstop. The command exits when released or killed.
  const command = `${labelCommand}touch '${started}' && until test -f '${release}'; do sleep 0.1; done`;
  return {
    command,
    prompt: `run command with timeout 600000 ${command}`,
    started,
    releasePath: release,
    waitForStart: (client: HarnessClient) =>
      client.waitFor(`${label} command starts`, () => existsSync(started)),
    release: () => writeFileSync(release, ""),
  };
}
