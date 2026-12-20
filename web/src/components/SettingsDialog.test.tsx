/** @vitest-environment jsdom */

import type { ComponentProps } from "preact";
import { useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { expect, it, onTestFinished, vi } from "vitest";
import { createDraftImageUploads } from "../draftImageUploads";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import {
  changeAgent,
  existingTaskSettings,
  settleAgent,
  observeAgent,
} from "../existingTaskSettings";
import { OverlayProvider } from "../overlay";
import { taskStateFromCreated } from "../taskFrames";
import { TaskStore } from "../taskStore";
import { taskCreatedMessage } from "../testFixtures/controlMessages";
import { warmHighlighting } from "../test-support/highlightWarmup";
import { actStep, actWaitFor, ownedRoots } from "../test-support/preactAct";
import { TaskStoreContext } from "../useTaskStore";
import { SettingsDialog } from "./SettingsDialog";
import { liveFileUrl } from "./file-preview/LiveFilePreview";
import { TaskRoutesContext } from "./TaskLink";

const roots = ownedRoots();
warmHighlighting("yaml");

type Props = ComponentProps<typeof SettingsDialog>;

function openSettings({
  enabled = true,
  target,
  agentChoice,
  knownAgents = ["agent"],
}: {
  enabled?: boolean;
  target?: "started" | "draft";
  agentChoice?: string;
  knownAgents?: string[];
} = {}) {
  const root = roots.create();
  const fetchFile = vi.fn<typeof fetch>();
  const originalFetch = globalThis.fetch;
  globalThis.fetch = fetchFile;
  onTestFinished(() => {
    globalThis.fetch = originalFetch;
  });

  const store = new TaskStore();
  if (target) {
    const task = {
      ...taskStateFromCreated(
        taskCreatedMessage({ tid: 42, workspace: "cydo-config" }),
      ),
      agentName: "agent",
      entryPoint: "configure",
      firstSubmissionAccepted: target === "started",
    };
    store.publish([[task.uuid, task]], "always");
  }

  const createSettingsDraft = vi.fn();
  const onExistingAgentChange = vi.fn(() => "retarget");
  const onAgentChoice = vi.fn();
  const retargetAttempt: Props["retargetAttempt"] = { current: null };
  const onClose = vi.fn();
  const onNavigateToTask = vi.fn();
  const send = vi.fn(() => false);
  const draftImageUploads = createDraftImageUploads(vi.fn());
  const drafts = new Map<string, string>();
  const ordinaryDraftStore = createOrdinaryDraftStore(
    (uuid) => drafts.get(uuid),
    (uuid, text) => {
      drafts.set(uuid, text);
      ordinaryDraftStore.publish(uuid, false);
    },
  );
  const manager: Props["manager"] = {
    settingsEntryPoint: {
      name: "configure",
      task_type: "configure",
      default_agent: "agent",
      allowed_agents: knownAgents,
      description: "",
      model_class: "",
      read_only: false,
    },
    tasksLoaded: true,
    createSettingsDraft,
    settingsCreatePending: false,
    settingsCreateError: null,
    clearSettingsCreateError: vi.fn(),
    onExistingAgentChange,
    taskSettings: new Map(),
    send,
    saveDraft: vi.fn(),
    ordinaryDraftStore,
    heicConversion: { available: false },
    getHeicConversion: () => ({ available: false }),
  };
  const config = {
    enabled,
    config_path: "/config/config.yaml",
    workspace: "cydo-config",
    project_path: "/config",
    files: ["config.yaml", "task-types.yaml"],
  };
  const notices: Props["notices"] = {
    config: {
      level: "warning",
      description: "Check config syntax",
      impact: "",
    },
    "task-types": {
      level: "warning",
      description: "Check task types",
      impact: "",
    },
  };

  function Dialog({ open }: { open: boolean }) {
    const [fileChoice, setFileChoice] = useState<string>();
    return (
      <OverlayProvider>
        <TaskStoreContext.Provider value={store}>
          <TaskRoutesContext.Provider
            value={{
              getTaskHref: (tid) => `/task/${tid}`,
              taskTypes: [],
              taskTypesFor: () => [],
            }}
          >
            {open && (
              <SettingsDialog
                config={config}
                agentChoice={agentChoice}
                retargetAttempt={retargetAttempt}
                onAgentChoice={onAgentChoice}
                fileChoice={fileChoice}
                onFileChoice={setFileChoice}
                onClose={onClose}
                onNavigateToTask={onNavigateToTask}
                draftImageUploads={draftImageUploads}
                agents={[]}
                notices={notices}
                manager={manager}
              />
            )}
          </TaskRoutesContext.Provider>
        </TaskStoreContext.Provider>
      </OverlayProvider>
    );
  }

  return {
    root,
    fetchFile,
    createSettingsDraft,
    onExistingAgentChange,
    onAgentChoice,
    manager,
    onClose,
    onNavigateToTask,
    send,
    setAgent: (agentName: string) => {
      const task = store.getByTid(42)!;
      store.publish([[task.uuid, { ...task, agentName }]], "always");
    },
    render: (open = true) => {
      roots.render(<Dialog open={open} />, root);
    },
  };
}

it("shows only the setup instructions when agentic configuration is disabled", () => {
  const settings = openSettings({ enabled: false });
  settings.render();
  expect(settings.root.textContent).toContain("ui.agentic_config: true");
  expect(settings.root.textContent).toContain("/config/config.yaml");
  expect(settings.root.textContent).toContain("cydo init");
  expect(
    Array.from(
      settings.root.querySelectorAll("button"),
      (button) => button.getAttribute("aria-label") ?? button.textContent,
    ),
  ).toEqual(["Close"]);
  expect(settings.fetchFile).not.toHaveBeenCalled();
  expect(settings.createSettingsDraft).not.toHaveBeenCalled();
});

it("keeps the dialog open with the draft when the composer declines to send", async () => {
  const settings = openSettings({ target: "draft" });
  settings.fetchFile.mockImplementation(() => new Promise(() => {}));
  settings.render();
  const input = settings.root.querySelector("textarea")!;
  await act(() => {
    input.value = "Keep this request";
    input.dispatchEvent(new Event("input", { bubbles: true }));
  });
  await act(() => {
    settings.root.querySelector<HTMLButtonElement>(".btn-send")!.click();
  });
  expect(settings.send).toHaveBeenCalledTimes(1);
  expect(input.value).toBe("Keep this request");
  expect(settings.onClose).not.toHaveBeenCalled();
  expect(settings.onNavigateToTask).not.toHaveBeenCalled();
});

it("requests a draft and waits to read until a target is available", () => {
  const settings = openSettings();
  settings.render();
  expect(settings.root.querySelector('[role="status"]')?.textContent).toBe(
    "Preparing…",
  );
  expect(
    Array.from(
      settings.root.querySelectorAll(".tabs button"),
      (button) => button.textContent,
    ),
  ).toEqual(["config.yaml", "task-types.yaml"]);
  expect(settings.createSettingsDraft).toHaveBeenCalledExactlyOnceWith("agent");
  expect(settings.onAgentChoice).not.toHaveBeenCalled();
  expect(settings.fetchFile).not.toHaveBeenCalled();
});

it("explains when the loaded catalog does not offer configure", () => {
  const settings = openSettings();
  settings.manager.settingsEntryPoint = undefined;
  settings.render();
  expect(settings.root.textContent).toContain("Preparing…");

  settings.manager.settingsEntryPoint = null;
  settings.render();
  expect(settings.root.textContent).toContain(
    "The configure entry point is unavailable for the CyDo configuration workspace.",
  );
  expect(settings.root.textContent).not.toContain("Preparing…");
  expect(settings.createSettingsDraft).not.toHaveBeenCalled();
  expect(settings.fetchFile).not.toHaveBeenCalled();
});

it("highlights the selected file and replaces its notice when switching to a missing file", async () => {
  const settings = openSettings({ target: "started" });
  settings.fetchFile
    .mockResolvedValueOnce(new Response("default_agent: agent\n"))
    .mockResolvedValueOnce(
      new Response("File does not exist", { status: 404 }),
    );
  settings.render();

  await actWaitFor("highlighted config", () => {
    const code = settings.root.querySelector("pre code");
    expect(code?.textContent).toBe("default_agent: agent\n");
    expect(code?.querySelector("span")).toBeTruthy();
  });
  expect(settings.root.textContent).toContain("Check config syntax");
  expect(settings.root.textContent).not.toContain("Check task types");

  const tab = Array.from(settings.root.querySelectorAll("button")).find(
    (button) => button.textContent === "task-types.yaml",
  )!;
  await act(() => {
    tab.click();
  });
  await actStep();
  expect(settings.root.textContent).toContain("Not created yet");
  expect(settings.root.textContent).toContain("Check task types");
  expect(settings.root.textContent).not.toContain("Check config syntax");
  expect(settings.root.querySelector("pre")).toBeNull();
  expect(
    settings.fetchFile.mock.calls.map(([url]) => {
      const request = new URL(
        url instanceof Request ? url.url : url,
        "http://localhost",
      );
      return [
        request.searchParams.get("tid"),
        request.searchParams.get("path"),
      ];
    }),
  ).toEqual([
    ["42", "/config/config.yaml"],
    ["42", "/config/task-types.yaml"],
  ]);
});

it.each(["started", "draft"] as const)(
  "reads configuration through the existing %s task",
  (target) => {
    const settings = openSettings({ target });
    settings.fetchFile.mockImplementation(() => new Promise(() => {}));
    settings.render();
    expect(settings.fetchFile).toHaveBeenCalledExactlyOnceWith(
      liveFileUrl(42, "/config/config.yaml"),
      expect.objectContaining({ cache: "no-store" }),
    );
    expect(settings.createSettingsDraft).not.toHaveBeenCalled();
  },
);

it("shows a refused agent change without writing it again", () => {
  const settings = openSettings({
    target: "draft",
    agentChoice: "alias",
    knownAgents: ["agent", "alias"],
  });
  const edited = changeAgent(
    existingTaskSettings({}, "agent", "configure"),
    "alias",
    "retarget",
  ).state;
  settings.render();
  expect(settings.onExistingAgentChange).toHaveBeenCalledExactlyOnceWith(
    42,
    "alias",
  );

  settings.manager.taskSettings = new Map([[42, { edit: edited }]]);
  settings.render();
  const message = "The selected agent rejects the task's prompt override";
  settings.manager.taskSettings = new Map([
    [42, { edit: settleAgent(edited, "retarget", message) }],
  ]);
  settings.render();
  expect(settings.onExistingAgentChange).toHaveBeenCalledTimes(1);
  expect(settings.root.querySelector(".task-settings-error")?.textContent).toBe(
    message,
  );
});

it("uses the current default if a reload removes the saved agent choice", () => {
  const settings = openSettings({
    agentChoice: "alias",
    knownAgents: ["agent", "alias"],
  });
  settings.render();
  expect(settings.createSettingsDraft).toHaveBeenCalledExactlyOnceWith("alias");

  settings.manager.settingsCreateError = {
    agent: "alias",
    message: "Old agent refused",
  };
  settings.manager.settingsEntryPoint = {
    ...settings.manager.settingsEntryPoint!,
    default_agent: "replacement",
    allowed_agents: ["replacement"],
  };
  settings.render();
  expect(settings.createSettingsDraft.mock.calls).toEqual([
    ["alias"],
    ["replacement"],
  ]);
  expect(settings.onAgentChoice).not.toHaveBeenCalled();
});

it("retargets again after a successful change and a later external mismatch", () => {
  const settings = openSettings({
    target: "draft",
    agentChoice: "alias",
    knownAgents: ["agent", "alias"],
  });
  settings.fetchFile.mockImplementation(() => new Promise(() => {}));
  settings.render();
  expect(settings.onExistingAgentChange).toHaveBeenCalledExactlyOnceWith(
    42,
    "alias",
  );

  const initial = existingTaskSettings({}, "agent", "configure");
  const pending = changeAgent(initial, "alias", "retarget").state;
  settings.manager.taskSettings = new Map([[42, { edit: pending }]]);
  settings.render(false);
  const successful = settleAgent(observeAgent(pending, "alias"), "retarget");
  settings.manager.taskSettings = new Map([[42, { edit: successful }]]);
  settings.setAgent("alias");
  settings.manager.taskSettings = new Map([
    [42, { edit: observeAgent(successful, "agent") }],
  ]);
  settings.setAgent("agent");
  settings.render();
  expect(settings.onExistingAgentChange.mock.calls).toEqual([
    [42, "alias"],
    [42, "alias"],
  ]);

  settings.manager.taskSettings = new Map([[42, { edit: successful }]]);
  settings.setAgent("alias");
  settings.render();
  expect(settings.fetchFile).toHaveBeenCalledExactlyOnceWith(
    liveFileUrl(42, "/config/config.yaml"),
    expect.objectContaining({ cache: "no-store" }),
  );
  expect(settings.onExistingAgentChange).toHaveBeenCalledTimes(2);
});

it("retargets after reconnect drops the pending edit for the saved agent choice", () => {
  const settings = openSettings({
    target: "draft",
    agentChoice: "alias",
    knownAgents: ["agent", "alias"],
  });
  settings.render();
  const pending = changeAgent(
    existingTaskSettings({}, "agent", "configure"),
    "alias",
    "retarget",
  ).state;
  settings.manager.taskSettings = new Map([[42, { edit: pending }]]);
  settings.render();
  expect(settings.onExistingAgentChange).toHaveBeenCalledTimes(1);

  settings.render(false);
  settings.manager.taskSettings = new Map();
  settings.render();
  expect(settings.onExistingAgentChange.mock.calls).toEqual([
    [42, "alias"],
    [42, "alias"],
  ]);
});
