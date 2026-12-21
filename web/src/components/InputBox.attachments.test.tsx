/** @vitest-environment jsdom */
import { options, render, type VNode } from "preact";
import { act } from "preact/test-utils";
import { actStep, actWaitFor } from "../test-support/preactAct";
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from "vitest";
import {
  createControlledImageStore,
  resetControlledImageStore,
  retireControlledImage,
} from "../controlledImageStore";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import { composer } from "../taskProjections";
import { testTaskActionRefusals } from "../testFixtures/taskActionRefusals";
import { makeTaskState } from "../types";
import {
  createDraftImageUploads,
  type DraftImageUploader,
  type DraftImageUploads,
} from "../draftImageUploads";
import { DraftImageUploadRefused } from "../draftImages";
import {
  createSuggestionChipStore,
  SuggestionChip,
  SuggestionChipContext,
} from "./SuggestionChip";
import * as imageSniff from "../imageSniff";
import type {
  DraftImage,
  DraftImageList,
  DraftImageUploadResponse,
  HeicConversionStatus,
} from "../protocol";
import { interruptControl } from "../taskBarSlots";
import { InputBox, type InputBoxProps } from "./InputBox";

vi.hoisted(() => vi.stubGlobal("CSS", { supports: () => false }));

let container: HTMLDivElement;
const tid = 71;
const uploadPending = () => new Promise<DraftImageUploadResponse>(() => {});
let draftImageUploads: DraftImageUploads;
const draftImage = {
  id: "stored",
  name: "stored.png",
  media_type: "image/png",
} satisfies DraftImage;
let ordinaryDraftStore: ReturnType<typeof createOrdinaryDraftStore>;
const sendButton = () =>
  container.querySelector<HTMLButtonElement>(".btn-send")!;
const png = () => new File(["image"], "photo.png", { type: "image/png" });
const heic = () => new File(["image"], "photo.heic", { type: "image/heic" });
const picker = () =>
  container.querySelector<HTMLInputElement>('input[type="file"]')!;
const attach = () =>
  container.querySelector<HTMLButtonElement>(
    'button[aria-label="Attach images"]',
  )!;
const previews = () => container.querySelectorAll(".image-preview img");
const chips = () =>
  [...container.querySelectorAll(".image-preview-label")].filter((label) =>
    label.textContent.startsWith("HEIC "),
  );
const heicBytes = "\0\0\0\x10ftypheic\0\0\0\0";
const untypedHeic = (name = "IMG_0001.HEIC") => new File([heicBytes], name);
const available = { available: true };
const unavailable = { available: false, reason: "converter is offline" };
let currentConversion: HeicConversionStatus;
const status = () => container.querySelector('[role="status"]');

beforeEach(() => {
  const drafts = new Map<string, string>();
  ordinaryDraftStore = createOrdinaryDraftStore(
    (uuid) => drafts.get(uuid),
    (uuid, text) => {
      drafts.set(uuid, text);
      ordinaryDraftStore.publish(uuid, false);
    },
  );
  draftImageUploads = createDraftImageUploads(uploadPending);
  container = document.createElement("div");
  document.body.appendChild(container);
});

afterEach(() => {
  void act(() => {
    render(null, container);
  });
  container.remove();
  draftImageUploads.dispose();
  vi.restoreAllMocks();
});

function mount(
  mode: "ordinary" | "controlled",
  options: {
    disabled?: boolean;
    value?: string;
    onRemoveAttachment?: (id: string) => void;
    imageInputUnavailable?: string;
    isProcessing?: boolean;
    supportsSteering?: boolean;
    ending?: boolean;
    submitDisabled?: boolean;
    submitBlock?: InputBoxProps["submitBlock"];
    sendRefusal?: string;
    unbound?: boolean;
    composerResetToken?: number;
    imageKey?: string;
    controlledTid?: number;
    sessionId?: string;
    heicConversion?: HeicConversionStatus;
    getHeicConversion?: () => HeicConversionStatus;
    imageStore?: ReturnType<typeof createControlledImageStore>;
    serverDraftImages?: DraftImageList;
    hiddenImageIds?: Set<string>;
    onSend?: (text: string, images?: readonly DraftImage[]) => boolean;
    onSubmit?: (images: readonly DraftImage[]) => void;
  } = {},
) {
  currentConversion = options.heicConversion ?? unavailable;
  const common = {
    isProcessing: false,
    interrupt: interruptControl({
      hasActionRefusals: true,
      isProcessing: options.isProcessing ?? false,
      interruptRefusal: undefined,
    }),
    onInterrupt: () => {},
    disabled: false,
    ...options,
    heicConversion: currentConversion,
    getHeicConversion: options.getHeicConversion ?? (() => currentConversion),
  };
  void act(() => {
    render(
      mode === "ordinary" ? (
        <InputBox
          {...common}
          sessionId={options.sessionId ?? "session"}
          tid={options.unbound ? undefined : tid}
          ordinaryDraftStore={ordinaryDraftStore}
          draftImageUploads={draftImageUploads}
          onSend={options.onSend ?? (() => true)}
        />
      ) : (
        <InputBox
          {...common}
          mode="controlled"
          composerResetToken={options.composerResetToken ?? 0}
          value={options.value ?? ""}
          onChange={() => {}}
          tid={options.controlledTid}
          draftImageUploads={draftImageUploads}
          onSubmit={options.onSubmit ?? (() => {})}
        />
      ),
      container,
    );
  });
}

function pick(...files: File[]) {
  Object.defineProperty(picker(), "files", {
    value: files,
    configurable: true,
  });
  void act(() => {
    picker().dispatchEvent(new Event("change", { bubbles: true }));
  });
}

function transfer(kind: "paste" | "drop", files: File[]) {
  const event = new Event(kind, { bubbles: true, cancelable: true });
  if (kind === "paste") {
    Object.defineProperty(event, "clipboardData", {
      value: {
        items: files.map((file) => ({
          kind: "file",
          type: file.type,
          getAsFile: () => file,
        })),
      },
    });
  } else {
    Object.defineProperty(event, "dataTransfer", { value: { files } });
  }
  void act(() => {
    container.querySelector("textarea")!.dispatchEvent(event);
  });
  return event;
}

function holdFullReads() {
  const pending = new Map<string, FileReader>();
  vi.spyOn(FileReader.prototype, "readAsDataURL").mockImplementation(function (
    this: FileReader,
    file,
  ) {
    pending.set((file as File).name, this);
  });
  return {
    pending,
    async finish(name: string) {
      const reader = pending.get(name)!;
      pending.delete(name);
      await actStep(() => {
        reader.onload?.({
          target: { result: "data:application/octet-stream;base64,aW1hZ2U=" },
        } as ProgressEvent<FileReader>);
      });
    },
  };
}

