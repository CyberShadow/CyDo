/** @vitest-environment jsdom */

import type { ComponentProps } from "preact";
import { OverlayProvider } from "../overlay";
import { describe, expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { diskUsageView } from "../testFixtures/diskUsage";
import { TaskPanel } from "./TaskPanel";

const roots = ownedRoots();
const reading = { requestId: "reading", pending: false, queued: false };

function panel(props: Partial<ComponentProps<typeof TaskPanel>> = {}) {
  const root = roots.create();
  roots.render(
    <OverlayProvider>
      <TaskPanel
        panelRef={null}
        title="Example"
        titleDraft={null}
        titleSavePending={false}
        titleInputRef={null}
        onTitleDraftChange={() => {}}
        onClose={() => {}}
        mobileAction={null}
        onRequestCleanup={() => {}}
        canRequestCleanup
        {...props}
      />
    </OverlayProvider>,
    root,
  );
  const row = [...root.querySelectorAll("dt")].find(
    (term) => term.textContent === "Disk usage",
  )!.nextElementSibling!;
  return { row, button: row.querySelector<HTMLButtonElement>("button")! };
}

describe("task panel disk usage", () => {
  it("shows Measuring before the first reading", () => {
    const { row } = panel({ diskUsage: { ...reading, pending: true } });
    expect(row.textContent).toBe("Measuring…");
  });

  it("shows a signed total with a collapsed breakdown", () => {
    const { row } = panel({ diskUsage: { ...reading, view: diskUsageView } });
    const details = row.querySelector("details")!;
    expect(row.querySelector("span")?.textContent).toBe("-1.5 KiB");
    expect(details.open).toBe(false);
    expect(details.querySelector("summary")?.textContent).toBe("Breakdown");
    const temporary = details.querySelectorAll("tbody tr")[1]!;
    expect(temporary.querySelector("th")?.textContent).toContain(
      "Task temp · absent",
    );
    expect(temporary.querySelector("small")?.textContent).toBe(
      "/workspace/temp",
    );
    expect(temporary.querySelector("td")?.textContent).toBe("0 B");
    expect(details.textContent).toContain("Measured only while the task runs");
  });

  it("shows a measurement failure in the disk row", () => {
    const { row } = panel({ diskUsage: { ...reading, error: "Scan failed" } });
    expect(row.querySelector(".task-settings-note")?.textContent).toBe(
      "Scan failed",
    );
  });

  it("disables cleanup with a reason when paused", () => {
    const { button } = panel({
      diskUsage: { ...reading, view: diskUsageView },
      diskCleanupRefusal: "Task is paused",
      canRequestCleanup: false,
    });
    expect(button.disabled).toBe(true);
    expect(button.title).toBe("Task is paused");
  });

  it("shows a pending cleanup and its refusal from task state", () => {
    const diskUsage = { ...reading, view: diskUsageView };
    const pending = panel({ diskUsage, diskCleanup: { pending: true } });
    expect(pending.button.textContent).toBe("Requesting…");
    expect(pending.button.disabled).toBe(true);
    const refused = panel({
      diskUsage,
      diskCleanup: { pending: false, error: "Task is busy" },
    });
    expect(refused.button.textContent).toBe("Request cleanup");
    expect(refused.button.disabled).toBe(false);
    expect(refused.row.querySelector(".task-settings-note")?.textContent).toBe(
      "Task is busy",
    );
  });
});
