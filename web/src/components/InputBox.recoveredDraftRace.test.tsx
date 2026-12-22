/**
 * @vitest-environment jsdom
 * @vitest-environment-options { "pretendToBeVisual": true }
 */
import { prepend } from "../composerModel";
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

function draftModel() {
  const text = new Map<string, string>();
  const store = createOrdinaryDraftStore(
    (uuid) => text.get(uuid),
    (uuid, value) => {
      text.set(uuid, value);
      store.publish(uuid, false);
    },
  );
  function publish(uuid: string, value: string, prepended = false) {
    text.set(uuid, value);
    store.publish(uuid, prepended);
  }
  return {
    store,
    text,
    publish,
    addPrefix(prefix: string) {
      publish(SESSION, prepend(prefix, text.get(SESSION) ?? ""), true);
    },
  };
}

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
  onSaveDraft?: (trigger: DraftSaveTrigger) => boolean;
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
      interrupt={{ shown: false }}
      onInterrupt={() => {}}
      isProcessing={false}
      disabled={false}
      sessionId={options.sessionId ?? SESSION}
      tid={42}
      serverDraft={options.serverDraft}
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
  let model: ReturnType<typeof draftModel>;

  const mount = () => {
    render(ordinaryInput(store, sent), container);
  };
  const textarea = () =>
    container.querySelector<HTMLTextAreaElement>("textarea")!;
  const sendButton = () =>
    container.querySelector<HTMLButtonElement>(".btn-send")!;

  beforeEach(() => {
    model = draftModel();
    store = model.store;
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

  it.each(["  \n ", "\u0085"])(
    "enables ordinary Send for whitespace (%j)",
    (text) => {
      actSync(mount);
      actSync(() => {
        fill(textarea(), text);
      });

      expect(sendButton().disabled).toBe(false);
      actSync(() => {
        textarea().dispatchEvent(
          new KeyboardEvent("keydown", { key: "Enter", bubbles: true }),
        );
      });
      expect(sent).toEqual([text]);
    },
  );

  it("preserves U+FEFF alone as content on ordinary Send", () => {
    actSync(mount);
    actSync(() => {
      fill(textarea(), "\uFEFF");
    });

    expect(sendButton().disabled).toBe(false);
    actSync(() => {
      sendButton().click();
    });
    expect(sent).toEqual(["\uFEFF"]);
  });

  it("prepends recovered text when a model prepend follows input in the same frame", () => {
    actSync(() => {
      mount();
    });
    actSync(() => {
      fill(textarea(), TYPED);
      model.addPrefix(RECOVERED);
    });

    const combined = `${RECOVERED}\n\n${TYPED}`;
    expect(textarea().value).toBe(combined);
    expect(store.read(SESSION)).toBe(combined);
    actSync(() => {
      sendButton().click();
    });
    expect(sent).toEqual([combined]);
  });
  it.each(["\r\n", "\r"])(
    "leaves the next edit's caret alone after a replacement with %j",
    (lineEnding) => {
      actSync(mount);
      actSync(() => {
        model.publish(SESSION, `Remote${lineEnding}draft`);
      });
      const input = textarea();
      expect(input.value).toBe("Remote\ndraft");
      input.focus();
      input.setSelectionRange(1, 1);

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
      model.addPrefix("FIRST");
      model.addPrefix("SECOND");
    });
    expect(textarea().value).toBe(
      current.trim() ? "SECOND\n\nFIRST\n\nFIRST" : "SECOND\n\nFIRST",
    );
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
      model.addPrefix("First");
    });
    expect(textarea().value).toBe("First\n\nDraft");
    expect([textarea().selectionStart, textarea().selectionEnd]).toEqual([
      7, 7,
    ]);
  });

  it("keeps the caret inside leading whitespace after a whitespace-only return", () => {
    actSync(() => {
      mount();
    });
    textarea().focus();
    actSync(() => {
      fill(textarea(), " \tDraft");
    });
    textarea().setSelectionRange(1, 1);
    actSync(() => {
      model.publish(SESSION, " \n  \tDraft", true);
    });
    expect(textarea().value).toBe(" \n  \tDraft");
    expect([textarea().selectionStart, textarea().selectionEnd]).toEqual([
      4, 4,
    ]);
  });

  it.each([
    { draft: "\nDraft", caret: 0, prefix: "First", tail: "Draft", expected: 7 },
    {
      draft: "\n\ntail",
      caret: 1,
      prefix: "normal queued prompt",
      tail: "tail",
      expected: 22,
    },
  ])(
    "moves the caret past the separator after prepending $prefix",
    ({ draft, caret, prefix, tail, expected }) => {
      actSync(() => {
        mount();
      });
      textarea().focus();
      actSync(() => {
        fill(textarea(), draft);
      });
      textarea().setSelectionRange(caret, caret);
      actSync(() => {
        model.addPrefix(prefix);
      });
      expect(textarea().value).toBe(prefix + "\n\n" + tail);
      expect([textarea().selectionStart, textarea().selectionEnd]).toEqual([
        expected,
        expected,
      ]);
    },
  );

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
      model.addPrefix("First");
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
  let model: ReturnType<typeof draftModel>;

  const mount = (serverDraft?: string, sessionId = SESSION) => {
    render(ordinaryInput(store, sent, { serverDraft, sessionId }), container);
  };
  const textarea = () =>
    container.querySelector<HTMLTextAreaElement>("textarea")!;
  const sendButton = () =>
    container.querySelector<HTMLButtonElement>(".btn-send")!;

  beforeEach(() => {
    model = draftModel();
    store = model.store;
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
          fill(textarea(), "edit before disconnect");
          store.clear();
          model.text.clear();
        },
        () => {
          expect(store.read(SESSION)).toBeUndefined();
        },
      );
      actSync(() => {
        model.text.set(SESSION, "new connection's draft");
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
        model.publish(SESSION, "B");
        model.publish(SESSION, "C");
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
        model.publish(SESSION, "B");
        model.publish(SESSION, "");
      },
      () => {
        expect(store.read(SESSION)).toBe("");
        expect(textarea().value).toBe("");
      },
    );
  });

  describe("saving ordinary drafts", () => {
    const saveDraft = vi.fn<(trigger: DraftSaveTrigger) => boolean>();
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
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith("blur");
      advanceDraftTimer();

      expect(saveDraft).toHaveBeenCalledTimes(1);
      expect(console.warn).not.toHaveBeenCalled();
    });

    it.each(["replacement", ""])(
      "cancels the pending edit save when the model publishes %j",
      (next) => {
        renderDraft({ onSaveDraft: saveDraft });
        actSync(() => {
          fill(textarea(), "typed draft");
        });
        actSync(() => {
          model.publish(SESSION, next);
        });
        expect(textarea().value).toBe(next);

        advanceDraftTimer();
        blurComposer();
        actSync(() => {
          window.dispatchEvent(new Event("pagehide"));
          render(null, container);
        });
        expect(saveDraft).not.toHaveBeenCalled();
      },
    );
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

      expect(saveDraft).toHaveBeenCalledExactlyOnceWith("edit");
      expect(warn).not.toHaveBeenCalled();
    } finally {
      warn.mockRestore();
      vi.useRealTimers();
    }
  });

  it("saves typed input on blur after the model republishes the same text", () => {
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
        model.publish(SESSION, "typed draft");
      });
      actSync(() => {
        textarea().blur();
      });

      expect(saveDraft).toHaveBeenCalledExactlyOnceWith("blur");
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
    expect(saveDraft).toHaveBeenCalledExactlyOnceWith("unmount");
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
      expect(saveDraft).toHaveBeenCalledExactlyOnceWith("pagehide");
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
      expect(saveDraft).not.toHaveBeenCalled();
    });
  });

  it("reflects controls before render, between render and layout, and after registration", () => {
    model.publish("before", "B");
    actSync(() => {
      mount(undefined, "before");
      expect(textarea().value).toBe("B");
      render(null, container);
    });

    const between = draftModel();
    actBeforePaint(
      () => {
        render(
          <>
            {ordinaryInput(between.store, sent, {
              sessionId: "between",
              serverDraft: "A",
            })}
            <RemoteUpdate
              publish={() => {
                between.publish("between", "B");
              }}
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
    const after = draftModel();
    actBeforePaint(
      () => {
        render(
          ordinaryInput(after.store, sent, {
            sessionId: "after",
            serverDraft: "A",
          }),
          container,
        );
        after.publish("after", "B");
      },
      () => {
        expect(textarea().value).toBe("B");
      },
    );
  });
});

function RemoteUpdate({ publish }: { publish: () => void }) {
  publish();
  return null;
}