const modes = ["ordinary", "controlled"] as const;

function countComposerRenders() {
  const hooks = options as { __r?: (vnode: VNode) => void };
  const previousRender = hooks.__r;
  let count = 0;
  hooks.__r = (vnode) => {
    if (
      typeof vnode.type === "function" &&
      /^(Ordinary|Controlled)InputBox2?$/.test(vnode.type.name)
    ) {
      count++;
    }
    previousRender?.(vnode);
  };
  onTestFinished(() => {
    hooks.__r = previousRender;
  });
  return () => count;
}

it.each(modes)(
  "isolates draft image upload renders to the owning task in the %s composer",
  async (mode) => {
    const renders = countComposerRenders();
    mount(mode, { controlledTid: tid });
    const initial = renders();
    const image = {
      id: draftImage.id,
      name: draftImage.name,
      mediaType: draftImage.media_type,
      dataURL: "data:image/png;base64,aW1hZ2U=",
      file: png(),
    };

    await act(() => {
      draftImageUploads.start(tid + 1, [image]);
    });
    expect(renders()).toBe(initial);
    expect(previews()).toHaveLength(0);

    await act(() => {
      draftImageUploads.start(tid, [image]);
    });
    expect(renders()).toBeGreaterThan(initial);
    expectPendingUpload();
  },
);

it.each(modes)("opens the multiple-image picker in the %s composer", (mode) => {
  mount(mode);
  const openPicker = vi.spyOn(picker(), "click");
  expect(attach().disabled).toBe(false);
  expect(picker().accept).toBe("image/*");
  expect(picker().multiple).toBe(true);
  attach().click();
  expect(openPicker).toHaveBeenCalledOnce();
});

const unsupportedModel = "The current model does not support image input";
const imageRefusal = `Images can't be attached: ${unsupportedModel}`;

it.each(modes)(
  "disables the attach button with the refusal reason in the %s composer",
  (mode) => {
    mount(mode, {
      controlledTid: tid,
      imageInputUnavailable: unsupportedModel,
    });
    expect(attach().disabled).toBe(true);
    expect(attach().title).toBe(unsupportedModel);
  },
);

it.each(
  modes.flatMap((mode) =>
    (["paste", "drop"] as const).map((kind) => ({ mode, kind })),
  ),
)(
  "refuses image $kind without reading or uploading files in the $mode composer",
  async ({ mode, kind }) => {
    const read = vi.spyOn(FileReader.prototype, "readAsDataURL");
    const start = vi.spyOn(draftImageUploads, "start");
    mount(mode, {
      controlledTid: tid,
      imageInputUnavailable: unsupportedModel,
    });

    expect(transfer(kind, [png(), png()]).defaultPrevented).toBe(true);
    await actStep();

    expect(status()?.textContent).toBe(imageRefusal);
    expect(read).not.toHaveBeenCalled();
    expect(start).not.toHaveBeenCalled();
    expect(previews()).toHaveLength(0);
  },
);

it("retains a file selected before a controlled draft receives its refusal", async () => {
  const imageStore = createControlledImageStore();
  const options = { imageStore, imageKey: "draft" };
  const reads = holdFullReads();
  mount("controlled", options);
  expect(attach().disabled).toBe(false);
  pick(png());
  await actWaitFor("the pending image read", () => {
    expect(reads.pending.has("photo.png")).toBe(true);
  });

  mount("controlled", {
    ...options,
    controlledTid: tid,
    imageInputUnavailable: unsupportedModel,
  });
  expect(attach().disabled).toBe(true);
  await reads.finish("photo.png");

  expect(imageStore.entries.get("draft")?.images).toHaveLength(1);
  expect(previews()).toHaveLength(1);
  expect(previews()[0]?.getAttribute("src")).toBe(
    "data:image/png;base64,aW1hZ2U=",
  );
  expect(status()?.textContent).toBe(imageRefusal);
});

it.each(modes)(
  "blocks click and Enter while a refused image is attached in the %s composer",
  async (mode) => {
    const onSend = vi.fn(() => true);
    const onSubmit = vi.fn();
    mount(mode, {
      controlledTid: tid,
      onSend,
      onSubmit,
      serverDraftImages: { images: [draftImage], seq: 1 },
      imageInputUnavailable: unsupportedModel,
    });

    expect(previews()).toHaveLength(1);
    expect(container.querySelector(".attach-error")?.textContent).toBe(
      imageRefusal,
    );
    expect(sendButton().disabled).toBe(true);
    await act(() => {
      sendButton().click();
      container
        .querySelector("textarea")!
        .dispatchEvent(
          new KeyboardEvent("keydown", { key: "Enter", bubbles: true }),
        );
    });
    expect(onSend).not.toHaveBeenCalled();
    expect(onSubmit).not.toHaveBeenCalled();
  },
);

it.each(modes)(
  "re-enables Send after removing the refused image in the %s composer",
  async (mode) => {
    const value = "Send without the image";
    const props = {
      controlledTid: tid,
      value,
      imageInputUnavailable: unsupportedModel,
      serverDraftImages: { images: [draftImage], seq: 1 },
      onRemoveAttachment: (id: string) => {
        expect(id).toBe(draftImage.id);
        mount(mode, { ...props, serverDraftImages: { images: [], seq: 2 } });
      },
    };
    mount(mode, props);
    if (mode === "ordinary") await enterText(value);
    expect(sendButton().disabled).toBe(true);

    await removePreview();

    expect(previews()).toHaveLength(0);
    expect(container.querySelector(".attach-error")).toBeNull();
    expect(sendButton().disabled).toBe(false);
    expect(attach().disabled).toBe(true);
  },
);

it.each(modes)(
  "re-enables Send and keeps the image when the refusal clears in the %s composer",
  (mode) => {
    const props = {
      controlledTid: tid,
      serverDraftImages: { images: [draftImage], seq: 1 },
    };
    mount(mode, { ...props, imageInputUnavailable: unsupportedModel });
    expect(sendButton().disabled).toBe(true);
    const source = previews()[0]!.getAttribute("src");

    mount(mode, props);

    expect(previews()).toHaveLength(1);
    expect(previews()[0]?.getAttribute("src")).toBe(source);
    expect(container.querySelector(".attach-error")).toBeNull();
    expect(sendButton().disabled).toBe(false);
  },
);

it.each(modes)(
  "allows a text-only draft when image input is refused in the %s composer",
  async (mode) => {
    const value = "Send text only";
    mount(mode, {
      controlledTid: tid,
      value,
      imageInputUnavailable: unsupportedModel,
    });
    if (mode === "ordinary") await enterText(value);

    expect(container.querySelector(".attach-error")).toBeNull();
    expect(sendButton().disabled).toBe(false);
  },
);

