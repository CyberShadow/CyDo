/**
 * @vitest-environment jsdom
 * @vitest-environment-options { "pretendToBeVisual": true }
 */
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { render } from "preact";
import { act } from "preact/test-utils";
import { actPoll, actStep } from "../test-support/preactAct";
import { waitFor } from "../test-support/waitFor";
import {
  createControlledImageStore,
  resetControlledImageStore,
} from "../controlledImageStore";
import { InputBox } from "./InputBox";
import {
  createDraftImageUploads,
  type DraftImageUploader,
} from "../draftImageUploads";
import type { DraftImage, DraftImageList } from "../protocol";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";

const animationFrames = vi.hoisted(() => {
  let nextId = 0;
  const callbacks = new Map<number, FrameRequestCallback>();

  vi.stubGlobal("CSS", { supports: () => false });

  vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
    const id = ++nextId;
    callbacks.set(id, callback);
    return id;
  });
  vi.stubGlobal("cancelAnimationFrame", (id: number) => {
    callbacks.delete(id);
  });

  return {
    get pending() {
      return callbacks.size > 0;
    },
    runFrame() {
      const pending = [...callbacks.keys()];
      const timestamp = performance.now();
      for (const id of pending) {
        const callback = callbacks.get(id);
        callbacks.delete(id);
        callback?.(timestamp);
      }
    },
  };
});

async function updateInput(update: () => void) {
  await act(update);
  await actPoll({
    description: "mocked animation frame queue to empty",
    ready: () => {
      if (!animationFrames.pending) return true;
      void act(() => {
        animationFrames.runFrame();
      });
      return !animationFrames.pending;
    },
  });
}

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

  const complete = (reader: FileReader) => {
    reader.onload?.({
      target: { result: "data:image/png;base64,aW1hZ2U=" },
    } as ProgressEvent<FileReader>);
  };

  const waitForRead = () =>
    actPoll({
      description: "image FileReader to start",
      ready: () => readers.length > 0,
    });

  return {
    waitForRead,
    async completeNext() {
      await waitForRead();
      await actStep(() => {
        complete(readers.shift()!);
      });
    },
    get pendingReads() {
      return readers.length;
    },
    restore() {
      for (const reader of readers.splice(0)) reader.onload = null;
      readAsDataURL.mockRestore();
    },
  };
}

