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
import { HighlightGateContext } from "../highlight";
import { OverlayProvider } from "../overlay";
import { taskStateFromCreated } from "../taskFrames";
import { TaskStore } from "../taskStore";
import {
  agentInfoEntry,
  taskCreatedMessage,
} from "../testFixtures/controlMessages";
import { heldResponse } from "../test-support/heldResponse";
import { warmHighlighting } from "../test-support/highlightWarmup";
import { actStep, actWaitFor, ownedRoots } from "../test-support/preactAct";
import { TaskStoreContext } from "../useTaskStore";
import { SettingsDialog } from "./SettingsDialog";
import { liveFileUrl } from "./file-preview/LiveFilePreview";
import { TaskRoutesContext } from "./TaskLink";

const roots = ownedRoots();
warmHighlighting("yaml");

type Props = ComponentProps<typeof SettingsDialog>;

const configText = "default_agent: agent\n";
const configTag = `"sha256-${"a".repeat(64)}"`;
const saveConfirmation =
  "Saved. CyDo reloads it automatically; problems appear here.";
const fileNotices = {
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
} satisfies Props["notices"];

function configResponse() {
  return new Response(configText, { headers: { ETag: configTag } });
}

function openSettings({
  enabled = true,
  target,
  agentChoice,
  knownAgents = ["agent"],
  alternateTarget = false,
  highlight = true,
  notices = {},
}: {
  enabled?: boolean;
  target?: "started" | "draft";
  agentChoice?: string;
  knownAgents?: string[];
  alternateTarget?: boolean;
  highlight?: boolean;
  notices?: Props["notices"];
} = {}) {
  const root = roots.create();
  const fetchFile = vi.fn<typeof fetch>();
  const originalFetch = globalThis.fetch;
  globalThis.fetch = fetchFile;
  onTestFinished(() => {
    globalThis.fetch = originalFetch;
  });

  const store = new TaskStore();
  function publishTask(tid: number, agentName: string, started: boolean) {
    const task = {
      ...taskStateFromCreated(
        taskCreatedMessage({ tid, workspace: "cydo-config" }),
      ),
      agentName,
      entryPoint: "configure",
      firstSubmissionAccepted: started,
    };
    store.publish([[task.uuid, task]], "always");
  }
  if (target) publishTask(42, "agent", target === "started");
  if (alternateTarget) publishTask(43, "alias", true);
  const agents = knownAgents.map((name) =>
    agentInfoEntry({ name, driver: "codex", availability: "available" }),
  );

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
  function Dialog({ open }: { open: boolean }) {
    const [fileChoice, setFileChoice] = useState<string>();
    const [edit, setEdit] = useState<Props["fileEdit"]>();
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
              <HighlightGateContext.Provider value={highlight}>
                <SettingsDialog
                  config={config}
                  agentChoice={agentChoice}
                  retargetAttempt={retargetAttempt}
                  onAgentChoice={onAgentChoice}
                  fileChoice={fileChoice}
                  onFileChoice={setFileChoice}
                  fileEdit={edit}
                  onEdit={setEdit}
                  onClose={onClose}
                  onNavigateToTask={onNavigateToTask}
                  draftImageUploads={draftImageUploads}
                  agents={agents}
                  notices={notices}
                  manager={manager}
                />
              </HighlightGateContext.Provider>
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
  const settings = openSettings({ target: "started", notices: fileNotices });
  settings.fetchFile
    .mockResolvedValueOnce(configResponse())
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

it("reports the status when the configuration read fails without a body", async () => {
  const settings = openSettings({ target: "draft", highlight: false });
  settings.fetchFile.mockResolvedValue(new Response(null, { status: 401 }));
  settings.render();

  await actWaitFor("read error", () => {
    expect(settings.root.textContent).toContain(
      "Settings request failed (HTTP 401).",
    );
  });
  expect(settings.root.querySelector("pre")).toBeNull();
  expect(settings.root.querySelector(".edit-btn")).toBeNull();
});

it.each([
  {
    status: 412,
    body: "The file changed since you opened it",
    message: "The file changed since you opened it",
  },
  { status: 401, body: null, message: "Settings request failed (HTTP 401)." },
])("keeps edits on HTTP $status", async ({ status, body, message }) => {
  const settings = openSettings({ target: "draft", highlight: false });
  settings.fetchFile
    .mockResolvedValueOnce(configResponse())
    .mockResolvedValueOnce(new Response(body, { status }))
    .mockResolvedValueOnce(configResponse());
  settings.render();

  const { root } = settings;
  const viewer = () => root.querySelector("pre");
  const editor = () =>
    root.querySelector<HTMLTextAreaElement>(
      'textarea[aria-label="Edit config.yaml"]',
    );
  const composer = () => root.querySelector("textarea.input-textarea");
  const edit = () =>
    root.querySelector<HTMLButtonElement>(
      'button[aria-label="Edit configuration file"]',
    );
  const button = (label: string) =>
    [...root.querySelectorAll("button")].find(
      (candidate) => candidate.textContent === label,
    );

  await actWaitFor("configuration viewer", () => {
    expect(viewer()?.textContent).toBe(configText);
  });
  expect(composer()).not.toBeNull();
  await act(() => {
    edit()!.click();
  });

  expect(viewer()).toBeNull();
  expect(editor()?.value).toBe(configText);
  expect(composer()).toBeNull();
  expect(button("Cancel")).toBeTruthy();
  expect(button("Save")).toBeTruthy();

  const changedText = "default_agent: changed\n";
  await act(() => {
    editor()!.value = changedText;
    editor()!.dispatchEvent(new Event("input", { bubbles: true }));
  });
  await act(() => {
    button("Save")!.click();
  });
  await actWaitFor("save error", () => {
    expect(root.querySelector('[role="alert"]')?.textContent).toBe(message);
  });
  const [readUrl] = settings.fetchFile.mock.calls[0]!;
  const [writeUrl, writeOptions] = settings.fetchFile.mock.calls[1]!;
  expect(writeUrl).toBe(readUrl);
  expect(writeOptions?.method).toBe("PUT");
  expect(new Headers(writeOptions?.headers).get("If-Match")).toBe(configTag);
  expect(writeOptions?.body).toBe(changedText);
  expect(editor()?.value).toBe(changedText);

  await act(() => {
    button("Cancel")!.click();
  });
  await actWaitFor("restored configuration viewer", () => {
    expect(viewer()?.textContent).toBe(configText);
  });
  expect(editor()).toBeNull();
  expect(composer()).not.toBeNull();
  expect(root.textContent).not.toContain(message);
});

it("reports a completed save after remounting and selecting a different task", async () => {
  const settings = openSettings({
    target: "started",
    knownAgents: ["agent", "alias"],
    alternateTarget: true,
    highlight: false,
  });
  const heldSave = heldResponse(new Response(null, { status: 204 }));
  settings.fetchFile
    .mockResolvedValueOnce(configResponse())
    .mockReturnValueOnce(heldSave.pending)
    .mockResolvedValue(configResponse());
  settings.render();

  const { root } = settings;
  const edit = () => root.querySelector<HTMLButtonElement>(".edit-btn");
  const save = () =>
    [...root.querySelectorAll("button")].find(
      (button) => button.textContent === "Save",
    );
  await actWaitFor("configuration viewer", () => {
    expect(edit()).not.toBeNull();
  });
  await act(() => {
    edit()!.click();
  });
  await act(() => {
    save()!.click();
  });
  expect(save()?.disabled).toBe(true);
  settings.render(false);
  settings.manager.settingsEntryPoint = {
    ...settings.manager.settingsEntryPoint!,
    default_agent: "alias",
  };
  settings.render();
  expect(save()?.disabled).toBe(true);

  await heldSave.deliver();
  await actWaitFor("post-save confirmation", () => {
    expect(root.textContent).toContain(saveConfirmation);
    const saved = root.querySelector(
      '[data-testid="settings-saved-task-link"]',
    );
    expect(saved?.getAttribute("href")).toBe("/task/42");
    expect(saved?.parentElement?.textContent).toContain("config.yaml");
    expect(settings.fetchFile).toHaveBeenLastCalledWith(
      liveFileUrl(43, "/config/config.yaml"),
      expect.objectContaining({ cache: "no-store" }),
    );
    expect(root.querySelector("pre")?.textContent).toBe(configText);
  });
});

it.each(["config", "task-types"] as const)(
  "uses the saved file's notice to decide whether to confirm a save with a %s notice",
  async (noticeKey) => {
    const notice = fileNotices[noticeKey];
    const { root, fetchFile, render } = openSettings({
      target: "started",
      highlight: false,
      notices: { [noticeKey]: notice },
    });
    const heldSave = heldResponse(new Response(null, { status: 204 }));
    const configuration = heldResponse(configResponse());
    const reread = heldResponse(configResponse());
    const taskTypes = heldResponse(configResponse());
    fetchFile
      .mockReturnValueOnce(configuration.pending)
      .mockReturnValueOnce(heldSave.pending)
      .mockReturnValueOnce(reread.pending)
      .mockReturnValueOnce(taskTypes.pending);
    const edit = () => root.querySelector<HTMLButtonElement>(".edit-btn");
    const button = (label: string) =>
      [...root.querySelectorAll("button")].find(
        (candidate) => candidate.textContent === label,
      );
    const expectConfirmation = () => {
      if (noticeKey === "config") {
        expect(root.textContent).not.toContain(saveConfirmation);
      } else {
        expect(root.textContent).toContain(saveConfirmation);
      }
    };

    render();
    await configuration.deliver();
    await actWaitFor("configuration viewer", () => {
      expect(edit()).not.toBeNull();
    });
    await act(() => {
      edit()!.click();
    });
    await act(() => {
      button("Save")!.click();
    });
    expect(button("Save")?.disabled).toBe(true);

    await heldSave.deliver();
    await reread.deliver();
    await actWaitFor("configuration viewer after saving", () => {
      expect(edit()).not.toBeNull();
    });
    expectConfirmation();

    await actStep(() => {
      button("task-types.yaml")!.click();
    });
    await taskTypes.deliver();
    expect(fetchFile).toHaveBeenLastCalledWith(
      liveFileUrl(42, "/config/task-types.yaml"),
      expect.objectContaining({ cache: "no-store" }),
    );
    expectConfirmation();
  },
);

it("saves to the task where the edit began after the default agent changes", async () => {
  const settings = openSettings({
    target: "draft",
    knownAgents: ["agent", "alias"],
    alternateTarget: true,
    highlight: false,
  });
  const heldSave = heldResponse(new Response(null, { status: 204 }));
  settings.fetchFile
    .mockResolvedValueOnce(configResponse())
    .mockReturnValueOnce(heldSave.pending)
    .mockResolvedValue(configResponse());
  settings.render();

  const { root } = settings;
  const edit = () => root.querySelector<HTMLButtonElement>(".edit-btn");
  await actWaitFor("configuration viewer", () => {
    expect(edit()).not.toBeNull();
  });
  await act(() => {
    edit()!.click();
  });
  settings.manager.settingsEntryPoint = {
    ...settings.manager.settingsEntryPoint!,
    default_agent: "alias",
    allowed_agents: ["alias"],
  };
  settings.render();

  expect(root.querySelector("label[for='settings-agent']")).toBeNull();
  expect(root.querySelector("#settings-agent")).toBeNull();
  expect(root.querySelector("textarea.input-textarea")).toBeNull();
  expect(root.textContent).not.toContain("Ask an agent");
  expect(settings.fetchFile).toHaveBeenCalledTimes(1);
  const save = [...root.querySelectorAll("button")].find(
    (button) => button.textContent === "Save",
  )!;
  await act(() => {
    save.click();
  });
  expect(settings.fetchFile).toHaveBeenNthCalledWith(
    2,
    liveFileUrl(42, "/config/config.yaml"),
    expect.objectContaining({ method: "PUT" }),
  );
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