it.each(modes)("previews picked images in the %s composer", async (mode) => {
  mount(mode);
  pick(png(), new File(["image"], "animation.gif", { type: "image/gif" }));
  await actWaitFor("image attachment state", () => {
    expect(
      Array.from(previews(), (image) => image.getAttribute("src")),
    ).toEqual(
      expect.arrayContaining([
        "data:image/png;base64,aW1hZ2U=",
        "data:image/gif;base64,aW1hZ2U=",
      ]),
    );
    expect(previews()).toHaveLength(2);
  });
});

const beforeInsert: DraftImageList = { images: [], seq: 10 };
const afterRemoval: DraftImageList = { images: [], seq: 11 };

function holdUpload() {
  let resolve!: (value: DraftImageUploadResponse) => void;
  let reject!: (reason: Error) => void;
  const response = new Promise<DraftImageUploadResponse>((done, fail) => {
    resolve = done;
    reject = fail;
  });
  const upload = vi.fn<DraftImageUploader>(() => response);
  draftImageUploads = createDraftImageUploads(upload);

  return {
    async attach() {
      const file = png();
      pick(file);
      await actWaitFor("image attachment state", () => {
        expect(upload).toHaveBeenCalledOnce();
        expectPendingUpload();
      });
      const [uploadTid, image, signal] = upload.mock.calls[0]!;
      expect(uploadTid).toBe(tid);
      expect(image.file).toBe(file);
      const stored = {
        id: image.id,
        name: image.name,
        media_type: image.mediaType,
      };
      const list = { images: [stored], seq: 11 };
      return {
        signal,
        stored,
        list,
        succeed: () =>
          act(async () => {
            resolve({ image: stored, seq: list.seq });
            await response;
          }),
        fail: (reason: Error) =>
          act(async () => {
            reject(reason);
            await response.catch(() => undefined);
          }),
      };
    },
  };
}

function expectPendingUpload() {
  expect(previews()).toHaveLength(1);
  expect(previews()[0]?.getAttribute("src")).toMatch(/^data:image\/png;/);
  expect(sendButton().disabled).toBe(true);
}

function enterText(text: string) {
  return act(() => {
    const input = container.querySelector("textarea")!;
    input.value = text;
    input.dispatchEvent(new Event("input", { bubbles: true }));
  });
}

function removePreview() {
  return act(() => {
    container
      .querySelector<HTMLButtonElement>('[aria-label="Remove image"]')!
      .click();
  });
}

it.each(["ordinary", "controlled"] as const)(
  "labels the %s composer interrupt button Interrupt",
  (mode) => {
    mount(mode, { isProcessing: true });

    const interrupt = container.querySelector<HTMLButtonElement>(".btn-stop")!;
    expect(interrupt.textContent).toBe("Interrupt");
  },
);

describe.each(modes)("%s composer Send readiness", (mode) => {
  const ordinaryPlaceholder =
    mode === "ordinary" ? "Type a steering message..." : "Type a message...";

  describe.each([
    { content: "empty", value: "" },
    { content: "populated", value: "Keep this draft" },
  ])("$content editor", ({ value }) => {
    type MountOptions = NonNullable<Parameters<typeof mount>[1]>;

    async function mountEditor(props: MountOptions = {}) {
      mount(mode, {
        controlledTid: tid,
        isProcessing: true,
        supportsSteering: true,
        value,
        ...props,
      });
      if (mode === "ordinary" && value) await enterText(value);
      expect(container.querySelector("textarea")?.value).toBe(value);
    }

    function expectSend(label: string, placeholder: string, disabled = true) {
      expect(sendButton().textContent).toBe(label);
      expect(sendButton().disabled).toBe(disabled);
      expect(container.querySelector("textarea")?.placeholder).toBe(
        placeholder,
      );
    }

    it("requires text or a settled image when ready", async () => {
      await mountEditor();
      expectSend("Send", ordinaryPlaceholder, value === "");

      await mountEditor({
        serverDraftImages: { images: [draftImage], seq: 1 },
      });
      expectSend("Send", ordinaryPlaceholder, false);
    });

    it.each([
      ["loading", "Loading session…"],
      ["submitting", "Submitting…"],
      ["saving", "Saving…"],
      ["returning", "Returning…"],
      ["archiving", "Archiving…"],
      ["unarchiving", "Unarchiving…"],
      ["archived", "Archived"],
    ] as const)("shows %s on disabled Send", async (submitBlock, label) => {
      await mountEditor({ submitDisabled: true, submitBlock });
      expectSend(label, "Type a message...");
    });

    it("shows Ending… with a neutral placeholder", async () => {
      await mountEditor({ ending: true });
      expectSend("Ending…", "Type a message...");
    });

    it.each([false, true])(
      "shows Paused with condition wait=%s",
      async (hasConditionWait) => {
        const { composerSendBlock } = composer({
          ...makeTaskState(),
          paused: true,
          actionRefusals: { ...testTaskActionRefusals, send: "Task is paused" },
          conditionWait: hasConditionWait
            ? {
                description: "Ready marker",
                command: "test -e ready",
                interval_seconds: 300,
                started_at: 1,
                checking: false,
                check_count: 0,
                consecutive_errors: 0,
              }
            : undefined,
        });
        await mountEditor({
          submitDisabled: true,
          submitBlock: composerSendBlock,
          sendRefusal: "Task is paused",
        });
        expectSend("Paused", "Type a message...");
        expect(sendButton().title).toBe("Task is paused");
      },
    );

    it("shows Connecting... while disconnected", async () => {
      await mountEditor({ disabled: true });
      expectSend("Send", "Connecting...");
    });

    it("keeps plain Send when admission is unavailable", async () => {
      await mountEditor({ submitDisabled: true, submitBlock: "unavailable" });
      expectSend("Send", ordinaryPlaceholder);
    });

    it("keeps plain Send when the composer has no task yet", async () => {
      await mountEditor({ unbound: true, controlledTid: undefined });
      expectSend("Send", ordinaryPlaceholder);
    });

    it("shows upload progress on the preview and keeps plain Send", async () => {
      await mountEditor();
      await act(() => {
        draftImageUploads.start(tid, [
          {
            id: "pending",
            name: "photo.png",
            mediaType: "image/png",
            dataURL: "data:image/png;base64,aW1hZ2U=",
            file: png(),
          },
        ]);
      });
      expect(container.querySelector(".image-preview-label")?.textContent).toBe(
        "Uploading…",
      );
      expectSend("Send", ordinaryPlaceholder);
    });

    it("shows the attachment refusal and keeps plain Send", async () => {
      await mountEditor({
        serverDraftImages: { images: [draftImage], seq: 1 },
        imageInputUnavailable: unsupportedModel,
      });
      expect(container.querySelector(".attach-error")?.textContent).toBe(
        imageRefusal,
      );
      expectSend("Send", ordinaryPlaceholder);
    });
  });
});

