import { join } from "node:path";
import { harnessTest } from "../lib/harness";
import { queryLiveBackendDb } from "../lib/history";

const mockModels: Readonly<Record<string, string>> = {
  claude: "claude-opus-5-5",
  codex: "gpt-5.6-sol",
  agy: "gemini-4-neon",
};

// Only these record tokens.
harnessTest(
  "record live model token usage",
  {
    only: ["claude", "codex", "agy"],
    because: "Only these record tokens",
  },
  async ({ agentType, backend, client }) => {
    const tid = await client.createTask(agentType, 'Please reply with "OK"');
    await client.waitFor("first turn result", () =>
      client.tasks
        .get(tid)
        ?.messages.some((message) => message.type === "result")
    );
    const db = join(backend.workDir, "data/cydo/cydo.db");
    await client.waitFor("positive output token usage for the live model", () =>
      queryLiveBackendDb<{ account: string; model: string }>(
        db,
        "SELECT account, model FROM token_usage_buckets WHERE origin = 0 AND output > 0"
      ).some(
        (row) => row.account === agentType && row.model === mockModels[agentType]
      )
    );
  }
);