describe("controlled InputBox", () => {
  let container: HTMLDivElement;
  let changes: string[];
  let submits: Array<readonly DraftImage[]>;

  const mount = (
    value: string,
    composerResetToken = 0,
    extras: Record<string, unknown> = {},
  ) => {
    void act(() => {
      render(
        <InputBox
          heicConversion={{ available: false }}
          getHeicConversion={() => ({ available: false })}
          mode="controlled"
          tid={42}
          value={value}
          onChange={(next) => {
            changes.push(next);
          }}
          onSubmit={(images) => {
            submits.push(images);
          }}
          composerResetToken={composerResetToken}
          interrupt={{ shown: false }}
          onInterrupt={() => {}}
          isProcessing={false}
          disabled={false}
          {...extras}
        />,
        container,
      );
    });
  };

  const textarea = () =>
    container.querySelector<HTMLTextAreaElement>("textarea")!;
  const send = () => container.querySelector<HTMLButtonElement>(".btn-send")!;

  beforeEach(() => {
    changes = [];
    submits = [];
    container = document.createElement("div");
    document.body.appendChild(container);
  });

  afterEach(async () => {
    await updateInput(() => {
      render(null, container);
    });
    container.remove();
  });

  it.each(["  \n ", "\u0085"])(
    "enables controlled Send for whitespace (%j)",
    async (text) => {
      mount(text);

      expect(send().disabled).toBe(false);
      await updateInput(() => {
        textarea().dispatchEvent(
          new KeyboardEvent("keydown", { key: "Enter", bubbles: true }),
        );
      });
      expect(submits).toEqual([[]]);
    },
  );

  it("allows U+FEFF alone as content on controlled Send", async () => {
    mount("\uFEFF");

    expect(send().disabled).toBe(false);
    await updateInput(() => {
      send().click();
    });
    expect(submits).toEqual([[]]);
  });

  it("renders the supplied value and emits the exact controlled edit", async () => {
    mount("first value");
    expect(textarea().value).toBe("first value");

    await updateInput(() => {
      textarea().value = "typed value";
      textarea().dispatchEvent(new Event("input", { bubbles: true }));
    });
    expect(changes).toEqual(["typed value"]);

    mount("server snapshot");
    expect(textarea().value).toBe("server snapshot");
  });

  it("uses the controlled value and reports edits through onChange", async () => {
    const read = vi.fn(() => "ordinary model text");
    const edit = vi.fn();
    const ordinaryDraftStore = createOrdinaryDraftStore(read, edit);
    mount("controlled text", 0, {
      sessionId: "ordinary-session",
      serverDraft: "ordinary server text",
      ordinaryDraftStore,
    });

    expect(textarea().value).toBe("controlled text");
    await updateInput(() => {
      textarea().value = "new controlled text";
      textarea().dispatchEvent(new Event("input", { bubbles: true }));
    });

    expect(changes).toEqual(["new controlled text"]);
    expect(read).not.toHaveBeenCalled();
    expect(edit).not.toHaveBeenCalled();
  });

  it("restores only the supplied snapshot after unmount and remount", () => {
    const ordinaryDraftStore = createOrdinaryDraftStore(() => "stale text");
    mount("slot snapshot", 0, { ordinaryDraftStore });
    void act(() => {
      render(null, container);
    });
    mount("slot snapshot", 0, { ordinaryDraftStore });

    expect(textarea().value).toBe("slot snapshot");
  });

  it("eagerly invalidates every controlled image store entry", () => {
    const store = createControlledImageStore();
    const receiveA = vi.fn(() => {
      expect(store.entries.has("project-a")).toBe(false);
      expect(store.entries.has("project-b")).toBe(false);
    });
    const receiveB = vi.fn(() => {
      expect(store.entries.has("project-a")).toBe(false);
      expect(store.entries.has("project-b")).toBe(false);
    });
    const entryA = {
      resetToken: 3,
      generation: 4,
      reading: new Set<symbol>(),
      images: [
        {
          id: "a",
          dataURL: "data:image/png;base64,YQ==",
          file: new Blob(["a"], { type: "image/png" }),
          name: "image.png",
          mediaType: "image/png",
        },
      ],
      refusals: ["x"],
      listeners: new Set([receiveA]),
    };
    const entryB = {
      resetToken: 7,
      generation: 8,
      reading: new Set<symbol>(),
      images: [
        {
          id: "b",
          dataURL: "data:image/png;base64,Yg==",
          file: new Blob(["b"], { type: "image/png" }),
          name: "image.png",
          mediaType: "image/png",
        },
      ],
      refusals: ["x"],
      listeners: new Set([receiveB]),
    };
    store.entries.set("project-a", entryA);
    store.entries.set("project-b", entryB);

    resetControlledImageStore(store);

    expect(store.entries.size).toBe(0);
    expect(entryA.images).toEqual([]);
    expect(entryA.refusals).toEqual([]);
    expect(entryB.images).toEqual([]);
    expect(entryB.refusals).toEqual([]);
    expect(entryA.generation).toBe(5);
    expect(entryB.generation).toBe(9);
    expect(receiveA).toHaveBeenCalledWith([], [], 5);
    expect(receiveB).toHaveBeenCalledWith([], [], 9);
    expect(entryA.listeners.size).toBe(0);
    expect(entryB.listeners.size).toBe(0);

    resetControlledImageStore(store);

    expect(store.entries.size).toBe(0);
    expect(entryA.generation).toBe(5);
    expect(entryB.generation).toBe(9);
  });

  it("retains controlled text and persisted previews until the draft resets", async () => {
    const image = { id: "stored", name: "image.png", media_type: "image/png" };
    const attachments = {
      tid: 71,
      serverDraftImages: { images: [image], seq: 1 },
    };
    mount("  send this  ", 0, attachments);
    expect(
      container.querySelector(".image-preview img")?.getAttribute("src"),
    ).toBe("/_/api/draft-image?tid=71&id=stored");

    await updateInput(() => {
      send().click();
    });
    expect(changes).toEqual([]);
    expect(submits).toEqual([[image]]);
    expect(textarea().value).toBe("  send this  ");

    mount("  send this  ", 0, {
      ...attachments,
      disabled: true,
    });
    expect(send().textContent).toBe("Send");
    expect(send().disabled).toBe(true);
    expect(container.querySelectorAll(".image-preview img")).toHaveLength(1);

    mount("", 1);
    expect(container.querySelectorAll(".image-preview img")).toHaveLength(0);
  });

  it("keeps Send disabled after an unbound image is ready", async () => {
    const imageReader = mockImageReader();
    try {
      mount("", 0, { tid: undefined });
      await updateInput(() => pasteImage(textarea()));
      await imageReader.completeNext();
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview img")).toHaveLength(
          1,
        );
      });
      expect(send().disabled).toBe(true);
    } finally {
      imageReader.restore();
    }
  });

  it("reports a staged image removal and replaces the intake token in one publication", async () => {
    const imageReader = mockImageReader();
    const store = createControlledImageStore();
    const onRemoveAttachment = vi.fn();
    const changes: Array<[number, number]> = [];
    store.onChange = (key) => {
      const entry = store.entries.get(key)!;
      changes.push([entry.reading.size, entry.images.length]);
    };
    try {
      mount("", 0, { imageStore: store, imageKey: "test", onRemoveAttachment });
      await updateInput(() => pasteImage(textarea()));
      expect(changes).toEqual([[1, 0]]);
      await imageReader.completeNext();
      expect(changes).toEqual([
        [1, 0],
        [0, 1],
      ]);
      await act(() => {
        container
          .querySelector<HTMLButtonElement>('[aria-label="Remove image"]')!
          .click();
      });
      expect(onRemoveAttachment).toHaveBeenCalledExactlyOnceWith(
        store.entries.get("test")!.images[0]!.id,
      );
    } finally {
      imageReader.restore();
    }
  });

  it("drops the read token when the composer generation changes mid-read", async () => {
    const imageReader = mockImageReader();
    const store = createControlledImageStore();
    const options = { imageStore: store, imageKey: "test" };
    try {
      mount("", 0, options);
      await updateInput(() => pasteImage(textarea()));
      const entry = store.entries.get("test")!;
      expect(entry.reading.size).toBe(1);
      mount("", 0, { ...options, disabled: true });
      await imageReader.completeNext();
      expect(entry.reading.size).toBe(0);
      expect(entry.images).toEqual([]);
    } finally {
      imageReader.restore();
    }
  });

  it("drops the read token when intake throws", async () => {
    const store = createControlledImageStore();
    const imageReader = mockImageReader();
    const failure = new Error("conversion status unavailable");
    const schedule = globalThis.queueMicrotask.bind(globalThis);
    let thrown: unknown;
    const microtask = vi
      .spyOn(globalThis, "queueMicrotask")
      .mockImplementation((callback) => {
        schedule(() => {
          try {
            callback();
          } catch (error) {
            if (!(error instanceof Error) || error.cause !== failure)
              throw error;
            thrown = error;
          }
        });
      });
    try {
      mount("", 0, {
        imageStore: store,
        imageKey: "test",
        getHeicConversion: () => {
          throw failure;
        },
      });
      await updateInput(() => pasteImage(textarea()));
      const entry = store.entries.get("test")!;
      expect(entry.reading.size).toBe(1);
      await imageReader.completeNext();
      expect(entry.reading.size).toBe(0);
      expect(entry.images).toEqual([]);
      expect(thrown).toMatchObject({
        message: "Attachment intake failed",
        cause: failure,
      });
    } finally {
      microtask.mockRestore();
      imageReader.restore();
    }
  });

  it.each(["uploading", "persisted"] as const)(
    "reports removal of a %s image",
    async (state) => {
      const uploads = createDraftImageUploads(
        vi.fn<DraftImageUploader>(() => new Promise(() => {})),
      );
      const onRemoveAttachment = vi.fn();
      const image = { id: "img", name: "photo.png", media_type: "image/png" };
      if (state === "uploading") {
        uploads.start(71, [
          {
            id: image.id,
            name: image.name,
            dataURL: "data:image/png;base64,aQ==",
            file: new Blob(["i"]),
            mediaType: image.media_type,
          },
        ]);
      }
      mount("", 0, {
        tid: 71,
        serverDraftImages: {
          images: state === "persisted" ? [image] : [],
          seq: 1,
        },
        draftImageUploads: uploads,
        onRemoveAttachment,
      });
      await act(() => {
        container
          .querySelector<HTMLButtonElement>('[aria-label="Remove image"]')!
          .click();
      });
      expect(onRemoveAttachment).toHaveBeenCalledExactlyOnceWith(image.id);
    },
  );

  it("rejects disabled image ingestion without carrying it into an enabled draft", async () => {
    const imageReader = mockImageReader();
    try {
      mount("", 0, { disabled: true });
      // This non-flaky negative check has no completion signal for disabled intake.
      await actStep(() => {
        pasteImage(textarea());
        dropImage(container.querySelector<HTMLElement>(".input-box")!);
      });

      expect(imageReader.pendingReads).toBe(0);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);

      mount("");

      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
      expect(send().disabled).toBe(true);

      await updateInput(() => {
        dropImage(container.querySelector<HTMLElement>(".input-box")!);
      });
      await imageReader.completeNext();
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });
      expect(send().disabled).toBe(true);
    } finally {
      imageReader.restore();
    }
  });

  it("does not carry an in-flight image across a controlled composer reset", async () => {
    const imageReader = mockImageReader();
    try {
      mount("draft A", 7);
      await updateInput(() => {
        pasteImage(textarea());
      });
      await imageReader.waitForRead();
      mount("", 8);
      // The stale local read has no completion signal. This checkpoint only checks for an unexpected update.
      await imageReader.completeNext();
      await actStep();

      expect(textarea().value).toBe("");
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
      expect(send().disabled).toBe(true);
      await updateInput(() => {
        send().click();
      });
      expect(submits).toEqual([]);
    } finally {
      imageReader.restore();
    }
  });

  it("invalidates in-flight images across controlled disabled intervals", async () => {
    const imageReader = mockImageReader();
    try {
      mount("", 0);
      await updateInput(() => {
        pasteImage(textarea());
      });
      await imageReader.waitForRead();
      mount("", 0, { disabled: true });
      await imageReader.completeNext();
      // This negative check has no completion signal for the discarded local read.
      await actStep();
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);

      mount("", 0);
      await updateInput(() => {
        pasteImage(textarea());
      });
      await imageReader.waitForRead();
      mount("", 0, { disabled: true });
      mount("", 0);
      await imageReader.completeNext();
      // This negative check has no completion signal for the discarded local read.
      await actStep();

      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
      expect(send().disabled).toBe(true);
      await updateInput(() => {
        send().click();
      });
      expect(submits).toEqual([]);
    } finally {
      imageReader.restore();
    }
  });

  it.each(["ordinary", "controlled"] as const)(
    "keeps a refused Interrupt visible in the %s composer",
    async (mode) => {
      const onInterrupt = vi.fn();
      const reason = "This task cannot be interrupted";
      const props = {
        isProcessing: true,
        interrupt: { shown: true, enabled: false, reason } as const,
        onInterrupt,
      };
      if (mode === "controlled") mount("Draft", 0, props);
      else
        await act(() => {
          render(
            <InputBox
              {...props}
              heicConversion={{ available: false }}
              getHeicConversion={() => ({ available: false })}
              onSend={vi.fn()}
              disabled={false}
              sessionId="ordinary"
              tid={42}
              ordinaryDraftStore={createOrdinaryDraftStore()}
              draftImageUploads={createDraftImageUploads(vi.fn())}
              onSaveDraft={vi.fn()}
            />,
            container,
          );
        });
      const button = container.querySelector<HTMLButtonElement>(".btn-stop");
      expect(button).toMatchObject({ disabled: true, title: reason });
      await act(() => {
        button!.click();
      });
      expect(onInterrupt).not.toHaveBeenCalled();
    },
  );

  it("blocks both Send and Enter when Send is refused", async () => {
    const reason = "Task is paused";
    const pressEnter = () =>
      updateInput(() => {
        textarea().dispatchEvent(
          new KeyboardEvent("keydown", {
            key: "Enter",
            bubbles: true,
            cancelable: true,
          }),
        );
      });

    mount("Draft", 0, { submitDisabled: true, sendRefusal: reason });
    expect(send()).toMatchObject({ disabled: true, title: reason });
    await pressEnter();
    expect(submits).toHaveLength(0);

    mount("Draft");
    expect(send().disabled).toBe(false);
    await pressEnter();
    expect(submits).toEqual([[]]);
  });

  it("sends an ordinary image-only message without saving draft text", async () => {
    const imageReader = mockImageReader();
    const onSend = vi.fn();
    const uploadDraftImage = vi.fn<DraftImageUploader>(
      (_tid, { id, name, mediaType }) =>
        Promise.resolve({
          image: { id, name, media_type: mediaType },
          seq: 1,
        }),
    );
    const draftImageUploads = createDraftImageUploads(uploadDraftImage);
    const ordinaryDraftStore = createOrdinaryDraftStore();
    const saveDraft = vi.fn(() => true);
    const renderOrdinary = (serverDraftImages: DraftImageList) => {
      render(
        <InputBox
          heicConversion={{ available: false }}
          getHeicConversion={() => ({ available: false })}
          onSend={onSend}
          interrupt={{ shown: false }}
          onInterrupt={() => {}}
          isProcessing={false}
          disabled={false}
          sessionId="ordinary-image-session"
          tid={42}
          ordinaryDraftStore={ordinaryDraftStore}
          serverDraftImages={serverDraftImages}
          draftImageUploads={draftImageUploads}
          onSaveDraft={saveDraft}
        />,
        container,
      );
    };
    try {
      await act(() => {
        renderOrdinary({ images: [], seq: 0 });
      });
      await updateInput(() => {
        pasteImage(textarea());
      });
      await imageReader.completeNext();
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });
      const [, { id, name, mediaType }] = uploadDraftImage.mock.calls[0]!;
      const images = [{ id, name, media_type: mediaType }];
      await act(() => {
        renderOrdinary({ images, seq: 1 });
      });
      await updateInput(() => {
        send().click();
      });
      expect(onSend).toHaveBeenCalledExactlyOnceWith("", images);
      expect(saveDraft).not.toHaveBeenCalled();
    } finally {
      imageReader.restore();
    }
  });

  it("keeps loaded and held images through controlled handoff rerenders", async () => {
    const imageReader = mockImageReader();
    try {
      mount("replacement B", 7);
      await updateInput(() => {
        pasteImage(textarea());
      });
      await imageReader.completeNext();
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });
      await updateInput(() => {
        pasteImage(textarea());
      });
      await imageReader.waitForRead();

      mount("replacement B", 7);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      await imageReader.completeNext();
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(2);
      });

      mount("replacement B", 8);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
    } finally {
      imageReader.restore();
    }
  });
});