it.each([
  { mode: "ordinary", reason: "ending", blocked: { ending: true } },
  { mode: "controlled", reason: "ending", blocked: { ending: true } },
  {
    mode: "controlled",
    reason: "submit disabled",
    blocked: { submitDisabled: true },
  },
] as const)(
  "cancels Enter and preserves Shift+Enter in the $mode composer when $reason",
  async ({ mode, blocked }) => {
    const onSend = vi.fn(() => true);
    const onSubmit = vi.fn();
    mount(mode, {
      controlledTid: tid,
      serverDraftImages: { images: [draftImage], seq: 1 },
      onSend,
      onSubmit,
      ...blocked,
    });

    const textarea = container.querySelector<HTMLTextAreaElement>("textarea")!;
    const enter = new KeyboardEvent("keydown", {
      key: "Enter",
      bubbles: true,
      cancelable: true,
    });
    const shiftEnter = new KeyboardEvent("keydown", {
      key: "Enter",
      bubbles: true,
      cancelable: true,
      shiftKey: true,
    });
    await act(() => {
      textarea.dispatchEvent(enter);
      textarea.dispatchEvent(shiftEnter);
    });

    expect(onSend).not.toHaveBeenCalled();
    expect(onSubmit).not.toHaveBeenCalled();
    expect(shiftEnter.defaultPrevented).toBe(false);
    expect(enter.defaultPrevented).toBe(true);
  },
);

it("keeps an upload pending across composer remount until the image is published", async () => {
  const uploader = holdUpload();
  const onSend = vi.fn();
  mount("ordinary", { onSend, serverDraftImages: beforeInsert });
  const upload = await uploader.attach();

  await act(() => {
    render(null, container);
  });
  expect(upload.signal.aborted).toBe(false);
  mount("ordinary", { onSend, serverDraftImages: beforeInsert });
  expectPendingUpload();

  await upload.succeed();
  expectPendingUpload();
  mount("ordinary", { onSend, serverDraftImages: upload.list });
  expect(previews()).toHaveLength(1);
  expect(previews()[0]?.getAttribute("src")).toBe(
    `/_/api/draft-image?tid=${tid}&id=${upload.stored.id}`,
  );
  expect(sendButton().disabled).toBe(false);
  await act(() => {
    sendButton().click();
  });
  expect(onSend).toHaveBeenCalledExactlyOnceWith("", [upload.stored]);
});

it("blocks Send after HTTP success when the published snapshot predates the insert", async () => {
  const uploader = holdUpload();
  const onSend = vi.fn();
  const prompt = "Describe this photo";
  mount("ordinary", { onSend, serverDraftImages: { images: [], seq: 9 } });
  await enterText(prompt);
  const upload = await uploader.attach();

  mount("ordinary", { onSend, serverDraftImages: beforeInsert });
  await upload.succeed();
  expectPendingUpload();
  await act(() => {
    sendButton().click();
  });
  expect(onSend).not.toHaveBeenCalled();

  mount("ordinary", { onSend, serverDraftImages: upload.list });
  expect(sendButton().disabled).toBe(false);
  await act(() => {
    sendButton().click();
  });
  expect(onSend).toHaveBeenCalledExactlyOnceWith(prompt, [upload.stored]);
});

it("clears the preview when HTTP success follows a snapshot taken after peer removal", async () => {
  const uploader = holdUpload();
  mount("ordinary", { serverDraftImages: beforeInsert });
  await enterText("Send without the removed photo");
  const upload = await uploader.attach();

  mount("ordinary", { serverDraftImages: afterRemoval });
  expectPendingUpload();
  await upload.succeed();
  expect(previews()).toHaveLength(0);
  expect(sendButton().disabled).toBe(false);
});

it("clears the preview when a snapshot taken after peer removal follows HTTP success", async () => {
  const uploader = holdUpload();
  mount("ordinary", { serverDraftImages: beforeInsert });
  await enterText("Send without the removed photo");
  const upload = await uploader.attach();

  await upload.succeed();
  expectPendingUpload();
  mount("ordinary", { serverDraftImages: afterRemoval });
  expect(previews()).toHaveLength(0);
  expect(sendButton().disabled).toBe(false);
});

function reconcilePublishedList(
  list: DraftImageList,
  requestRemoval: (tid: number, ids: string[]) => void,
) {
  draftImageUploads.reconcile(
    (candidate) => (candidate === tid ? list : undefined),
    1,
    requestRemoval,
  );
}

it("hides and removes a cancelled upload that reaches the server after remount", async () => {
  const uploader = holdUpload();
  const onSend = vi.fn();
  const requestRemoval = vi.fn();
  mount("ordinary", {
    onSend,
    serverDraftImages: beforeInsert,
  });
  const upload = await uploader.attach();

  await removePreview();
  expect(upload.signal.aborted).toBe(true);
  expect(previews()).toHaveLength(0);
  expect(requestRemoval).not.toHaveBeenCalled();

  await act(() => {
    render(null, container);
  });
  await upload.fail(new DOMException("Aborted", "AbortError"));
  mount("ordinary", {
    onSend,
    serverDraftImages: upload.list,
  });
  expect(previews()).toHaveLength(0);
  reconcilePublishedList(upload.list, requestRemoval);
  expect(requestRemoval).toHaveBeenCalledExactlyOnceWith(tid, [
    upload.stored.id,
  ]);

  const prompt = "Send without the cancelled photo";
  await enterText(prompt);
  await act(() => {
    sendButton().click();
  });
  expect(onSend).toHaveBeenCalledExactlyOnceWith(prompt, []);

  mount("ordinary", { onSend, serverDraftImages: afterRemoval });
  reconcilePublishedList(afterRemoval, requestRemoval);
  // Query the earlier list to detect a leftover cancellation marker.
  expect(draftImageUploads.view(tid, upload.list, new Set()).persisted).toEqual(
    [upload.stored],
  );
});

it("excludes an upload cancelled after HTTP success while server removal is outstanding", async () => {
  const uploader = holdUpload();
  const onSend = vi.fn();
  const requestRemoval = vi.fn();
  mount("ordinary", {
    onSend,
    serverDraftImages: beforeInsert,
  });
  const prompt = "Send without the cancelled photo";
  await enterText(prompt);
  const upload = await uploader.attach();

  await upload.succeed();
  expectPendingUpload();
  await removePreview();
  expect(previews()).toHaveLength(0);
  expect(requestRemoval).not.toHaveBeenCalled();

  mount("ordinary", {
    onSend,
    serverDraftImages: upload.list,
  });
  expect(previews()).toHaveLength(0);
  reconcilePublishedList(upload.list, requestRemoval);
  expect(requestRemoval).toHaveBeenCalledExactlyOnceWith(tid, [
    upload.stored.id,
  ]);
  expect(sendButton().disabled).toBe(false);
  await act(() => {
    sendButton().click();
  });
  expect(onSend).toHaveBeenCalledExactlyOnceWith(prompt, []);

  mount("ordinary", { onSend, serverDraftImages: afterRemoval });
  reconcilePublishedList(afterRemoval, requestRemoval);
  expect(draftImageUploads.view(tid, upload.list, new Set()).persisted).toEqual(
    [upload.stored],
  );
});

