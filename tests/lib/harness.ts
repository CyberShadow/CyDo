import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { parseTestAgent, type AgentType } from "./agent";
import { withBackend, type TestBackend } from "./backend";

type AgentRestriction = [AgentType, ...AgentType[]];

type Options = {
  backendEnv?: Record<string, string>;
  allowUnknownAgentData?: boolean;
} & (
  | { only?: never; except?: never; because?: never }
  | { only: AgentRestriction; except?: never; because: string }
  | { only?: never; except: AgentRestriction; because: string }
);

type Body = (context: {
  client: HarnessClient;
  agentType: AgentType;
  backend: TestBackend;
}) => Promise<void>;

const tests: { title: string; options: Options; body: Body }[] = [];

export function harnessTest(title: string, options: Options, body: Body) {
  assert.ok(
    !tests.some((test) => test.title === title),
    `Duplicate test title: ${title}`,
  );
  for (const name of ["only", "except"] as const) {
    const restriction = options[name] as AgentType[] | undefined;
    if (!restriction) continue;
    if (restriction.length === 0)
      throw new Error(
        `Empty ${name} restriction in ${process.argv[1]} (${title})`,
      );
    if (typeof options.because !== "string" || options.because.trim() === "")
      throw new Error(
        `Missing because for ${name} restriction in ${process.argv[1]} (${title})`,
      );
  }
  tests.push({ title, options, body });
}

export async function runHarness(file: string) {
  const [stem, title] = process.argv.slice(2);
  if (stem === "--list") {
    console.log(
      JSON.stringify(
        tests.map(({ title, options }) => ({
          file,
          title,
          only: options.only,
          except: options.except,
          because: options.because,
          records: [],
        })),
      ),
    );
    return;
  }
  const matches = tests.filter(
    (test) =>
      file.split("/").at(-1) === `${stem}.test.ts` && test.title === title,
  );
  assert.equal(
    matches.length,
    1,
    `Expected one test for ${stem} / ${title}, found ${matches.length}`,
  );
  const { options, body } = matches[0]!;
  const agentType = parseTestAgent(process.env.CYDO_TEST_AGENT);
  assert.ok(
    (!options.only || options.only.includes(agentType)) &&
      !options.except?.includes(agentType),
    `${title} excludes agent ${agentType}`,
  );
  const client = await withBackend(
    options.backendEnv ?? {},
    async (backend) => {
      const client = new HarnessClient();
      try {
        await client.waitForTaskList();
        await body({ client, agentType, backend });
        await client.waitForHistory();
        client.assertHealthy();
        return client;
      } finally {
        client.close();
      }
    },
  );
  if (!options.allowUnknownAgentData) {
    const problems = client.unknownAgentData();
    assert.equal(
      problems.length,
      0,
      `Unknown agent data:\n${problems.join("\n---\n")}`,
    );
  }
}
