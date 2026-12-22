import { taskBarInputs } from "../taskBarSlots";
import { applyTaskDetails, taskStateFromCatalogRow } from "../taskFrames";
import { draftBannerMetadata } from "../taskProjections";
import { agentInfoEntry } from "../testFixtures/controlMessages";
import { OverlayProvider } from "../overlay";
/**
 * @vitest-environment jsdom
 * @vitest-environment-options { "pretendToBeVisual": true }
 */
import type { ConnectionStatus } from "../connection";
import type { AgentInfoEntry } from "../protocol";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { actStep, ownedRoots } from "../test-support/preactAct";
import { taskBarFixture } from "../testFixtures/taskBar";
import { withTaskLinks } from "../test-support/taskLinks";
import { waitFor } from "../test-support/waitFor";
import { act } from "preact/test-utils";
import type {
  DraftView,
  DraftViewSnapshot,
  UnresolvedDraftView,
} from "../useSessionManager";

vi.hoisted(() => {
  vi.stubGlobal("CSS", {
    supports: () => false,
    escape: (value: string) => value,
  });
  vi.stubGlobal("matchMedia", () => ({
    matches: false,
    addEventListener: () => {},
    removeEventListener: () => {},
  }));
});

import {
  createControlledImageStore,
  retireControlledImage,
} from "../controlledImageStore";
import { DraftSessionView } from "./SessionView";

const promptDefaults = {
  model_class: "general",
  model: "general",
  effort: "",
  supports_effort: true,
  read_only: false,
  allow_native_subagents: false,
  status_file: false,
  native_subagents_permitted: false,
  unsandboxed_command_execution: "ask",
  isolate_filesystem: true,
  isolate_processes: true,
  isolate_environment: true,
  allow_privileged_overrides: true,
  prompt_template: "Default prompt",
  system_prompt_template: null,
};

const entryPoints = [
  {
    name: "implement",
    task_type: "implement",
    default_agent: "codex",
    allowed_agents: ["codex", "claude"],
    description: "Implement a change",
    settings_defaults: { codex: promptDefaults },
    model_class: "general",
    read_only: false,
  },
  {
    name: "test",
    task_type: "test",
    default_agent: "codex",
    allowed_agents: ["codex", "claude"],
    description: "Test a change",
    model_class: "general",
    read_only: false,
  },
];

const agents = [
  agentInfoEntry({
    name: "codex",
    driver: "codex",
    supports_steering: true,
    availability: "available" as const,
  }),
  agentInfoEntry({
    name: "codex-alternate",
    driver: "codex",
    supports_steering: true,
    availability: "available" as const,
  }),
  agentInfoEntry({
    name: "claude",
    driver: "claude",
    supports_steering: true,
    availability: "available" as const,
  }),
];

function pasteImage(textarea: HTMLTextAreaElement) {
  const file = new File(["image"], "image.png", { type: "image/png" });
  const event = new Event("paste", { bubbles: true }) as ClipboardEvent;
  Object.defineProperty(event, "clipboardData", {
    value: {
      items: [
        {
          kind: "file",
          type: "image/png",
          getAsFile: () => file,
        },
      ],
    },
    enumerable: true,
  });
  textarea.dispatchEvent(event);
  return event;
}

function dropImage(inputBox: HTMLElement) {
  const file = new File(["image"], "image.png", { type: "image/png" });
  const event = new Event("drop", { bubbles: true }) as DragEvent;
  Object.defineProperty(event, "dataTransfer", {
    value: { files: [file] },
    enumerable: true,
  });
  inputBox.dispatchEvent(event);
  return event;
}

function mockImageReader() {
  const readers: FileReader[] = [];
  const readAsDataURL = vi
    .spyOn(FileReader.prototype, "readAsDataURL")
    .mockImplementation(function (this: FileReader) {
      readers.push(this);
    });

  return {
    get pending() {
      return readers.length;
    },
    complete() {
      for (const reader of readers.splice(0)) {
        reader.onload?.({
          target: { result: "data:image/png;base64,aW1hZ2U=" },
        } as ProgressEvent<FileReader>);
      }
    },
    restore() {
      readAsDataURL.mockRestore();
    },
  };
}