it("shows a server refusal received while the composer was unmounted", async () => {
  const uploader = holdUpload();
  mount("ordinary", { serverDraftImages: beforeInsert });
  const upload = await uploader.attach();

  await act(() => {
    render(null, container);
  });
  await upload.fail(
    new DraftImageUploadRefused("Image exceeds the upload limit"),
  );
  mount("ordinary", { serverDraftImages: beforeInsert });

  expect(previews()).toHaveLength(0);
  expect(status()?.textContent).toContain(
    "photo.png cannot be attached: Image exceeds the upload limit",
  );
});

it("shows the upload refusal with the server reason", async () => {
  const reason = "The selected image exceeds the upload limit";
  draftImageUploads = createDraftImageUploads(() =>
    Promise.reject(new Error(reason)),
  );
  mount("ordinary");
  pick(png());

  await actWaitFor("image attachment state", () => {
    expect(status()?.textContent).toContain("photo.png");
    expect(status()?.textContent).toContain(reason);
  });
  expect(previews()).toHaveLength(0);
});

it("blocks button and keyboard submission while a file is uploading", async () => {
  const onSend = vi.fn();
  mount("ordinary", { onSend });
  const input = container.querySelector("textarea")!;
  await act(() => {
    input.value = "Describe this photo";
    input.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(sendButton().disabled).toBe(false);
  pick(png());
  await actWaitFor("image attachment state", () => {
    expect(previews()).toHaveLength(1);
  });

  expect(sendButton().disabled).toBe(true);
  await act(() => {
    sendButton().click();
    input.dispatchEvent(
      new KeyboardEvent("keydown", { key: "Enter", bubbles: true }),
    );
  });
  expect(onSend).not.toHaveBeenCalled();
  expect(input.value).toBe("Describe this photo");
});

it("hides only the persisted images referenced by the pending seal", () => {
  const peerImage = { ...draftImage, id: "peer" };
  const serverDraftImages = { images: [draftImage, peerImage], seq: 2 };
  const sources = () =>
    Array.from(previews(), (image) => image.getAttribute("src"));
  const firstUrl = `/_/api/draft-image?tid=${tid}&id=${draftImage.id}`;
  const peerUrl = `/_/api/draft-image?tid=${tid}&id=${peerImage.id}`;
  mount("ordinary", { serverDraftImages });
  expect(sources()).toEqual([firstUrl, peerUrl]);
  mount("ordinary", {
    serverDraftImages,
    hiddenImageIds: new Set([draftImage.id]),
  });
  expect(sources()).toEqual([peerUrl]);
  mount("ordinary", { serverDraftImages });
  expect(sources()).toEqual([firstUrl, peerUrl]);
});

it("blocks ordinary Send until the held read finishes and the image is persisted", async () => {
  const upload = vi.fn<DraftImageUploader>(uploadPending);
  draftImageUploads = createDraftImageUploads(upload);
  const onSend = vi.fn();
  const read = vi
    .spyOn(FileReader.prototype, "readAsDataURL")
    .mockImplementation(() => {});
  try {
    mount("ordinary", { onSend, serverDraftImages: beforeInsert });
    await enterText("Send after reading");
    expect(sendButton().disabled).toBe(false);
    pick(png());
    expect(sendButton().disabled).toBe(true);
    await act(() => {
      sendButton().click();
      container.querySelector("textarea")!.dispatchEvent(
        new KeyboardEvent("keydown", {
          key: "Enter",
          bubbles: true,
          cancelable: true,
        }),
      );
    });
    expect(onSend).not.toHaveBeenCalled();
    await actWaitFor("FileReader to start", () => {
      expect(read).toHaveBeenCalledOnce();
    });
    await actStep(() => {
      const reader = read.mock.contexts[0] as FileReader;
      reader.onload?.({
        target: { result: "data:image/png;base64,aQ==" },
      } as ProgressEvent<FileReader>);
    });
    expect(upload).toHaveBeenCalledOnce();
    expect(sendButton().disabled).toBe(true);
    const [, image] = upload.mock.calls[0]!;
    const saved = {
      id: image.id,
      name: image.name,
      media_type: image.mediaType,
    };
    mount("ordinary", {
      onSend,
      serverDraftImages: { images: [saved], seq: 11 },
    });
    expect(sendButton().disabled).toBe(false);
    await act(() => {
      sendButton().click();
    });
    expect(onSend).toHaveBeenCalledExactlyOnceWith("Send after reading", [
      saved,
    ]);
  } finally {
    read.mockRestore();
  }
});

it("hides a locally removed persisted image and sends without it before the broadcast", async () => {
  const requestRemoval = vi.fn();
  const onSend = vi.fn();
  const list = { images: [draftImage], seq: 1 };
  mount("ordinary", { onSend, serverDraftImages: list });
  await enterText("Send without the removed photo");
  expect(previews()).toHaveLength(1);
  await act(() => {
    container
      .querySelector<HTMLButtonElement>('[aria-label="Remove image"]')!
      .click();
    sendButton().click();
  });
  expect(previews()).toHaveLength(0);
  expect(onSend).toHaveBeenCalledExactlyOnceWith(
    "Send without the removed photo",
    [],
  );

  reconcilePublishedList(list, requestRemoval);
  expect(requestRemoval).toHaveBeenCalledExactlyOnceWith(tid, [draftImage.id]);
});

it("names every refused file in a mixed selection after the valid image loads", async () => {
  mount("ordinary");
  pick(
    new File(
      [new Uint8Array([0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10])],
      "photo.heic",
      { type: "image/heic" },
    ),
    png(),
    new File(["image"], "unknown.heic"),
    new File(["text"], "notes.txt", { type: "text/plain" }),
  );

  await actWaitFor("image attachment state", () => {
    expect(previews()).toHaveLength(1);
  });
  expect(previews()[0]?.getAttribute("src")).toMatch(/^data:image\/png;/);
  for (const name of ["photo.heic", "unknown.heic", "notes.txt"]) {
    expect(status()?.textContent).toContain(name);
  }
  expect(status()?.textContent).toContain("not a HEIC/HEIF still image");
  expect(status()?.textContent).not.toContain("photo.png");
});

it("clears a refusal when sending a text-only suggestion", async () => {
  const onSend = vi.fn(() => true);
  const chipStore = createSuggestionChipStore();
  const suggestion = "Describe the project";
  void act(() => {
    render(
      <SuggestionChipContext.Provider value={chipStore}>
        <SuggestionChip body={suggestion}>{suggestion}</SuggestionChip>
        <InputBox
          heicConversion={unavailable}
          getHeicConversion={() => unavailable}
          disabled={false}
          isProcessing={false}
          interrupt={{ shown: false }}
          onInterrupt={() => {}}
          sessionId="session"
          ordinaryDraftStore={ordinaryDraftStore}
          draftImageUploads={draftImageUploads}
          tid={tid}
          serverDraftImages={{ images: [draftImage], seq: 1 }}
          onSend={onSend}
          canActivateSuggestion={() => true}
        />
      </SuggestionChipContext.Provider>,
      container,
    );
  });
  pick(heic());
  await actWaitFor("image attachment state", () => {
    expect(status()?.textContent).toContain("photo.heic");
  });
  expect(previews()).toHaveLength(1);

  void act(() => {
    container.querySelector<HTMLElement>(".suggestion-chip")!.click();
  });

  expect(onSend.mock.calls).toEqual([[suggestion]]);
  expect(status()).toBeNull();
  expect(previews()).toHaveLength(1);
});

it.each(["paste", "drop"] as const)(
  "names refused files from %s",
  async (kind) => {
    mount("ordinary");
    const event = transfer(kind, [
      new File(["text"], "notes.txt", { type: "text/plain" }),
    ]);
    expect(event.defaultPrevented).toBe(true);
    await actWaitFor("image attachment state", () => {
      expect(status()?.textContent).toContain("notes.txt");
    });
    expect(previews()).toHaveLength(0);
  },
);

it("lets plain-text paste use the browser default", () => {
  mount("ordinary");
  const event = new Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(event, "clipboardData", {
    value: { items: [{ kind: "string", type: "text/plain" }] },
  });
  container.querySelector("textarea")!.dispatchEvent(event);
  expect(event.defaultPrevented).toBe(false);
  expect(status()).toBeNull();
});

it.each(modes)(
  "blocks intake when the %s composer is disabled",
  async (mode) => {
    mount(mode, { disabled: true });
    expect(attach().disabled).toBe(true);
    expect(picker().disabled).toBe(true);

    const sniff = vi
      .spyOn(FileReader.prototype, "readAsArrayBuffer")
      .mockImplementation(function (this: FileReader) {
        this.dispatchEvent(new ProgressEvent("error"));
      });
    const read = vi.spyOn(FileReader.prototype, "readAsDataURL");
    pick(png(), heic());
    expect(transfer("paste", [png(), heic()]).defaultPrevented).toBe(true);
    expect(transfer("drop", [png(), heic()]).defaultPrevented).toBe(true);

    // Disabled intake has no completion signal. Check for unexpected reads.
    await actStep();
    expect(sniff).not.toHaveBeenCalled();
    expect(read).not.toHaveBeenCalled();
    expect(status()).toBeNull();
    expect(previews()).toHaveLength(0);
  },
);

it.each(modes)(
  "disables the picker when stdin is closed in the %s composer",
  (mode) => {
    mount(mode, { ending: true });
    expect(attach().disabled).toBe(true);
    expect(picker().disabled).toBe(true);
  },
);

it("clears a refusal when switching controlled editors", async () => {
  const imageStore = createControlledImageStore();
  mount("controlled", { imageStore, imageKey: "first" });
  pick(heic());
  await actWaitFor("image attachment state", () => {
    expect(status()?.textContent).toContain("photo.heic");
  });

  mount("controlled", { imageStore, imageKey: "second" });
  expect(status()).toBeNull();
});

it("clears a refusal when resetting a controlled editor", async () => {
  mount("controlled", { composerResetToken: 1 });
  pick(heic());
  await actWaitFor("image attachment state", () => {
    expect(status()?.textContent).toContain("photo.heic");
  });

  mount("controlled", { composerResetToken: 2 });
  expect(status()).toBeNull();
});

it.each(modes)(
  "shows a HEIC chip for a drop in the %s composer",
  async (mode) => {
    mount(mode, { heicConversion: available });
    transfer("drop", [untypedHeic()]);

    await actWaitFor("image attachment state", () => {
      expect(chips()).toHaveLength(1);
      expect(chips()[0]?.textContent).toContain("HEIC");
      expect(chips()[0]?.textContent).toContain("IMG_0001.HEIC");
    });
    expect(previews()).toHaveLength(0);
    expect(container.querySelector(".attach-error")).toBeNull();
  },
);

it.each(
  modes.flatMap((mode) => ["", "image/heic"].map((type) => ({ mode, type }))),
)(
  "refuses HEIC with MIME '$type' when conversion is unavailable in the $mode composer",
  async ({ mode, type }) => {
    mount(mode, { heicConversion: unavailable });
    transfer("drop", [new File([heicBytes], "IMG_0001.HEIC", { type })]);

    await actWaitFor("image attachment state", () => {
      const error = container.querySelector(".attach-error")?.textContent;
      expect(error).toContain("IMG_0001.HEIC");
      expect(error).toContain(unavailable.reason);
    });
    expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
  },
);

it.each(modes)("previews an untyped PNG in the %s composer", async (mode) => {
  mount(mode);
  pick(
    new File(
      [new Uint8Array([0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10])],
      "untyped.bin",
    ),
  );

  await actWaitFor("image attachment state", () => {
    expect(previews()).toHaveLength(1);
    expect(previews()[0]?.getAttribute("src")).toMatch(
      /^data:image\/png;base64,/,
    );
  });
});

it.each(modes)(
  "refuses an unknown untyped file by name in the %s composer",
  async (mode) => {
    mount(mode, { heicConversion: available });
    pick(new File(["not an image"], "unknown.bin"));

    await actWaitFor("image attachment state", () => {
      expect(status()?.textContent).toContain("unknown.bin");
    });
    expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
  },
);

it.each(modes)(
  "keeps accepted images in batch order in the %s composer",
  async (mode) => {
    const reads = holdFullReads();
    mount(mode, { heicConversion: available });
    pick(
      new File(["image"], "a.png", { type: "image/png" }),
      untypedHeic("b.heic"),
      new File(["BM"], "c.bmp", { type: "image/bmp" }),
    );

    await actWaitFor("image attachment state", () => {
      expect(reads.pending.size).toBe(2);
    });
    await reads.finish("b.heic");
    // A partial batch has no observable completion before the remaining read.
    await actStep();
    expect(previews()).toHaveLength(0);
    expect(chips()).toHaveLength(0);
    expect(status()).toBeNull();
    await reads.finish("a.png");

    await actWaitFor("image attachment state", () => {
      const batch = container.querySelectorAll(".image-preview");
      expect(batch).toHaveLength(2);
      expect(batch[0]?.querySelector("img")?.getAttribute("src")).toMatch(
        /^data:image\/png;/,
      );
      expect(
        batch[1]?.querySelector(".image-preview-label")?.textContent,
      ).toContain("b.heic");
      expect(status()?.textContent).toContain("c.bmp");
    });
    expect(status()?.textContent).not.toMatch(/a\.png|b\.heic/);
  },
);

it.each(modes)(
  "pastes an untyped HEIC as a chip in the %s composer",
  async (mode) => {
    mount(mode, { heicConversion: available });
    expect(transfer("paste", [untypedHeic()]).defaultPrevented).toBe(true);

    await actWaitFor("image attachment state", () => {
      expect(chips()).toHaveLength(1);
      expect(chips()[0]?.textContent).toContain("HEIC");
    });
    expect(previews()).toHaveLength(0);
  },
);

it.each(modes)(
  "offers HEIC picker extensions only when available in the %s composer",
  (mode) => {
    mount(mode, { heicConversion: unavailable });
    expect(picker().accept.split(",")).toEqual(["image/*"]);

    mount(mode, { heicConversion: available });
    expect(picker().accept.split(",")).toEqual(["image/*", ".heic", ".heif"]);
  },
);

it.each(modes)(
  "discards a sniff result after the %s editor resets",
  async (mode) => {
    const oldFile = untypedHeic("old.heic");
    const sniff = imageSniff.sniffImageType;
    let release!: () => void;
    const pending = new Promise<void>((resolve) => {
      release = resolve;
    });
    const result = pending.then(() => sniff(oldFile));
    const delayedSniff = vi
      .spyOn(imageSniff, "sniffImageType")
      .mockReturnValueOnce(result);
    const imageStore = createControlledImageStore();
    const imageKey = "editor";
    const read = vi.spyOn(FileReader.prototype, "readAsDataURL");
    mount(mode, {
      composerResetToken: 1,
      heicConversion: available,
      imageStore,
      imageKey,
    });
    pick(oldFile);
    await actWaitFor("image attachment state", () => {
      expect(delayedSniff).toHaveBeenCalledWith(oldFile);
    });

    mount(mode, {
      composerResetToken: 2,
      sessionId: "new-session",
      heicConversion: available,
      imageStore,
      imageKey,
    });
    await act(async () => {
      release();
      expect(await result).toBe("image/heic");
    });
    expect(read).not.toHaveBeenCalled();
    if (mode === "controlled")
      expect(imageStore.entries.get(imageKey)?.images).toEqual([]);
    pick(untypedHeic("new.heic"));
    await actWaitFor("image attachment state", () => {
      expect(chips()).toHaveLength(1);
      expect(chips()[0]?.textContent).toContain("new.heic");
    });
    expect(read).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ name: "new.heic" }),
    );
    expect(status()).toBeNull();
  },
);

