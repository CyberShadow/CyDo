/**
 * @vitest-environment jsdom
 * @vitest-environment-options { "pretendToBeVisual": true }
 */
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { render } from "preact";
import { act } from "preact/test-utils";
import { DevModeContext } from "../devMode";
import { createDraftImageUploads } from "../draftImageUploads";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import { InputBox } from "./InputBox";

vi.hoisted(() => {
  vi.stubGlobal("CSS", { supports: () => false });
});

const traceId = "2026-11-28T12:00:00-7-1234abcd";
const suggestions = ["Show a summary", "Run the tests"];
const chipText = suggestions[1]!;

describe("InputBox suggestion outcomes", () => {
  let container: HTMLDivElement;
  let draftStore: ReturnType<typeof createOrdinaryDraftStore>;
  const draftImageUploads = createDraftImageUploads(vi.fn());
  const onSend = vi.fn<(text: string) => boolean>(() => true);
  const onSuggestionOutcome = vi.fn();

  beforeEach(() => {
    container = document.createElement("div");
    document.body.appendChild(container);
    draftStore = createOrdinaryDraftStore();
    onSend.mockClear();
    onSuggestionOutcome.mockClear();
  });

  afterEach(async () => {
    await act(() => {
      render(null, container);
    });
    container.remove();
  });

  const mount = (
    devMode = true,
    chips = suggestions,
    shownTrace = traceId,
    disabled = false,
  ) =>
    act(() => {
      render(
        <DevModeContext.Provider value={devMode}>
          <InputBox
            heicConversion={{ available: false }}
            getHeicConversion={() => ({ available: false })}
            sessionId="suggestion-session"
            ordinaryDraftStore={draftStore}
            recoveredDrafts={[]}
            draftImageUploads={draftImageUploads}
            onSend={onSend}
            onInterrupt={() => {}}
            isProcessing={false}
            disabled={disabled}
            suggestions={chips}
            suggestionsTraceId={shownTrace}
            onSuggestionOutcome={onSuggestionOutcome}
          />
        </DevModeContext.Provider>,
        container,
      );
    });

  const chip = () =>
    container.querySelectorAll<HTMLButtonElement>(".btn-suggestion")[1]!;

  const enterText = (text: string, inputType = "insertText") =>
    act(() => {
      const textarea = container.querySelector("textarea")!;
      textarea.value = text;
      textarea.dispatchEvent(
        new InputEvent("input", { bubbles: true, inputType }),
      );
    });

  const send = () =>
    act(() => {
      container.querySelector<HTMLButtonElement>(".btn-send")!.click();
    });

  const shiftClick = () =>
    act(() => {
      chip().dispatchEvent(
        new MouseEvent("click", { bubbles: true, shiftKey: true }),
      );
    });

  function expectOutcome(index: number, action: string, text: string) {
    expect(onSend.mock.calls.map(([sent]) => sent)).toEqual([text]);
    expect(onSuggestionOutcome.mock.calls).toEqual([
      [traceId, index, action, text],
    ]);
  }

  it("keeps suggestion chips natively disabled while disconnected", async () => {
    await mount(true, suggestions, traceId, true);

    expect(container.querySelector("textarea")?.disabled).toBe(true);
    expect(chip().disabled).toBe(true);
  });

  it("reports an immediate chip send as click", async () => {
    await mount();
    await act(() => {
      chip().click();
    });

    expectOutcome(1, "click", chipText);
  });

  it("reports a shift-click send as fill with the edited text", async () => {
    await mount();
    await shiftClick();
    expect(onSend).not.toHaveBeenCalled();
    expect(onSuggestionOutcome).not.toHaveBeenCalled();

    await enterText("  Run the tests again  ");
    await send();

    expectOutcome(1, "fill", "Run the tests again");
  });

  const startChipDrag = () => {
    const source = chip();
    const transfer = { dropEffect: "none", setData: vi.fn() };
    source.dispatchEvent(
      Object.assign(new Event("dragstart", { bubbles: true }), {
        dataTransfer: transfer,
      }),
    );
    return (target: EventTarget, dropEffect: "copy" | "none") => {
      transfer.dropEffect = dropEffect;
      target.dispatchEvent(
        Object.assign(new Event("dragend", { bubbles: true }), {
          dataTransfer: transfer,
        }),
      );
    };
  };

  it("reports a chip inserted by dropping it into the composer", async () => {
    await mount();
    const source = chip();
    const endDrag = startChipDrag();
    await enterText(chipText, "insertFromDrop");
    expect(source.isConnected).toBe(false);
    endDrag(container.querySelector("textarea")!, "copy");
    await send();

    expectOutcome(1, "drag", chipText);
  });

  it("attributes a chip dropped after another tab changes the draft", async () => {
    await mount();
    const endDrag = startChipDrag();
    await act(() => {
      expect(
        draftStore.applyRemote("suggestion-session", {
          old_draft: "",
          new_draft: "Peer text ",
        }),
      ).toBe(true);
    });
    await mount(true, ["New option"], "2026-11-28T12:00:01-7-1234abcd");
    const text = "Peer text " + chipText;
    await enterText(text, "insertFromDrop");
    endDrag(container.querySelector("textarea")!, "copy");
    await send();

    expectOutcome(1, "drag", text);
  });

  it.each(["copy", "none"] as const)(
    "reports typing after a drag ends outside the composer with dropEffect %s",
    async (dropEffect) => {
      await mount();
      const source = chip();
      const endDrag = startChipDrag();
      endDrag(source, dropEffect);
      const refreshedTrace = "2026-11-28T12:00:01-7-1234abcd";
      await mount(true, ["New option"], refreshedTrace);
      await enterText("My own reply");
      await send();

      expect(onSuggestionOutcome).toHaveBeenCalledExactlyOnceWith(
        refreshedTrace,
        -1,
        "typed",
        "My own reply",
      );
    },
  );

  it("clears the pending chip before an unrelated drop into the composer", async () => {
    await mount();
    const source = chip();
    const endDrag = startChipDrag();
    endDrag(source, "none");
    await enterText("Unrelated dropped text", "insertFromDrop");
    await send();

    expectOutcome(-1, "typed", "Unrelated dropped text");
  });

  it("drops chip attribution when another tab replaces the draft", async () => {
    await mount();
    await shiftClick();
    const replacement = "Reply from another tab";
    await act(() => {
      expect(
        draftStore.applyRemote("suggestion-session", {
          old_draft: chipText,
          new_draft: replacement,
        }),
      ).toBe(true);
    });
    await enterText(replacement + " with a local edit");
    await send();

    expect(onSend.mock.calls.map(([sent]) => sent)).toEqual([
      replacement + " with a local edit",
    ]);
    expect(onSuggestionOutcome).not.toHaveBeenCalled();
  });

  it("keeps the trace from the start of composing when chips refresh", async () => {
    await mount();
    await enterText("My reply");
    await mount(true, ["New option"], "2026-11-28T12:00:01-7-1234abcd");
    await send();

    expectOutcome(-1, "typed", "My reply");
  });

  it("clears the chip origin when the draft is emptied", async () => {
    await mount();
    await shiftClick();
    await enterText("");
    await enterText("My reply");
    await send();

    expectOutcome(-1, "typed", "My reply");
  });

  it("sends a clicked chip without an outcome outside dev mode", async () => {
    await mount(false);
    await act(() => {
      chip().click();
    });

    expect(onSend.mock.calls.map(([sent]) => sent)).toEqual([chipText]);
    expect(onSuggestionOutcome).not.toHaveBeenCalled();
  });

  it("sends typed text without an outcome when no chips were shown", async () => {
    await mount(true, []);
    await enterText("My reply");
    await send();

    expect(onSend.mock.calls.map(([sent]) => sent)).toEqual(["My reply"]);
    expect(onSuggestionOutcome).not.toHaveBeenCalled();
  });
});