describe("DraftSessionView draft availability", () => {
  const roots = ownedRoots();
  let container: HTMLDivElement;

  const mount = (
    draftView: DraftView,
    imageStore?: ReturnType<typeof createControlledImageStore>,
    connection: {
      connectionStatus: ConnectionStatus;
      tasksLoading: boolean;
    } = {
      connectionStatus: "connected",
      tasksLoading: false,
    },
    createdByTid?: number,
    actions?: Pick<
      Parameters<typeof DraftSessionView>[0],
      | "onSetArchived"
      | "bar"
      | "killScope"
      | "onKill"
      | "taskError"
      | "draftReturn"
    >,
    taskDriver?: "codex",
    savedTypeAllowedAgents?: readonly string[],
    retained?: string,
    firstSubmissionAccepted = false,
    savedAgentName = retained,
    catalog: readonly AgentInfoEntry[] = agents,
  ) => {
    roots.render(
      withTaskLinks(
        <OverlayProvider>
          <DraftSessionView
            heicConversion={{ available: false }}
            getHeicConversion={() => ({ available: false })}
            key={draftView.viewKey}
            draftView={draftView}
            taskDriver={taskDriver}
            savedTypeAllowedAgents={savedTypeAllowedAgents}
            savedTask={{
              status: draftView.usesStoppedSelection ? "failed" : "pending",
              alive: false,
              agentBound: false,
              firstSubmissionAccepted,
            }}
            savedAgentName={savedAgentName}
            savedTypeRetainedAgents={retained ? [retained] : undefined}
            imageStore={imageStore}
            createdByTid={createdByTid}
            {...actions}
            {...connection}
            entryPoints={entryPoints}
            agents={catalog}
            theme="dark"
            onToggleTheme={() => {}}
            onToggleSidebar={() => {}}
          />
        </OverlayProvider>,
      ),
      container,
    );
  };

  const controls = () => ({
    taskTypePicker:
      container.querySelector<HTMLDivElement>(".task-type-picker")!,
    taskTypeButtons: Array.from(
      container.querySelectorAll<HTMLButtonElement>(".task-type-row"),
    ),
    agentPicker: container.querySelector<HTMLSelectElement>(".agent-picker"),
    textarea: container.querySelector<HTMLTextAreaElement>("textarea")!,
    send: container.querySelector<HTMLButtonElement>(".btn-send")!,
  });

  const expectFullyDisabledControls = () => {
    const { taskTypePicker, taskTypeButtons, agentPicker, textarea, send } =
      controls();

    expect(taskTypePicker.tabIndex).toBe(-1);
    expect(taskTypeButtons).toHaveLength(2);
    for (const button of taskTypeButtons) expect(button.disabled).toBe(true);
    expect(agentPicker).toMatchObject({ disabled: true });
    expect(textarea.disabled).toBe(true);
    expect(send.disabled).toBe(true);
  };

  beforeEach(() => {
    container = roots.create();
  });

  it.each([
    ["connecting", true, "connecting"],
    ["disconnected", true, "disconnected"],
    ["connected", true, "loading"],
    ["connected", false, "connected"],
  ] as const)(
    "waits for the entry point before showing an agent on a %s/%s draft",
    (connectionStatus, tasksLoading, status) => {
      mount(
        {
          kind: "unresolved",
          viewKey: "composition:loading",
          workspace: "workspace",
          projectName: "project",
          projectPath: "/project",
          remoteTid: null,
          text: "",
          entryPoint: "",
          agent: "",
          lifecycle: "idle",
          disabled: true,
          metadataReady: false,
          submitReady: false,
          composerResetToken: 0,
        },
        undefined,
        { connectionStatus, tasksLoading },
      );

      const bar = container.querySelector(".task-bar")!;
      const agent = bar.querySelector(".task-bar-agent");
      expect(bar.getAttribute("data-connection")).toBe(status);
      expect(agent).toBeNull();
      expect(bar.lastElementChild?.matches(".theme-toggle")).toBe(true);
    },
  );

  it.each([
    {
      scenario: "a reasonless return",
      taskError: undefined,
      draftReturn: {},
      heading: "Message returned to the composer",
      noticeText: "Message returned to the composer",
    },
    {
      scenario: "a reasonless return with a catalog launch failure",
      taskError: "The agent could not start",
      draftReturn: {},
      heading: "Agent startup failed",
      noticeText: "Agent startup failed The agent could not start",
    },
    {
      scenario: "a catalog launch failure alone",
      taskError: "The agent could not start",
      draftReturn: undefined,
      heading: "Agent startup failed",
      noticeText: "Agent startup failed The agent could not start",
    },
    {
      scenario: "an older catalog failure and a newer reasoned return",
      taskError: "The agent could not start",
      draftReturn: { reason: "Task is archived" },
      heading: "Message returned to the composer",
      noticeText: "Message returned to the composer Task is archived",
    },
  ])(
    "shows exactly one notice for $scenario",
    ({ taskError, draftReturn, heading, noticeText }) => {
      const returned: DraftViewSnapshot = {
        kind: "resolved",
        editorId: "task:5",
        viewKey: "task:5",
        workspace: "workspace",
        projectName: "project",
        projectPath: "/project",
        remoteTid: 5,
        text: "First prompt returned",
        title: "",
        overrides: {},
        settingsLocked: false,
        titleLocked: false,
        errors: [],
        serverSettings: {
          title: "",
          overrides: {},
          entryPoint: null,
          agent: null,
        },
        onTitleChange: vi.fn(),
        onOverridesChange: vi.fn(),
        requestPrompts: vi.fn(),
        entryPoint: "implement",
        agent: "codex",
        lifecycle: "present",
        disabled: false,
        metadataReady: true,
        submitReady: true,
        composerResetToken: 0,
        onTextChange: vi.fn(),
        onRemoveAttachment: vi.fn(),
        onEntryPointChange: vi.fn(),
        onAgentChange: vi.fn(),
        onSubmit: vi.fn(),
      };
      mount(returned, undefined, undefined, undefined, {
        draftReturn,
        taskError,
      });
      expect(controls().textarea.value).toBe("First prompt returned");
      const alerts = container.querySelectorAll('[role="alert"]');
      expect(alerts).toHaveLength(1);
      const notice = alerts[0]!;
      expect(notice.matches(".notice-bar")).toBe(true);
      expect(notice.querySelector("strong")?.textContent).toBe(heading);
      expect(notice.textContent).toBe(noticeText);
      expect(container.querySelector(".task-settings-error")).toBeNull();
    },
  );

  it("discards a pending image read from the retired editor after clear", async () => {
    const reader = mockImageReader();
    const store = createControlledImageStore();
    const editorId = "composition:discarded";
    const successor: DraftViewSnapshot = {
      kind: "resolved",
      editorId: "composition:successor",
      viewKey: "composition:successor",
      workspace: "workspace",
      projectName: "project",
      projectPath: "/project",
      remoteTid: null,
      text: "",
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      entryPoint: "implement",
      agent: "codex",
      lifecycle: "idle",
      disabled: false,
      metadataReady: true,
      submitReady: true,
      composerResetToken: 0,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange: vi.fn(),
      onAgentChange: vi.fn(),
      onSubmit: vi.fn(),
    };
    try {
      mount(
        { ...successor, editorId, viewKey: editorId, text: "discard" },
        store,
      );
      const pasteAndWaitForRead = async () => {
        await act(() => {
          pasteImage(controls().textarea);
        });
        await waitFor(() => {
          expect(reader.pending).toBe(1);
        });
      };
      await pasteAndWaitForRead();
      await actStep(() => {
        reader.complete();
      });
      const entry = store.entries.get(editorId)!;
      await waitFor(() => {
        expect(entry.images).toHaveLength(1);
      });
      await pasteAndWaitForRead();
      mount(successor, store);
      await actStep(() => {
        reader.complete();
      });
      await waitFor(() => {
        expect(entry.images).toHaveLength(2);
      });
      mount(
        { ...successor, editorId, viewKey: editorId, text: "discard" },
        store,
      );
      expect(container.querySelectorAll(".image-preview")).toHaveLength(2);
      await pasteAndWaitForRead();
      await act(() => {
        retireControlledImage(store, editorId);
      });
      mount(successor, store);
      // The retired read has no completion signal. Check for unexpected publication.
      await actStep(() => {
        reader.complete();
      });
      expect(store.entries.has(editorId)).toBe(false);
      expect(entry.images).toEqual([]);
      expect(store.entries.get(successor.editorId)?.images).toEqual([]);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
    } finally {
      reader.restore();
    }
  });

  it("rejects pasted attachments while route metadata is unresolved", async () => {
    const imageReader = mockImageReader();
    const draftView: UnresolvedDraftView = {
      kind: "unresolved",
      viewKey: "route:workspace\\0project",
      workspace: "workspace",
      projectName: "project",
      projectPath: "",
      remoteTid: null,
      text: "",
      entryPoint: "",
      agent: "",
      lifecycle: "idle",
      disabled: true,
      metadataReady: false,
      submitReady: false,
      composerResetToken: 0,
    };

    try {
      mount(draftView);

      expectFullyDisabledControls();
      await actStep(() => {
        pasteImage(controls().textarea);
      });
      // Disabled intake has no completion signal. Check that no read started.
      expect(imageReader.pending).toBe(0);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
    } finally {
      imageReader.restore();
    }
  });

  it.each(["", "agent"])(
    "keeps the composer enabled and locks the agent %j while metadata loads",
    async (agent) => {
      const onTextChange = vi.fn();
      const onEntryPointChange = vi.fn();
      const onAgentChange = vi.fn();
      const onSubmit = vi.fn();
      const draftView = {
        kind: "resolved",
        editorId: "composition:test" as const,
        viewKey: "composition:test",
        workspace: "workspace",
        projectName: "project",
        projectPath: "/project",
        remoteTid: null,
        text: "typing before metadata",
        title: "",
        overrides: {},
        settingsLocked: false,
        errors: [],
        serverSettings: {
          title: "",
          overrides: {},
          entryPoint: null,
          agent: null,
        },
        onTitleChange: vi.fn(),
        onOverridesChange: vi.fn(),
        requestPrompts: vi.fn(),
        entryPoint: "",
        agent,
        lifecycle: "idle",
        disabled: false,
        metadataReady: false,
        submitReady: false,
        composerResetToken: 0,
        onTextChange,
        onRemoveAttachment: vi.fn(),
        onEntryPointChange,
        onAgentChange,
        onSubmit,
      } satisfies DraftViewSnapshot;

      mount(draftView);

      const { taskTypePicker, taskTypeButtons, agentPicker, textarea, send } =
        controls();
      expect(taskTypePicker.tabIndex).toBe(-1);
      for (const button of taskTypeButtons) expect(button.disabled).toBe(true);
      expect(agentPicker).toMatchObject({ disabled: true, value: agent });
      expect(agentPicker?.options).toHaveLength(1);
      expect(textarea.disabled).toBe(false);
      expect(send.disabled).toBe(true);

      await actStep(() => {
        textarea.value = "updated before metadata";
        textarea.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(onTextChange).toHaveBeenCalledWith("updated before metadata");

      await act(() => {
        taskTypeButtons[1]!.click();
        send.click();
      });
      expect(onEntryPointChange).not.toHaveBeenCalled();
      expect(onAgentChange).not.toHaveBeenCalled();
      expect(onSubmit).not.toHaveBeenCalled();
    },
  );

  it("keeps the picker enabled and Submit disabled for an unlisted entry point", async () => {
    const onEntryPointChange = vi.fn();
    const onTextChange = vi.fn();
    const onSubmit = vi.fn();
    mount(
      {
        kind: "resolved",
        editorId: "task:95",
        viewKey: "task:95",
        workspace: "workspace",
        projectName: "project",
        projectPath: "/project",
        remoteTid: 95,
        text: "still editable",
        title: "",
        overrides: {},
        settingsLocked: false,
        errors: [],
        serverSettings: {
          title: "",
          overrides: {},
          entryPoint: null,
          agent: null,
        },
        onTitleChange: vi.fn(),
        onOverridesChange: vi.fn(),
        requestPrompts: vi.fn(),
        entryPoint: "unlisted",
        agent: "codex",
        lifecycle: "present",
        disabled: false,
        metadataReady: true,
        submitReady: false,
        composerResetToken: 0,
        onTextChange,
        onRemoveAttachment: vi.fn(),
        onEntryPointChange,
        onAgentChange: vi.fn(),
        onSubmit,
      },
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      ["codex", "claude"],
    );
    const { taskTypeButtons, agentPicker, textarea, send } = controls();
    expect(container.querySelector(".task-type-row.selected")).toBeNull();
    expect(taskTypeButtons.every((button) => !button.disabled)).toBe(true);
    expect(agentPicker?.disabled).toBe(false);
    expect(textarea.disabled).toBe(false);
    expect(send.disabled).toBe(true);
    await actStep(() => {
      textarea.value = "next edit";
      textarea.dispatchEvent(new Event("input", { bubbles: true }));
      textarea.blur();
      send.click();
      taskTypeButtons[0]!.click();
    });
    expect(onTextChange).toHaveBeenCalledExactlyOnceWith("next edit");
    expect(onEntryPointChange).toHaveBeenCalledExactlyOnceWith("implement");
    expect(onSubmit).not.toHaveBeenCalled();
  });

  const settingsDraft = (): DraftViewSnapshot => ({
    kind: "resolved",
    editorId: "task:71",
    viewKey: "task:71",
    workspace: "workspace",
    projectName: "project",
    projectPath: "/project",
    remoteTid: 71,
    text: "Task description",
    title: "",
    overrides: { prompt_template: "Edited prompt" },
    settingsLocked: false,
    titleLocked: false,
    errors: [],
    serverSettings: {
      entryPoint: "implement",
      agent: "codex",
      title: "",
      overrides: {},
    },
    requestPrompts: vi.fn(),
    entryPoint: "implement",
    agent: "codex",
    lifecycle: "present",
    disabled: false,
    metadataReady: true,
    submitReady: true,
    composerResetToken: 0,
    onTitleChange: vi.fn(),
    onOverridesChange: vi.fn(),
    onTextChange: vi.fn(),
    onRemoveAttachment: vi.fn(),
    onEntryPointChange: vi.fn(),
    onAgentChange: vi.fn(),
    onSubmit: vi.fn(),
  });

  const detailsToggle = () =>
    container.querySelector<HTMLButtonElement>(".task-bar-panel-toggle")!;
  const panel = () =>
    container.querySelector<HTMLElement>('section[aria-label="Task details"]');
  const form = () => panel()?.querySelector('[aria-label="Task settings"]');
  const toggleDetails = () =>
    act(() => {
      detailsToggle().click();
    });

  it("keeps draft Archive visible and disables it when archiving is unavailable", async () => {
    const archiveButton = () =>
      container.querySelector<HTMLButtonElement>(".btn-banner-archive");
    mount(settingsDraft(), undefined, undefined, undefined, {
      bar: taskBarFixture({ archiveRefusal: "Archiving is unavailable" }),
    });
    expect(archiveButton()).toMatchObject({
      disabled: true,
      title: "Archiving is unavailable",
    });

    const onSetArchived = vi.fn();
    mount(settingsDraft(), undefined, undefined, undefined, {
      bar: taskBarFixture(),
      onSetArchived,
    });
    expect(archiveButton()?.getAttribute("aria-label")).toBe("Archive");
    await act(() => {
      archiveButton()!.click();
    });
    expect(onSetArchived).toHaveBeenCalledOnce();
  });

  it("waits for details before offering Kill in the draft banner", () => {
    const view = { ...settingsDraft(), lifecycle: "present" } as const;
    const catalogTask = taskStateFromCatalogRow(
      {
        tid: view.remoteTid!,
        child_count: 0,
        status: "pending",
        canKill: true,
      },
      undefined,
      undefined,
      0,
    );
    const kill = () =>
      container.querySelector<HTMLButtonElement>(".btn-banner-stop");
    const onKill = vi.fn();

    mount(view, undefined, undefined, undefined, {
      ...draftBannerMetadata(catalogTask),
      bar: taskBarInputs(catalogTask),
      onKill,
    });
    expect(kill()).toBeNull();

    const detailedTask = applyTaskDetails(catalogTask, {
      killScope: "Kill draft process",
    });
    mount(view, undefined, undefined, undefined, {
      ...draftBannerMetadata(detailedTask),
      bar: taskBarInputs(detailedTask),
      onKill,
    });
    expect(kill()?.title).toBe("Kill draft process");
  });

  it("offers Kill in the bound draft and in the mobile header", async () => {
    vi.stubGlobal("matchMedia", (query: string) => ({
      matches: query === "(max-width: 768px)",
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
    }));
    const onKill = vi.fn();
    mount(settingsDraft(), undefined, undefined, undefined, {
      bar: taskBarFixture({ canKill: true }),
      killScope: "process",
      onKill,
      onSetArchived: vi.fn(),
    });
    expect(container.querySelector(".btn-banner-stop")).not.toBeNull();
    await toggleDetails();
    const mobileKill =
      panel()?.querySelector<HTMLButtonElement>(".btn-banner-stop");
    expect(mobileKill?.title).toBe("process");
    expect(
      mobileKill?.closest("header .task-panel-mobile-action"),
    ).toBeTruthy();
    expect(panel()?.querySelector(".btn-banner-archive")).toBeNull();
    await act(() => {
      mobileKill!.click();
    });
    expect(onKill).not.toHaveBeenCalled();
    const killTask = panel()!.querySelector<HTMLButtonElement>(
      '[role="menuitem"][aria-label="Kill task"]',
    )!;
    await act(() => {
      killTask.click();
    });
    expect(onKill).toHaveBeenCalledExactlyOnceWith("task");
  });

  it("places editable draft settings in the task bar panel", async () => {
    const view = { ...settingsDraft(), remoteTid: null };
    mount(view);
    expect(panel()).toBeNull();
    await toggleDetails();

    expect(
      container.querySelector(".welcome-prompt")?.textContent,
    ).not.toContain("Settings");
    expect(form()?.querySelector("select")?.disabled).toBe(false);
    expect(
      [...form()!.querySelectorAll("button")].some(
        (button) => button.textContent === "First message",
      ),
    ).toBe(true);
    const title = [...panel()!.querySelectorAll("label")].find(
      (label) => label.textContent.trim() === "Title",
    )!.control as HTMLInputElement;
    expect(title.disabled).toBe(false);
    await act(() => {
      title.value = "Preset title";
      title.dispatchEvent(new Event("input", { bubbles: true }));
    });
    expect(view.onTitleChange).toHaveBeenCalledWith("Preset title");
  });

  const mountPoolDraft = (pending = false) => {
    const view = settingsDraft();
    mount(
      {
        ...view,
        agent: "rotation",
        selectionLocked: pending,
        serverSettings: {
          ...view.serverSettings,
          agent: pending ? "codex" : "rotation",
        },
      },
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      ["rotation", "codex"],
      undefined,
      false,
      "rotation",
      [
        ...agents,
        agentInfoEntry({
          name: "rotation",
          driver: "",
          availability: "available",
          pool_members: ["codex", "codex-alternate"],
          pool_strategy: "round_robin",
        }),
      ],
    );
    return view;
  };

  it.each([false, true])(
    "hides pool settings and skips prompt previews (pending: %s)",
    async (pending) => {
      const { requestPrompts } = mountPoolDraft(pending);
      await toggleDetails();

      const settings = form()!;
      expect(settings.textContent).toContain(
        "Pool rotation assigns an agent when this draft is sent. Pick an agent to change its settings.",
      );
      const fields = [
        ...settings.querySelectorAll("input, select, button, textarea"),
      ];
      const title = [...settings.querySelectorAll("label")].find(
        (label) => label.textContent.trim() === "Title",
      )?.control;
      expect(title).toMatchObject({ disabled: false });
      expect(fields).toEqual([title]);

      const { agentPicker, taskTypeButtons, textarea } = controls();
      expect(agentPicker).toMatchObject({ value: "rotation" });
      if (!pending) expect(agentPicker).toMatchObject({ disabled: false });
      expect(taskTypeButtons).toHaveLength(2);
      expect(
        taskTypeButtons.every((button) => button.disabled === pending),
      ).toBe(true);
      expect(textarea.disabled).toBe(false);
      expect(requestPrompts).not.toHaveBeenCalled();
    },
  );

  it("omits model-class badges while a pool is selected", () => {
    mountPoolDraft();
    const { taskTypeButtons } = controls();
    expect(taskTypeButtons).toHaveLength(2);
    for (const button of taskTypeButtons) {
      expect(button.textContent).not.toContain("general");
    }
  });

  it.each([undefined, 12])(
    "shows the draft creator only in task details when supplied (%j)",
    async (creator) => {
      mount(settingsDraft(), undefined, undefined, creator);
      expect(container.querySelector('a[href="/task/12"]')).toBeNull();
      await toggleDetails();
      expect(
        container.querySelector(".welcome-prompt")?.textContent,
      ).not.toContain("Created by");
      const link = panel()!.querySelector('a[href="/task/12"]');
      if (creator) {
        expect(link?.textContent).toContain("Task #12");
      } else {
        expect(panel()!.textContent).not.toContain("Created by");
      }
    },
  );

  it("marks the draft toggle for a preset title or a stored override", () => {
    const view = { ...settingsDraft(), overrides: {} };
    const label = () => [
      detailsToggle().getAttribute("aria-label"),
      detailsToggle().title,
    ];
    mount(view);
    expect(detailsToggle().hasAttribute("data-modified")).toBe(false);
    expect(label()).toEqual(["Task details", "Task details"]);
    mount({ ...view, title: "Preset title" });
    expect(detailsToggle().hasAttribute("data-modified")).toBe(true);
    expect(label()).toEqual([
      "Task details — custom settings",
      "Task details — custom settings",
    ]);
    mount({
      ...view,
      serverSettings: {
        ...view.serverSettings,
        overrides: { read_only: false },
      },
    });
    expect(detailsToggle().hasAttribute("data-modified")).toBe(true);
    mount(view);
    expect(detailsToggle().hasAttribute("data-modified")).toBe(false);
  });

  it.each(["codex-alternate", ""])(
    "uses the saved type's agent choices when its entry point name is reused (saved agent %j)",
    async (agent) => {
      // The current "implement" entry excludes codex-alternate.
      const draft = { ...settingsDraft(), agent, submitReady: Boolean(agent) };
      mount(draft, undefined, undefined, undefined, undefined, undefined, [
        "codex",
        "codex-alternate",
      ]);

      const { agentPicker, send } = controls();
      const options = Array.from(agentPicker!.options);
      expect(
        options.filter(({ value }) => value).map(({ value }) => value),
      ).toEqual(["codex", "codex-alternate"]);
      expect(agentPicker).toMatchObject({ disabled: false, value: agent });
      if (agent === "") {
        expect(options[0]?.textContent).toBe("Choose an agent");
        expect(send.disabled).toBe(true);
      }
      await actStep(() => {
        agentPicker!.value = "codex";
        agentPicker!.dispatchEvent(new Event("change", { bubbles: true }));
      });
      expect(draft.onAgentChange).toHaveBeenCalledExactlyOnceWith("codex");
    },
  );

  it("keeps the saved pool label when policy excludes it from a pending draft", () => {
    const settings = settingsDraft();
    const poolName = "review-rotation";
    mount(
      {
        ...settings,
        agent: poolName,
        serverSettings: { ...settings.serverSettings, agent: poolName },
        submitReady: false,
      },
      undefined,
      undefined,
      undefined,
      undefined,
      "codex",
      ["codex"],
      undefined,
      false,
      poolName,
      [
        ...agents,
        agentInfoEntry({
          name: poolName,
          supports_steering: true,
          driver: "codex",
          availability: "available" as const,
          display_name: "Shared Codex",
          pool_members: ["codex", "codex-alternate"],
          pool_strategy: "round_robin",
        }),
      ],
    );

    const { agentPicker } = controls();
    expect(agentPicker).toMatchObject({ disabled: false, value: poolName });
    expect(
      Array.from(agentPicker!.options, ({ value, disabled, textContent }) => ({
        value,
        disabled,
        textContent,
      })),
    ).toEqual([
      {
        value: poolName,
        disabled: true,
        textContent: "Shared Codex — pool of 2 (not allowed)",
      },
      { value: "codex", disabled: false, textContent: "codex" },
    ]);
    expect(container.querySelector('[role="alert"]')?.textContent).toBe(
      "Agent 'review-rotation' is not allowed for this task.",
    );
  });

  it.each([
    "visible",
    "hidden pool",
    "hidden unavailable",
    "sole hidden",
  ] as const)(
    "keeps hidden entries out of draft choices (entry-point default: %s)",
    (kind) => {
      const defaultHidden = kind !== "visible";
      const pool = kind === "hidden pool";
      const unavailable = kind === "hidden unavailable";
      const soleHidden = kind === "sole hidden";
      const reason = "codex was not found";
      const label =
        "Default Codex" +
        (pool ? " — pool of 2" : unavailable ? " (not installed)" : "");
      mount(
        {
          ...settingsDraft(),
          remoteTid: soleHidden ? settingsDraft().remoteTid : null,
        },
        undefined,
        undefined,
        undefined,
        undefined,
        undefined,
        soleHidden ? ["codex"] : undefined,
        undefined,
        false,
        soleHidden ? "codex" : undefined,
        agents.map((entry) =>
          entry.name === "codex"
            ? {
                ...entry,
                hidden: defaultHidden,
                display_name: "Default Codex",
                pool_members: pool ? ["codex-alternate", "codex"] : [],
                availability: unavailable ? "not_installed" : "available",
                unavailable_reason: unavailable ? reason : undefined,
              }
            : { ...entry, hidden: !defaultHidden && entry.name === "claude" },
        ),
      );

      const picker = controls().agentPicker!;
      expect([...picker.options].map(({ value }) => value)).toEqual(
        defaultHidden && !soleHidden ? ["codex", "claude"] : ["codex"],
      );
      expect(picker.selectedOptions[0]).toMatchObject({
        value: "codex",
        textContent: label,
        disabled: defaultHidden,
      });
      expect(picker.disabled).toBe(!defaultHidden || soleHidden);
      if (pool) {
        expect(picker.title).toBe(label);
        expect(picker.selectedOptions[0]?.title).toBe(label);
        expect(
          container.querySelector(".agent-picker-pool-status")?.textContent,
        ).toBe("Pool of 2 · assigned at first message");
      }
      if (unavailable) {
        expect(picker.selectedOptions[0]?.title).toBe(reason);
        expect(
          container.querySelector(".agent-picker-unavailable-reason")
            ?.textContent,
        ).toBe(reason);
      }
    },
  );

  it.each([
    {
      entry: agentInfoEntry({
        name: "review",
        driver: "codex",
        availability: "available",
        pool_members: ["codex", "codex-alternate"],
      }),
      label: "review — pool of 2 (not allowed)",
    },
    {
      entry: agentInfoEntry({
        name: "codex-broken",
        driver: "codex",
        availability: "not_installed",
        unavailable_reason: "codex was not found",
      }),
      label: "codex-broken (not installed) (not allowed)",
    },
  ])(
    "omits picker metadata for a disallowed saved agent ($entry.name)",
    ({ entry, label }) => {
      const draft = settingsDraft();
      mount(
        {
          ...draft,
          agent: entry.name,
          serverSettings: { ...draft.serverSettings, agent: entry.name },
          usesStoppedSelection: true,
        },
        undefined,
        undefined,
        undefined,
        undefined,
        "codex",
        ["codex"],
        undefined,
        false,
        entry.name,
        [...agents, entry],
      );

      const picker = controls().agentPicker!;
      expect(picker.selectedOptions[0]).toMatchObject({
        value: entry.name,
        textContent: label,
        title: "",
      });
      expect(picker.title).toBe("");
      expect(container.querySelector(".agent-picker-pool-status")).toBeNull();
      expect(
        container.querySelector(".agent-picker-unavailable-reason"),
      ).toBeNull();
    },
  );

  it("uses the saved task type policy after a recovered stopped draft is retargeted", () => {
    const draft: DraftViewSnapshot = {
      ...settingsDraft(),
      entryPoint: "test",
      usesStoppedSelection: true,
    };
    mount(draft, undefined, undefined, undefined, undefined, "codex", [
      "codex",
      "codex-alternate",
      "claude",
    ]);

    const { taskTypePicker, agentPicker } = controls();
    expect(
      taskTypePicker.querySelector(".selected .task-type-name")?.textContent,
    ).toBe("test");
    expect(Array.from(agentPicker!.options, ({ value }) => value)).toEqual([
      "codex",
      "codex-alternate",
    ]);
    expect(agentPicker).toMatchObject({ disabled: false, value: "codex" });
  });

  it("shows a saved retained member without offering it as a new choice", () => {
    mount(
      { ...settingsDraft(), usesStoppedSelection: true },
      undefined,
      undefined,
      undefined,
      undefined,
      "codex",
      ["rotation"],
      "codex",
      true,
    );
    const { agentPicker } = controls();
    expect(
      [...agentPicker!.options].map(({ value, textContent, disabled }) => ({
        value,
        textContent,
        disabled,
      })),
    ).toEqual([{ value: "codex", textContent: "codex", disabled: true }]);
    expect(agentPicker!.disabled).toBe(false);
    expect(container.textContent).not.toContain("not allowed");
  });

  it("marks the saved member disallowed after an unaccepted first launch fails", () => {
    mount(
      { ...settingsDraft(), usesStoppedSelection: true },
      undefined,
      undefined,
      undefined,
      undefined,
      "codex",
      ["rotation"],
      "codex",
    );
    expect(controls().agentPicker?.selectedOptions[0]?.textContent).toBe(
      "codex (not allowed)",
    );
    expect(container.textContent).toContain(
      "Agent 'codex' is not allowed for this task.",
    );
  });

  it.each([false, true])(
    "can pick a different driver in the composer after a saved pool is removed (accepted: %s)",
    async (firstSubmissionAccepted) => {
      const settings = settingsDraft();
      const savedAgentName = "removed-pool";
      const draft = {
        ...settings,
        agent: savedAgentName,
        serverSettings: { ...settings.serverSettings, agent: savedAgentName },
        usesStoppedSelection: true,
      };
      const mountRecovered = (view: DraftViewSnapshot) => {
        mount(
          view,
          undefined,
          undefined,
          undefined,
          undefined,
          "codex",
          ["codex", "claude"],
          undefined,
          firstSubmissionAccepted,
          savedAgentName,
        );
      };
      mountRecovered(draft);
      const picker = controls().agentPicker!;
      await act(() => {
        picker.value = "claude";
        picker.dispatchEvent(new Event("change", { bubbles: true }));
      });
      expect(draft.onAgentChange).toHaveBeenCalledExactlyOnceWith("claude");

      mountRecovered({ ...draft, agent: "claude", selectionLocked: true });
      const selected = controls().agentPicker?.selectedOptions[0];
      expect(selected).toMatchObject({
        value: "claude",
        textContent: "claude",
        disabled: false,
      });
      expect(container.querySelector('[role="alert"]')).toBeNull();
    },
  );

  it.each([
    { field: "agent", message: "The agent change was refused" },
    { field: "entry_point", message: "The entry point change was refused" },
  ] as const)(
    "shows a refused $field change at the rolled-back composer",
    (error) => {
      const draft = settingsDraft();
      mount({ ...draft, errors: [error], settingsErrorVersion: 1 });

      expect(form()).not.toBeNull();
      const composer = controls().textarea.closest(".welcome-prompt")!;
      expect(
        Array.from(
          composer.querySelectorAll('.task-settings-error[role="alert"]'),
          (alert) => alert.textContent,
        ),
      ).toEqual([error.message]);
      expect(composer.querySelector(".notice-bar")).toBeNull();
    },
  );

  it("allows Send after a previously reported title refusal", async () => {
    const view = settingsDraft();
    mount({
      ...view,
      errors: [
        { field: "title", message: "Title must be under 200 characters" },
      ],
    });
    expect(panel()?.querySelector('[role="alert"]')?.textContent).toBe(
      "Title must be under 200 characters",
    );
    await toggleDetails();
    expect(panel()).toBeNull();

    expect(controls().send.disabled).toBe(false);
    await act(() => {
      controls().send.click();
    });
    expect(view.onSubmit).toHaveBeenCalledOnce();
    expect(panel()).toBeNull();
  });

  it("reopens task details on a repeated rejection with the same reason", async () => {
    const view = {
      ...settingsDraft(),
      errors: [{ message: "Entry point unavailable" }],
    };
    mount({ ...view, settingsErrorVersion: 1 });
    expect(panel()).not.toBeNull();
    await toggleDetails();
    expect(panel()).toBeNull();

    mount({ ...view, settingsErrorVersion: 2 });
    expect(panel()?.querySelector('[role="alert"]')?.textContent).toBe(
      view.errors[0]?.message,
    );
  });

  it("keeps printable key events in settings controls", async () => {
    mount(settingsDraft());
    await toggleDetails();
    for (const [selector, key] of [
      ["select", "m"],
      ["button", " "],
      ["input", "a"],
    ] as const) {
      const control = form()!.querySelector<HTMLElement>(selector)!;
      control.focus();
      control.dispatchEvent(
        new KeyboardEvent("keydown", { bubbles: true, key }),
      );
      expect(document.activeElement).toBe(control);
    }
  });

  it("does not request prompts when typing during an unresolved entry-point change", async () => {
    const view = settingsDraft();
    mount(view);
    await toggleDetails();
    expect(view.requestPrompts).toHaveBeenCalledTimes(1);

    const pending = {
      ...view,
      entryPoint: "agentic",
      agent: "",
      agentResolving: true,
      selectionLocked: true,
    };
    mount(pending);
    await act(() => {
      const { textarea } = controls();
      textarea.value = "Typed while the entry-point write was pending";
      textarea.dispatchEvent(new Event("input", { bubbles: true }));
    });
    expect(view.onTextChange).toHaveBeenCalledExactlyOnceWith(
      "Typed while the entry-point write was pending",
    );
    mount({
      ...pending,
      text: "Typed while the entry-point write was pending",
    });
    expect(view.requestPrompts).toHaveBeenCalledTimes(1);
  });

  it("refreshes preview when server settings change with the local edit held constant", async () => {
    const view = settingsDraft();
    const { requestPrompts, overrides } = view;
    mount(view);
    await toggleDetails();
    expect(requestPrompts).toHaveBeenCalledTimes(1);
    mount({ ...view, serverSettings: { ...view.serverSettings, overrides } });
    expect(requestPrompts).toHaveBeenCalledTimes(2);
  });

  it("keeps the welcome editor editable with Send disabled before a task exists", async () => {
    const view = { ...settingsDraft(), remoteTid: null, text: "Welcome text" };
    mount(view);
    const { textarea, send } = controls();
    expect(textarea.value).toBe("Welcome text");
    expect(textarea.disabled).toBe(false);
    expect(send.disabled).toBe(true);
    await act(() => {
      send.click();
    });
    expect(view.onSubmit).not.toHaveBeenCalled();
  });

  it("rejects dropped attachments while a resolved draft is disabled", async () => {
    const imageReader = mockImageReader();
    const onEntryPointChange = vi.fn();
    const draftView = {
      kind: "resolved",
      editorId: "composition:test" as const,
      viewKey: "composition:test",
      workspace: "workspace",
      projectName: "project",
      projectPath: "/project",
      remoteTid: 71,
      text: "submit this",
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      entryPoint: "implement",
      agent: "codex",
      lifecycle: "present",
      disabled: true,
      metadataReady: true,
      submitReady: true,
      composerResetToken: 0,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange,
      onAgentChange: vi.fn(),
      onSubmit: vi.fn(),
    } satisfies DraftViewSnapshot;

    try {
      mount(draftView);
      expectFullyDisabledControls();
      expect(container.querySelector("textarea")?.value).toBe("submit this");

      const { taskTypePicker, taskTypeButtons } = controls();
      await act(() => {
        taskTypePicker.dispatchEvent(
          new KeyboardEvent("keydown", { bubbles: true, key: "ArrowDown" }),
        );
        taskTypeButtons[1]!.dispatchEvent(
          new MouseEvent("click", { bubbles: true }),
        );
      });
      expect(onEntryPointChange).not.toHaveBeenCalled();

      await actStep(() => {
        dropImage(container.querySelector<HTMLElement>(".input-box")!);
      });
      // Disabled intake has no completion signal. Check that no read started.
      expect(imageReader.pending).toBe(0);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
    } finally {
      imageReader.restore();
    }
  });
});
