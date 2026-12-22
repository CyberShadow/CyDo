/** @vitest-environment jsdom */

import { createRef, type ComponentProps } from "preact";
import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import { createDraftImageUploads } from "../draftImageUploads";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import { ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { testTaskActionRefusals } from "../testFixtures/taskActionRefusals";
import { makeTaskState } from "../types";
import { TaskInputBox } from "./TaskInputBox";

const roots = ownedRoots();

function fixture() {
  const task = {
    ...makeTaskState(42),
    actionRefusals: testTaskActionRefusals,
    serverDraft: "Saved request",
  };
  const drafts = new Map<string, string>();
  const ordinaryDraftStore = createOrdinaryDraftStore(
    (uuid) => drafts.get(uuid),
    (uuid, text) => {
      drafts.set(uuid, text);
      ordinaryDraftStore.publish(uuid, false);
    },
  );
  const onSend = vi.fn(() => true);
  const onSaveDraft = vi.fn(() => true);
  const props: ComponentProps<typeof TaskInputBox> = {
    uuid: task.uuid,
    tid: task.tid!,
    heicConversion: { available: false },
    getHeicConversion: () => ({ available: false }),
    ordinaryDraftStore,
    draftImageUploads: createDraftImageUploads(vi.fn()),
    onSend,
    onSaveDraft,
  };
  return {
    props,
    task,
    tasks: new Map([[task.uuid, task]]),
    onSend,
    onSaveDraft,
  };
}

function typeIn(input: HTMLTextAreaElement, value: string) {
  return act(() => {
    input.value = value;
    input.dispatchEvent(new Event("input", { bubbles: true }));
  });
}

it("uses the task draft and routes autosave and Send to that task", async () => {
  const root = roots.create();
  const { props, task, tasks, onSend, onSaveDraft } = fixture();
  const inputRef = createRef<HTMLTextAreaElement>();
  roots.render(
    withTaskLinks(<TaskInputBox {...props} inputRef={inputRef} />, { tasks }),
    root,
  );

  const input = root.querySelector("textarea")!;
  expect(inputRef.current).toBe(input);
  expect(input.value).toBe(task.serverDraft);
  await typeIn(input, "Revised request");
  await act(() => {
    window.dispatchEvent(new Event("pagehide"));
  });
  expect(onSaveDraft).toHaveBeenCalledExactlyOnceWith(task.tid, "pagehide");

  await act(() => {
    root.querySelector<HTMLButtonElement>(".btn-send")!.click();
  });
  expect(onSend).toHaveBeenCalledExactlyOnceWith(
    task.uuid,
    "Revised request",
    [],
  );
});

it("shares edits in both directions between mounted composers for one task", async () => {
  const root = roots.create();
  const { props, tasks } = fixture();
  roots.render(
    withTaskLinks(
      <>
        <TaskInputBox {...props} />
        <TaskInputBox {...props} />
      </>,
      { tasks },
    ),
    root,
  );

  const inputs = root.querySelectorAll("textarea");
  expect(inputs).toHaveLength(2);
  const first = inputs[0]!;
  const second = inputs[1]!;
  await typeIn(first, "Edited in the task pane");
  expect(second.value).toBe("Edited in the task pane");
  await typeIn(second, "Edited in Settings");
  expect(first.value).toBe("Edited in Settings");
});
