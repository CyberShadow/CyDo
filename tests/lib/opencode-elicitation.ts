import { copyFileSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

export function installOpenCodeElicitation(
  workspace: string,
  replyLog: string,
  env: Record<string, string> = {},
) {
  const script = join(workspace, "elicitation-mcp-fixture.mjs");
  copyFileSync("elicitation-mcp-fixture.mjs", script);

  const profilePath = join(
    process.env.XDG_CONFIG_HOME!,
    "opencode",
    "opencode.json",
  );
  const profile = JSON.parse(readFileSync(profilePath, "utf8"));
  profile.mcp = {
    ...profile.mcp,
    fx: {
      type: "local",
      command: [process.execPath, script],
      environment: { FIXTURE_LOG: replyLog, ...env },
      codemode: false,
      protocol: "legacy",
    },
  };
  writeFileSync(profilePath, JSON.stringify(profile));
}

export function callOpenCodeElicitation(
  params: unknown,
  options: { finishWhen?: string } = {},
) {
  return `call permissiontool fx_elicit ${JSON.stringify({ params, ...options })}`;
}
