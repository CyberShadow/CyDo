/**
 * @vitest-environment jsdom
 * @vitest-environment-options { "pretendToBeVisual": true }
 */
import { createDraftImageUploads } from "../draftImageUploads";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { options, render } from "preact";
import { act } from "preact/test-utils";
import type { DraftSaveTrigger } from "../connection";
import { InputBox } from "./InputBox";
import {
  createOrdinaryDraftStore,
  type OrdinaryDraftStore,
} from "../ordinaryDraftStore";

vi.hoisted(() => {
  vi.stubGlobal("CSS", { supports: () => false });
});

const SESSION = "session-uuid";
const RECOVERED = 'Please reply with "CODEX_ROLLBACK_DEAD"';
const TYPED =
  "Reply exactly with CODEX_FALLBACK_RESPONSE. CODEX_FALLBACK_PROMPT";

function actSync(update: () => void) {
  // Preact flushes synchronous callbacks before returning from act.
  void act(update);
}

// Keep assertions that previously ran after the render queue, but before
// paint, inside act so passive hydration cannot mask a missed store delivery.
function actBeforePaint(update: () => void, assert: () => void) {
  actSync(() => {
    // Preact calls this scheduler as a standalone function.
    // eslint-disable-next-line @typescript-eslint/unbound-method
    const schedule = options.debounceRendering;
    let drain = () => {};
    options.debounceRendering = (render) => {
      drain = render;
    };
    try {
      update();
      drain();
      assert();
    } finally {
      options.debounceRendering = schedule;
    }
  });
}

function fill(textarea: HTMLTextAreaElement, value: string) {
  textarea.value = value;
  textarea.dispatchEvent(new window.Event("input", { bubbles: true }));
}

interface MountOptions {
  sessionId?: string;
  serverDraft?: string;
  inputDraft?: string;
  onSaveDraft?: (draft: string, trigger: DraftSaveTrigger) => boolean;
}

const draftImageUploads = createDraftImageUploads(() => new Promise(() => {}));

function ordinaryInput(
  store: OrdinaryDraftStore,
  sent: string[],
  options: MountOptions = {},
) {
  return (
    <InputBox
      heicConversion={{ available: false }}
      getHeicConversion={() => ({ available: false })}
      onSend={(text) => {
        sent.push(text);
      }}
      onInterrupt={() => {}}
      isProcessing={false}
      disabled={false}
      sessionId={options.sessionId ?? SESSION}
      tid={42}
      serverDraft={options.serverDraft}
      inputDraft={options.inputDraft}
      onInputDraftConsumed={() => {}}
      ordinaryDraftStore={store}
      draftImageUploads={draftImageUploads}
      onSaveDraft={options.onSaveDraft}
    />
  );
}

describe("recovered input draft vs. a concurrently typed message", () => {
  let container: HTMLDivElement;
  let sent: string[];
  let store: OrdinaryDraftStore;

  const mount = (inputDraft?: string) => {
    render(ordinaryInput(store, sent, { inputDraft }), container);
  };
  const textarea = () =>
    container.querySelector<HTMLTextAreaElement>("textarea")!;
  const sendButton = () =>
    container.querySelector<HTMLButtonElement>(".btn-send")!;

  beforeEach(() => {
    store = createOrdinaryDraftStore();
    sent = [];
    container = document.createElement("div");
    document.body.appendChild(container);
  });

  afterEach(() => {
    actSync(() => {
      render(null, container);
    });
    container.remove();
  });

  it("keeps typed text when recovery and input arrive in the same frame", () => {
    actSync(() => {
      mount();
    });
    actSync(() => {
      mount(RECOVERED);
      fill(textarea(), TYPED);
    });

    expect(textarea().value).toBe(TYPED);
    expect(store.read(SESSION)).toBe(TYPED);
    actSync(() => {
      sendButton().click();
    });
    expect(sent).toEqual([TYPED]);
  });
});