it.each(modes)(
  "uses the current converter status after sniffing in the %s composer",
  async (mode) => {
    let finish!: (type: "image/heic") => void;
    const pending = new Promise<"image/heic">((resolve) => {
      finish = resolve;
    });
    vi.spyOn(imageSniff, "sniffImageType").mockReturnValueOnce(pending);
    const photo = new File([heicBytes], "phone.heif", { type: "image/heif" });
    mount(mode, { heicConversion: available });
    pick(png(), photo);
    mount(mode, { heicConversion: unavailable });
    finish("image/heic");

    await actWaitFor("image attachment state", () => {
      expect(previews()).toHaveLength(1);
      const error = container.querySelector(".attach-error")?.textContent;
      expect(error).toContain(photo.name);
      expect(error).toContain(unavailable.reason);
    });
    expect(chips()).toHaveLength(0);
  },
);

it.each(["header", "full"] as const)(
  "keeps readable siblings when the %s read fails",
  async (stage) => {
    const unreadable = new File(["image"], "unreadable.png", {
      type: stage === "full" ? "image/png" : "",
    });
    if (stage === "header") {
      vi.spyOn(
        FileReader.prototype,
        "readAsArrayBuffer",
      ).mockImplementationOnce(function (this: FileReader) {
        this.dispatchEvent(new ProgressEvent("error"));
      });
    } else {
      vi.spyOn(FileReader.prototype, "readAsDataURL").mockImplementationOnce(
        function (this: FileReader) {
          this.dispatchEvent(new ProgressEvent("error"));
        },
      );
    }

    mount("ordinary");
    pick(unreadable, png());
    await actWaitFor("image attachment state", () => {
      expect(previews()).toHaveLength(1);
      expect(previews()[0]?.getAttribute("src")).toMatch(/^data:image\/png;/);
      expect(container.querySelector(".attach-error")?.textContent).toContain(
        "Could not read unreadable.png",
      );
    });
  },
);

