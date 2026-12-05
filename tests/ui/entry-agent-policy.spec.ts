import {
  entryAgentPolicyAlternate,
  entryAgentPolicyConfig,
} from "../lib/config";
import {
  assistantText,
  endSession,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskDetailsToggle,
  test,
} from "./fixtures";

test.use({
  cydoConfig: async ({ agentType }, use) => {
    await use(entryAgentPolicyConfig(agentType));
  },
});

test("new task shows the entry type default and disables a single allowed choice", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const picker = page.locator(".agent-picker:visible");
  await expect(picker).toHaveValue(entryAgentPolicyAlternate);
  await expect(picker).toBeEnabled();

  await page
    .locator(".task-type-row")
    .filter({ has: page.getByText("blank", { exact: true }) })
    .click();
  await expect(picker).toHaveValue(agentType);
  await expect(picker.locator("option")).toHaveCount(1);
  await expect(picker).toBeDisabled();
});

test("stopped task editor filters the configured same-driver agents", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await expect(
    page.locator(
      `.agent-picker:visible option[value="${entryAgentPolicyAlternate}"]`,
    ),
  ).toHaveCount(1);
  await page
    .locator(".task-type-row")
    .filter({ has: page.getByText("blank", { exact: true }) })
    .click();
  await sendMessage(page, 'Please reply with "agent-policy-ready"');
  await expect(assistantText(page, "agent-policy-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await endSession(page);
  await taskDetailsToggle(page).click();

  const picker = page
    .getByRole("group", { name: "Task settings" })
    .getByRole("combobox", { name: "Agent" });
  await expect(picker).toHaveValue(agentType);
  await expect(picker.locator("option")).toHaveCount(1);
  await expect(picker).toBeDisabled();
});