describe("ordinary draft scalar delivery", () => {
  let container: HTMLDivElement;
  let sent: string[];
  let store: OrdinaryDraftStore;

  const mount = (serverDraft?: string, sessionId = SESSION) => {
    render(ordinaryInput(store, sent, { serverDraft, sessionId }), container);
  };
  const textarea = () =>
    container.querySelector<HTMLTextAreaElement>("textarea")!;
  const sendButton = () =>
    container.querySelector<HTMLButtonElement>(".btn-send")!;

  beforeEach(() => {
    store = createOrdinaryDraftStore();
    sent = [];
    container = document.createElement("div");
    document.body.appendChild(container);
  });

  afterEach(() => {
    actSync(() => {
      render(null, container);
    });
    container.remove();
  });

  it("invalidates a composer reset after layout but before passive effects", () => {
    vi.useFakeTimers();
    const saveDraft = vi.fn(() => true);
    try {
      actBeforePaint(
        () => {
          render(
            ordinaryInput(store, sent, {
              serverDraft: "draft before disconnect",
              onSaveDraft: saveDraft,
            }),
            container,
          );
          // Connection reset clears the store before Preact commits the unmount.
          store.clear();
        },
        () => {
          expect(store.read(SESSION)).toBeUndefined();
        },
      );
      actSync(() => {
        store.ensure(SESSION, "new connection's draft");
        window.dispatchEvent(new Event("pagehide"));
        vi.runAllTimers();
      });
      expect(saveDraft).not.toHaveBeenCalled();
      expect(store.read(SESSION)).toBe("new connection's draft");
    } finally {
      vi.useRealTimers();
    }
  });

  it("applies same-frame A to B to C transitions in order", () => {
    actBeforePaint(
      () => {
        mount("A");
        store.applyRemote(SESSION, { old_draft: "A", new_draft: "B" });
        store.applyRemote(SESSION, { old_draft: "B", new_draft: "C" });
      },
      () => {
        expect(store.read(SESSION)).toBe("C");
        expect(textarea().value).toBe("C");
      },
    );
  });

  it("applies a same-frame clear after an accepted peer update", () => {
    actBeforePaint(
      () => {
        mount("A");
        store.applyRemote(SESSION, { old_draft: "A", new_draft: "B" });
        store.applyRemote(SESSION, { old_draft: "B", new_draft: "" });
      },
      () => {
        expect(store.read(SESSION)).toBe("");
        expect(textarea().value).toBe("");
      },
    );
  });

  it("accepts sender-excluded non-contiguous compare-and-swap updates", () => {
    actBeforePaint(
      () => {
        mount("A");
        store.write(SESSION, "A");
        store.applyRemote(SESSION, { old_draft: "A", new_draft: "B" });
        store.write(SESSION, "B");
        store.applyRemote(SESSION, { old_draft: "B", new_draft: "C" });
      },
      () => {
        expect(textarea().value).toBe("C");
      },
    );
  });

  it("preserves a locally divergent draft", () => {
    actSync(() => {
      mount("server text");
      fill(textarea(), "local text");
    });
    actSync(() => {
      store.applyRemote(SESSION, {
        old_draft: "server text",
        new_draft: "peer text",
      });
    });

    expect(store.read(SESSION)).toBe("local text");
    expect(textarea().value).toBe("local text");
  });

  describe("saving ordinary drafts", () => {
    const saveDraft =
      vi.fn<(draft: string, trigger: DraftSaveTrigger) => boolean>();
    const renderDraft = (options: MountOptions) => {
      actSync(() => {
        render(ordinaryInput(store, sent, options), container);
      });
    };
    const advanceDraftTimer = () => {
      actSync(() => {
        vi.advanceTimersByTime(500);
      });
    };
    const blurComposer = () => {
      actSync(() => {
        textarea().focus();
        textarea().blur();
      });
    };

    beforeEach(() => {
      vi.useFakeTimers();
      saveDraft.mockReset().mockReturnValue(true);
      vi.spyOn(console, "warn").mockImplementation(() => {});
    });

    afterEach(() => {
      vi.restoreAllMocks();
      vi.useRealTimers();
    });

    it("does not save or warn on mount with unchanged text", () => {
      renderDraft({ serverDraft: "unchanged draft", onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect(textarea().value).toBe("unchanged draft");
      expect(saveDraft).not.toHaveBeenCalled();
      expect(console.warn).not.toHaveBeenCalled();
    });

    it("does not save unchanged text when saving becomes available", () => {
      renderDraft({ serverDraft: "unchanged draft" });
      renderDraft({ serverDraft: "unchanged draft", onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect(textarea().value).toBe("unchanged draft");
      expect(saveDraft).not.toHaveBeenCalled();
    });

    it("does not save unchanged text on blur", () => {
      renderDraft({ serverDraft: "unchanged draft", onSaveDraft: saveDraft });
      advanceDraftTimer();
      saveDraft.mockClear();

      blurComposer();
      advanceDraftTimer();

      expect(textarea().value).toBe("unchanged draft");
      expect(saveDraft).not.toHaveBeenCalled();
    });

    it("flushes a pending edit once on blur without warning", () => {
      renderDraft({ onSaveDraft: saveDraft });
      actSync(() => {
        fill(textarea(), "draft before blur");
      });
      expect(saveDraft).not.toHaveBeenCalled();

      blurComposer();
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith(
        "draft before blur",
        "blur",
      );
      advanceDraftTimer();

      expect(saveDraft).toHaveBeenCalledTimes(1);
      expect(console.warn).not.toHaveBeenCalled();
    });

    it("saves recovered input once when it reaches the mounted composer", () => {
      renderDraft({ onSaveDraft: saveDraft });
      renderDraft({ inputDraft: RECOVERED, onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect(textarea().value).toBe(RECOVERED);
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith(RECOVERED, "recovery");
      expect(console.warn).not.toHaveBeenCalled();
    });

    it("saves a store recovery delivered to the mounted composer once", () => {
      renderDraft({ onSaveDraft: saveDraft });
      actSync(() => {
        store.recover(SESSION, RECOVERED);
      });
      expect(textarea().value).toBe(RECOVERED);
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith(RECOVERED, "recovery");

      advanceDraftTimer();
      expect(saveDraft).toHaveBeenCalledTimes(1);
    });

    it("saves an existing store recovery once across composer remounts", () => {
      store.ensure(SESSION, "");
      store.recover(SESSION, RECOVERED);

      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();
      expect(textarea().value).toBe(RECOVERED);
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith(RECOVERED, "recovery");

      actSync(() => {
        render(null, container);
      });
      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect(textarea().value).toBe(RECOVERED);
      expect(saveDraft).toHaveBeenCalledTimes(1);
    });

    it("does not save when recovery leaves existing text unchanged", () => {
      store.ensure(SESSION, "existing draft");
      store.recover(SESSION, RECOVERED);

      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect(textarea().value).toBe("existing draft");
      expect(saveDraft).not.toHaveBeenCalled();
    });

    it("retries a recovery when a working save channel registers", () => {
      const unavailable = vi.fn(() => false);
      renderDraft({ onSaveDraft: unavailable });
      renderDraft({ inputDraft: RECOVERED, onSaveDraft: unavailable });
      advanceDraftTimer();

      expect(textarea().value).toBe(RECOVERED);
      expect(unavailable).toHaveBeenCalledExactlyOnceWith(
        RECOVERED,
        "recovery",
      );

      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect(saveDraft).toHaveBeenCalledExactlyOnceWith(RECOVERED, "recovery");
    });
  });

  it("saves typed input without a warning", () => {
    vi.useFakeTimers();
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const saveDraft = vi.fn(() => true);
    try {
      actSync(() => {
        render(
          ordinaryInput(store, sent, { onSaveDraft: saveDraft }),
          container,
        );
        fill(textarea(), "typed draft");
      });
      expect(saveDraft).not.toHaveBeenCalled();
      actSync(() => {
        vi.advanceTimersByTime(500);
      });

      expect(saveDraft).toHaveBeenCalledExactlyOnceWith("typed draft", "edit");
      expect(warn).not.toHaveBeenCalled();
    } finally {
      warn.mockRestore();
      vi.useRealTimers();
    }
  });

  it("saves typed input on blur without warning after an identical remote echo", () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const saveDraft = vi.fn(() => true);
    try {
      actSync(() => {
        render(
          ordinaryInput(store, sent, { onSaveDraft: saveDraft }),
          container,
        );
        textarea().focus();
        fill(textarea(), "typed draft");
      });
      actSync(() => {
        expect(
          store.applyRemote(SESSION, {
            old_draft: "typed draft",
            new_draft: "typed draft",
          }),
        ).toBe(true);
      });
      actSync(() => {
        textarea().blur();
      });

      expect(saveDraft).toHaveBeenCalledExactlyOnceWith("typed draft", "blur");
      expect(warn).not.toHaveBeenCalled();
    } finally {
      warn.mockRestore();
    }
  });

  it("labels a queued edit flushed when the composer unmounts", () => {
    const saveDraft = vi.fn(() => true);
    actSync(() => {
      render(ordinaryInput(store, sent, { onSaveDraft: saveDraft }), container);
      fill(textarea(), "draft before teardown");
      render(null, container);
    });
    expect(saveDraft).toHaveBeenCalledExactlyOnceWith(
      "draft before teardown",
      "unmount",
    );
  });

  it("flushes the current draft on pagehide", () => {
    const saveDraft = vi.fn(() => true);
    actSync(() => {
      render(
        ordinaryInput(store, sent, {
          onSaveDraft: saveDraft,
        }),
        container,
      );
    });
    actSync(() => {
      fill(textarea(), "draft typed before reload");
      window.dispatchEvent(new window.Event("pagehide"));
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith(
        "draft typed before reload",
        "pagehide",
      );
    });
  });

  it("does not resurrect a submitted draft on pagehide", () => {
    const saveDraft = vi.fn(() => true);
    actSync(() => {
      render(
        ordinaryInput(store, sent, {
          onSaveDraft: saveDraft,
        }),
        container,
      );
    });
    actSync(() => {
      fill(textarea(), "submitted draft");
    });
    actSync(() => {
      sendButton().click();
    });
    actSync(() => {
      window.dispatchEvent(new window.Event("pagehide"));
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith("", "submit-clear");
    });
  });

  it("preserves absent-composer compare-and-swap results across remount", () => {
    store.ensure("blank", "");
    store.ensure("equal", "A");
    store.ensure("divergent", "local");
    store.applyRemote("blank", { old_draft: "A", new_draft: "B" });
    store.applyRemote("equal", { old_draft: "A", new_draft: "B" });
    store.applyRemote("divergent", { old_draft: "A", new_draft: "B" });

    actSync(() => {
      mount(undefined, "blank");
      expect(textarea().value).toBe("B");
      render(null, container);
      mount(undefined, "equal");
      expect(textarea().value).toBe("B");
      render(null, container);
      mount(undefined, "divergent");
      expect(textarea().value).toBe("local");
    });
  });

  it("reflects controls before render, between render and layout, and after registration", () => {
    store.applyRemote("before", { old_draft: "A", new_draft: "B" });
    actSync(() => {
      mount(undefined, "before");
      expect(textarea().value).toBe("B");
      render(null, container);
    });

    const betweenStore = createOrdinaryDraftStore();
    actBeforePaint(
      () => {
        render(
          <>
            {ordinaryInput(betweenStore, sent, {
              sessionId: "between",
              serverDraft: "A",
            })}
            <RemoteUpdate
              store={betweenStore}
              sessionId="between"
              oldDraft="A"
              newDraft="B"
            />
          </>,
          container,
        );
      },
      () => {
        expect(textarea().value).toBe("B");
      },
    );

    actSync(() => {
      render(null, container);
    });
    const afterStore = createOrdinaryDraftStore();
    actBeforePaint(
      () => {
        render(
          ordinaryInput(afterStore, sent, {
            sessionId: "after",
            serverDraft: "A",
          }),
          container,
        );
        afterStore.applyRemote("after", { old_draft: "A", new_draft: "B" });
      },
      () => {
        expect(textarea().value).toBe("B");
      },
    );
  });
});

function RemoteUpdate({
  store,
  sessionId,
  oldDraft,
  newDraft,
}: {
  store: OrdinaryDraftStore;
  sessionId: string;
  oldDraft: string;
  newDraft: string;
}) {
  store.applyRemote(sessionId, { old_draft: oldDraft, new_draft: newDraft });
  return null;
}
