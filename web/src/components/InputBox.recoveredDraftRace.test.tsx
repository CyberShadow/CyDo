import type { RecoveredDraft } from "../types";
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
  recoveredDrafts?: readonly RecoveredDraft[];
  onRecoveredDraftsConsumed?: (throughSeq: number) => void;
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
        return true;
      }}
      onInterrupt={() => {}}
      isProcessing={false}
      disabled={false}
      sessionId={options.sessionId ?? SESSION}
      tid={42}
      serverDraft={options.serverDraft}
      recoveredDrafts={options.recoveredDrafts ?? []}
      onRecoveredDraftsConsumed={options.onRecoveredDraftsConsumed}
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

  const mount = (
    recoveredDrafts?: readonly RecoveredDraft[],
    onSaveDraft?: MountOptions["onSaveDraft"],
  ) => {
    render(
      ordinaryInput(store, sent, { recoveredDrafts, onSaveDraft }),
      container,
    );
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

  it("prepends recovered text when recovery and input arrive in the same frame", () => {
    actSync(() => {
      mount();
    });
    actSync(() => {
      mount([{ seq: 1, text: RECOVERED }]);
      fill(textarea(), TYPED);
    });

    const combined = `${RECOVERED}\n\n${TYPED}`;
    expect(textarea().value).toBe(combined);
    expect(store.read(SESSION)).toBe(combined);
    actSync(() => {
      sendButton().click();
    });
    expect(sent).toEqual([combined]);
  });
  it("applies pending effects for overlapping recovery snapshots only once", () => {
    const first = { seq: 1, text: "FIRST" };
    const second = { seq: 2, text: "SECOND" };
    const typed = "Typed draft";
    const afterFirst = `FIRST\n\n${typed}`;
    const afterSecond = `SECOND\n\n${afterFirst}`;
    const acknowledged = vi.fn<(throughSeq: number) => void>();
    const snapshots: (string | undefined)[] = [];
    const display = (recoveredDrafts: readonly RecoveredDraft[]) => {
      render(
        ordinaryInput(store, sent, {
          recoveredDrafts,
          onRecoveredDraftsConsumed: (throughSeq) => {
            snapshots.push(store.read(SESSION));
            acknowledged(throughSeq);
          },
        }),
        container,
      );
    };

    actSync(() => {
      display([]);
      fill(textarea(), typed);
    });
    actSync(() => {
      display([first]);
      expect(acknowledged).not.toHaveBeenCalled();
      display([first, second]);
      expect(acknowledged.mock.calls).toEqual([[1]]);
    });
    expect(acknowledged.mock.calls).toEqual([[1], [2]]);
    expect(snapshots).toEqual([afterFirst, afterSecond]);
    expect(textarea().value).toBe(afterSecond);
    expect(store.read(SESSION)).toBe(afterSecond);

    actSync(() => {
      display([second]);
    });
    expect(textarea().value).toBe(afterSecond);
    expect(store.read(SESSION)).toBe(afterSecond);
  });

  it.each(["\r\n", "\r"])(
    "leaves the next edit's caret alone after stale recovery of a remote draft with %j",
    (lineEnding) => {
      const recovered = { seq: 1, text: RECOVERED };
      actSync(() => {
        mount([recovered], () => true);
      });
      const remote = `Remote${lineEnding}draft`;
      actSync(() => {
        mount();
        expect(
          store.applyRemote(SESSION, {
            old_draft: RECOVERED,
            new_draft: remote,
          }),
        ).toBe(true);
      });
      const input = textarea();
      expect(input.value).toBe("Remote\ndraft");
      input.focus();
      input.setSelectionRange(1, 1);

      actSync(() => {
        mount([recovered]);
      });
      expect(store.read(SESSION)).toBe(remote);
      expect(input.selectionStart).toBe(1);

      actSync(() => {
        input.value = "Remote!\ndraft";
        input.setSelectionRange(7, 7);
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(input.value).toBe("Remote!\ndraft");
      expect([input.selectionStart, input.selectionEnd]).toEqual([7, 7]);
    },
  );

  it.each(["", "FIRST"])("applies two queued recoveries over %j", (current) => {
    actSync(() => {
      mount();
    });
    actSync(() => {
      fill(textarea(), current);
    });
    actSync(() => {
      mount([
        { seq: 1, text: "FIRST" },
        { seq: 2, text: "SECOND" },
      ]);
    });
    expect(textarea().value).toBe("SECOND\n\nFIRST");
  });
  it("keeps the caret at the join when its leading whitespace is stripped", () => {
    actSync(() => {
      mount();
    });
    textarea().focus();
    actSync(() => {
      fill(textarea(), " \tDraft");
    });
    textarea().setSelectionRange(1, 1);
    actSync(() => {
      mount([{ seq: 1, text: "First" }]);
    });
    expect(textarea().value).toBe("First\n\nDraft");
    expect([textarea().selectionStart, textarea().selectionEnd]).toEqual([
      7, 7,
    ]);
  });

  it("leaves focus and native selection behavior alone for an unfocused draft", () => {
    actSync(() => {
      mount();
    });
    const button = container.appendChild(document.createElement("button"));
    button.focus();
    actSync(() => {
      fill(textarea(), "Draft");
    });
    textarea().setSelectionRange(1, 3);
    const setSelection = vi.spyOn(textarea(), "setSelectionRange");
    actSync(() => {
      mount([{ seq: 1, text: "First" }]);
    });
    expect(textarea().value).toBe("First\n\nDraft");
    expect(document.activeElement).toBe(button);
    expect(setSelection).not.toHaveBeenCalled();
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
      renderDraft({
        recoveredDrafts: [{ seq: 1, text: RECOVERED }],
        onSaveDraft: saveDraft,
      });
      advanceDraftTimer();

      expect(textarea().value).toBe(RECOVERED);
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith(RECOVERED, "recovery");
      expect(console.warn).not.toHaveBeenCalled();
    });

    it("saves an existing store recovery once across composer remounts", () => {
      store.ensure(SESSION, "");
      store.recover(SESSION, [{ seq: 1, text: RECOVERED }]);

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
      store.recover(SESSION, [{ seq: 1, text: "existing draft" }]);

      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect(textarea().value).toBe("existing draft");
      expect(saveDraft).not.toHaveBeenCalled();
    });

    it.each(["\r\n", "\r"])(
      "acknowledges matching recovery without saving a draft containing %j",
      (lineEnding) => {
        const serverDraft = `Existing${lineEnding}draft`;
        const acknowledged = vi.fn<(throughSeq: number) => void>();
        renderDraft({ serverDraft, onSaveDraft: saveDraft });
        renderDraft({
          serverDraft,
          recoveredDrafts: [{ seq: 1, text: "Existing\ndraft" }],
          onRecoveredDraftsConsumed: acknowledged,
          onSaveDraft: saveDraft,
        });
        advanceDraftTimer();

        expect(acknowledged).toHaveBeenCalledExactlyOnceWith(1);
        actSync(() => {
          expect(
            store.applyRemote(SESSION, {
              old_draft: serverDraft,
              new_draft: "peer",
            }),
          ).toBe(true);
        });
        expect(textarea().value).toBe("peer");
        expect(saveDraft).not.toHaveBeenCalled();
      },
    );

    it.each(["debounce", "unmount"])(
      "saves the latest edited recovery when a channel registers after %s",
      (flush) => {
        renderDraft({ recoveredDrafts: [{ seq: 1, text: RECOVERED }] });
        const edited = `${RECOVERED} with an edit`;
        actSync(() => {
          fill(textarea(), edited);
        });
        if (flush === "unmount") {
          actSync(() => {
            render(null, container);
          });
        } else {
          advanceDraftTimer();
        }

        renderDraft({ onSaveDraft: saveDraft });
        advanceDraftTimer();

        expect(textarea().value).toBe(edited);
        expect(saveDraft.mock.calls.map(([text]) => text)).toEqual([edited]);
      },
    );

    it("retries the latest edited recovery after the channel rejects its saves", () => {
      const unavailable = vi.fn(() => false);
      renderDraft({
        recoveredDrafts: [{ seq: 1, text: RECOVERED }],
        onSaveDraft: unavailable,
      });
      expect(unavailable).toHaveBeenCalledWith(RECOVERED, "recovery");

      const edited = `${RECOVERED} with an edit`;
      actSync(() => {
        fill(textarea(), edited);
      });
      advanceDraftTimer();
      expect(unavailable).toHaveBeenCalledWith(edited, "edit");

      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect(saveDraft.mock.calls.map(([text]) => text)).toEqual([edited]);
    });

    it("clears pending recovery after a debounced edit saves successfully", () => {
      const channel = vi.fn<
        (draft: string, trigger: DraftSaveTrigger) => boolean
      >(() => false);
      renderDraft({
        recoveredDrafts: [{ seq: 1, text: RECOVERED }],
        onSaveDraft: channel,
      });
      expect(channel).toHaveBeenCalledWith(RECOVERED, "recovery");

      const edited = `${RECOVERED} with an edit`;
      channel.mockReturnValue(true);
      actSync(() => {
        fill(textarea(), edited);
      });
      advanceDraftTimer();
      expect(channel.mock.calls).toEqual([
        [RECOVERED, "recovery"],
        [edited, "edit"],
      ]);

      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();
      expect(saveDraft).not.toHaveBeenCalled();
    });

    it("retries a cleared recovery after a failed save and a stale peer update", () => {
      const unavailable = vi.fn(() => false);
      renderDraft({
        serverDraft: "server text",
        recoveredDrafts: [{ seq: 1, text: RECOVERED }],
        onSaveDraft: unavailable,
      });
      expect(unavailable).toHaveBeenCalledExactlyOnceWith(
        `${RECOVERED}\n\nserver text`,
        "recovery",
      );

      actSync(() => {
        fill(textarea(), "");
      });
      advanceDraftTimer();
      expect(unavailable).toHaveBeenLastCalledWith("", "edit");

      actSync(() => {
        store.applyRemote(SESSION, {
          old_draft: "server text",
          new_draft: "peer text",
        });
      });
      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();

      expect.soft(textarea().value).toBe("");
      expect(saveDraft.mock.calls.map(([text]) => text)).toEqual([""]);
    });

    it.each([
      {
        update: "replacement",
        serverDraft: "shared",
        initialEdit: "shared edit",
        oldDraft: "shared",
        newDraft: "replacement",
      },
      {
        update: "replacement that changes only the raw line endings",
        serverDraft: "old",
        initialEdit: "line one\nline two",
        oldDraft: "line one\nline two",
        newDraft: "line one\r\nline two",
      },
      {
        update: "submit-clear or server acceptance clear",
        serverDraft: "old",
        initialEdit: "prompt",
        oldDraft: "prompt",
        newDraft: "",
      },
    ])(
      "cancels the pending edit save after a matching peer $update",
      ({ serverDraft, initialEdit, oldDraft, newDraft }) => {
        renderDraft({ serverDraft, onSaveDraft: saveDraft });
        actSync(() => {
          fill(textarea(), initialEdit);
        });
        if (initialEdit !== oldDraft) {
          actSync(() => {
            fill(textarea(), oldDraft);
          });
        }
        actSync(() => {
          expect(
            store.applyRemote(SESSION, {
              old_draft: oldDraft,
              new_draft: newDraft,
            }),
          ).toBe(true);
        });
        expect(store.read(SESSION)).toBe(newDraft);
        expect(textarea().value).toBe(newDraft.replace(/\r\n/g, "\n"));

        advanceDraftTimer();
        blurComposer();
        actSync(() => {
          window.dispatchEvent(new Event("pagehide"));
          render(null, container);
        });
        expect(saveDraft).not.toHaveBeenCalled();
      },
    );

    it("discharges a pending recovery when a matching peer clear is accepted", () => {
      const unavailable = vi.fn(() => false);
      const merged = `${RECOVERED}\n\nserver text`;
      renderDraft({
        serverDraft: "server text",
        recoveredDrafts: [{ seq: 1, text: RECOVERED }],
        onSaveDraft: unavailable,
      });
      expect(unavailable).toHaveBeenCalledExactlyOnceWith(merged, "recovery");

      actSync(() => {
        expect(
          store.applyRemote(SESSION, { old_draft: merged, new_draft: "" }),
        ).toBe(true);
      });
      expect(textarea().value).toBe("");

      renderDraft({ onSaveDraft: saveDraft });
      advanceDraftTimer();
      expect(saveDraft).not.toHaveBeenCalled();
    });

    it("accepts matching peer updates after an edit expires without a save channel", () => {
      renderDraft({ serverDraft: "original" });
      actSync(() => {
        fill(textarea(), "edited");
        vi.advanceTimersByTime(501);
      });
      renderDraft({ onSaveDraft: saveDraft });
      actSync(() => {
        vi.advanceTimersByTime(501);
      });
      expect(saveDraft).not.toHaveBeenCalled();

      actSync(() => {
        expect(
          store.applyRemote(SESSION, {
            old_draft: "edited",
            new_draft: "peer",
          }),
        ).toBe(true);
        expect(
          store.applyRemote(SESSION, { old_draft: "peer", new_draft: "" }),
        ).toBe(true);
      });
      expect(textarea().value).toBe("");
      expect(saveDraft).not.toHaveBeenCalled();
    });

    it("retries a recovery when a working save channel registers", () => {
      const unavailable = vi.fn(() => false);
      renderDraft({ onSaveDraft: unavailable });
      renderDraft({
        recoveredDrafts: [{ seq: 1, text: RECOVERED }],
        onSaveDraft: unavailable,
      });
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

  it("saves a recovery merged with typed input without a warning", () => {
    vi.useFakeTimers();
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const saveDraft = vi.fn(() => true);
    try {
      actSync(() => {
        render(
          ordinaryInput(store, sent, { onSaveDraft: saveDraft }),
          container,
        );
        fill(textarea(), TYPED);
      });
      actSync(() => {
        render(
          ordinaryInput(store, sent, {
            recoveredDrafts: [{ seq: 1, text: RECOVERED }],
            onSaveDraft: saveDraft,
          }),
          container,
        );
      });
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith(
        `${RECOVERED}\n\n${TYPED}`,
        "recovery",
      );

      actSync(() => {
        vi.advanceTimersByTime(500);
      });

      expect(saveDraft).toHaveBeenCalledTimes(1);
      expect(warn).not.toHaveBeenCalled();
    } finally {
      warn.mockRestore();
      vi.useRealTimers();
    }
  });

  it("saves typed input on blur after accepting an identical remote echo", () => {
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