it("reports a non-I/O exception instead of refusing the file", async () => {
  const failure = new TypeError("Unexpected reader invocation");
  vi.spyOn(FileReader.prototype, "readAsArrayBuffer").mockImplementationOnce(
    () => {
      throw failure;
    },
  );
  const report = vi
    .spyOn(globalThis, "queueMicrotask")
    .mockImplementationOnce(() => {});
  mount("ordinary", { heicConversion: available });
  pick(untypedHeic());

  await actWaitFor("image attachment state", () => {
    expect(report).toHaveBeenCalledOnce();
  });
  expect(() => {
    report.mock.calls[0]![0]();
  }).toThrow(new Error("Attachment intake failed", { cause: failure }));
  expect(status()).toBeNull();
  expect(chips()).toHaveLength(0);
});

it.each(
  modes.flatMap((mode) =>
    [true, false].map((availableAtStart) => ({ mode, availableAtStart })),
  ),
)(
  "uses publish-time status in the $mode composer (initially available: $availableAtStart)",
  async ({ mode, availableAtStart }) => {
    const reads = holdFullReads();
    const photo = untypedHeic();
    mount(mode, { heicConversion: availableAtStart ? available : unavailable });
    pick(png(), photo);
    await actWaitFor("image attachment state", () => {
      expect(reads.pending.has("photo.png")).toBe(true);
      expect(reads.pending.has(photo.name)).toBe(true);
    });
    await reads.finish(photo.name);

    mount(mode, { heicConversion: availableAtStart ? unavailable : available });
    await reads.finish("photo.png");

    await actWaitFor("image attachment state", () => {
      expect(previews()).toHaveLength(1);
      if (availableAtStart) {
        expect(chips()).toHaveLength(0);
        expect(status()?.textContent).toContain(photo.name);
        expect(status()?.textContent).toContain(unavailable.reason);
      } else {
        expect(chips()).toHaveLength(1);
        expect(status()).toBeNull();
      }
    });
  },
);

it.each(["before", "after"] as const)(
  "shows a controlled entry's refusal when the composer remounts %s the batch completes",
  async (remount) => {
    const reads = holdFullReads();
    const imageStore = createControlledImageStore();
    const imageKey = "draft-a";
    const photo = untypedHeic();
    let conversion: HeicConversionStatus = available;
    const mountEditor = () => {
      mount("controlled", {
        imageStore,
        imageKey,
        heicConversion: conversion,
        getHeicConversion: () => conversion,
      });
    };
    mountEditor();
    pick(png(), photo);
    await actWaitFor("image attachment state", () => {
      expect(reads.pending.size).toBe(2);
    });

    void act(() => {
      render(null, container);
    });
    conversion = unavailable;
    if (remount === "before") mountEditor();
    await reads.finish(photo.name);
    await reads.finish("photo.png");
    const entry = imageStore.entries.get(imageKey)!;
    await actWaitFor("image attachment state", () => {
      expect(entry.images.map(({ name }) => name)).toEqual(["photo.png"]);
      expect(entry.refusals.join(" ")).toContain(photo.name);
    });
    if (remount === "after") mountEditor();

    expect(previews()).toHaveLength(1);
    expect(chips()).toHaveLength(0);
    expect(status()?.textContent).toContain(photo.name);
    expect(status()?.textContent).toContain(unavailable.reason);
  },
);

it.each(modes)(
  "preserves the newest batch refusal in the %s composer",
  async (mode) => {
    const reads = holdFullReads();
    mount(mode);
    pick(png());
    pick(new File(["text"], "last.txt", { type: "text/plain" }));
    await actWaitFor("image attachment state", () => {
      expect(status()?.textContent).toContain("last.txt");
    });

    await reads.finish("photo.png");
    await actWaitFor("image attachment state", () => {
      expect(previews()).toHaveLength(1);
    });
    expect(status()?.textContent).toContain("last.txt");
  },
);

it.each(modes)(
  "keeps an older batch's refusal when a newer batch finishes first in the %s composer",
  async (mode) => {
    const reads = holdFullReads();
    mount(mode);
    pick(
      new File(["a"], "a.png", { type: "image/png" }),
      new File(["notes"], "notes.txt", { type: "text/plain" }),
    );
    pick(new File(["b"], "b.png", { type: "image/png" }));
    await actWaitFor("image attachment state", () => {
      expect(reads.pending.size).toBe(2);
    });
    await reads.finish("b.png");
    await actWaitFor("image attachment state", () => {
      expect(previews()).toHaveLength(1);
    });
    await reads.finish("a.png");
    await actWaitFor("image attachment state", () => {
      expect(previews()).toHaveLength(2);
    });
    expect(status()?.textContent).toContain("notes.txt");
  },
);

it.each(modes)(
  "clears the previous refusal when a new batch starts in the %s composer",
  async (mode) => {
    const reads = holdFullReads();
    mount(mode);
    pick(new File(["notes"], "notes.txt", { type: "text/plain" }));
    await actWaitFor("image attachment state", () => {
      expect(status()?.textContent).toContain("notes.txt");
    });
    pick(png());
    expect(status()).toBeNull();
    await actWaitFor("image attachment state", () => {
      expect(reads.pending.has("photo.png")).toBe(true);
    });
    await reads.finish("photo.png");
    await actWaitFor("image attachment state", () => {
      expect(previews()).toHaveLength(1);
    });
  },
);

it.each(["store reset", "editor reset", "retirement"] as const)(
  "discards old intake and accepts fresh files after %s",
  async (operation) => {
    const imageStore = createControlledImageStore();
    const imageKey = "editor";
    const options = { imageStore, imageKey, composerResetToken: 1 };
    const reads = holdFullReads();
    mount("controlled", { ...options, composerResetToken: 0 });
    mount("controlled", options);
    const detached = imageStore.entries.get(imageKey)!;
    pick(
      new File(["image"], "stale.png", { type: "image/png" }),
      new File(["text"], "stale.txt", { type: "text/plain" }),
    );
    await actWaitFor("image attachment state", () => {
      expect(reads.pending.has("stale.png")).toBe(true);
    });
    pick(heic());
    await actWaitFor("image attachment state", () => {
      expect(status()?.textContent).toContain("photo.heic");
    });

    if (operation === "store reset") {
      void act(() => {
        resetControlledImageStore(imageStore);
      });
    } else if (operation === "editor reset") {
      mount("controlled", { ...options, composerResetToken: 2 });
    } else {
      retireControlledImage(imageStore, imageKey);
      mount("controlled", options);
    }
    expect(status()).toBeNull();

    await reads.finish("stale.png");
    // The discarded batch has no completion signal, so check for unexpected publication.
    await actStep();
    expect(detached.images).toEqual([]);
    expect(detached.refusals).toEqual([]);
    expect(previews()).toHaveLength(0);
    expect(status()).toBeNull();

    pick(png(), new File(["text"], "notes.txt", { type: "text/plain" }));
    await actWaitFor("image attachment state", () => {
      expect(reads.pending.has("photo.png")).toBe(true);
    });
    await reads.finish("photo.png");
    await actWaitFor("image attachment state", () => {
      expect(previews()).toHaveLength(1);
    });
    expect(status()?.textContent).toContain("notes.txt");
    expect(
      imageStore.entries.get(imageKey)?.images.map(({ name }) => name),
    ).toEqual(["photo.png"]);
  },
);

it("keeps a switched-to owner's pending intake and refusals across different reset tokens", async () => {
  const imageStore = createControlledImageStore();
  const a = { imageStore, imageKey: "a", composerResetToken: 3 };
  const b = { imageStore, imageKey: "b", composerResetToken: 8 };
  const reads = holdFullReads();
  mount("controlled", a);
  pick(png(), new File(["text"], "bad-a.txt", { type: "text/plain" }));
  await actWaitFor("image attachment state", () => {
    expect(reads.pending.has("photo.png")).toBe(true);
  });
  mount("controlled", b);
  mount("controlled", a);
  await reads.finish("photo.png");
  await actWaitFor("image attachment state", () => {
    expect(status()?.textContent).toContain("bad-a.txt");
    expect(previews()).toHaveLength(1);
  });
});

it("keeps a published refusal when returning to its editor with a different reset token", async () => {
  const imageStore = createControlledImageStore();
  const a = { imageStore, imageKey: "a", composerResetToken: 3 };
  const b = { imageStore, imageKey: "b", composerResetToken: 8 };
  mount("controlled", a);
  pick(heic());
  await actWaitFor("image attachment state", () => {
    expect(status()?.textContent).toContain("photo.heic");
  });
  mount("controlled", b);
  expect(status()).toBeNull();
  mount("controlled", a);
  expect(status()?.textContent).toContain("photo.heic");
});
