/** @vitest-environment jsdom */

import { withTaskLinks } from "../test-support/taskLinks";

import { describe, expect, it, vi } from "vitest";
import { act } from "preact/test-utils";
import { OverlayProvider } from "../overlay";
import { ownedRoots } from "../test-support/preactAct";
import { deriveBandStatus, StatusBand } from "./StatusBand";
import { taskBarFixture } from "../testFixtures/taskBar";
import { SystemBanner } from "./SystemBanner";

describe("task lifecycle controls", () => {
  const roots = ownedRoots();
  const renderBanner = ({
    alive,
    canKill = false,
    ending = false,
    endRequested = false,
    ...handlers
  }: {
    alive: boolean;
    canKill?: boolean;
    ending?: boolean;
    endRequested?: boolean;
    onCloseStdin?: () => void;
    onKill?: Parameters<typeof SystemBanner>[0]["onKill"];
    onSetArchived?: () => void;
    killScope?: string;
  }) => {
    const root = roots.create();
    roots.render(
      withTaskLinks(
        <OverlayProvider>
          <SystemBanner
            tid={17}
            onKill={vi.fn()}
            onCloseStdin={() => {}}
            bar={{
              pane: "task",
              inputs: taskBarFixture({
                alive,
                canKill,
                ending,
                endRequested,
                stopRefusal: ending
                  ? "The session is already ending"
                  : undefined,
              }),
            }}
            {...handlers}
            connectionStatus="connected"
            tasksLoading={false}
            theme="dark"
            onToggleTheme={() => {}}
          />
        </OverlayProvider>,
      ),
      root,
    );
    return root;
  };

  it.each([
    [true, true, false, "Kill", "End"],
    [true, true, true, "Kill", "End"],
    [true, false, false, null, "End"],
    [true, false, true, null, "End"],
    [false, true, false, "Kill", null],
    [false, true, true, "Kill", "End"],
    [false, false, false, null, null],
    [false, false, true, null, "End"],
  ] as const)(
    "shows lifecycle actions for alive=%s, canKill=%s, ending=%s",
    (alive, canKill, ending, killLabel, endLabel) => {
      const root = renderBanner({ alive, canKill, ending });
      const kill = root.querySelector<HTMLButtonElement>(
        "button.btn-banner-stop",
      );
      expect(kill?.getAttribute("aria-label") ?? null).toBe(killLabel);
      expect(kill?.disabled).toBe(killLabel === null ? undefined : false);
      const end = root.querySelector<HTMLButtonElement>(".btn-banner-end");
      expect(end?.getAttribute("aria-label") ?? null).toBe(endLabel);
      if (endLabel) expect(end?.disabled).toBe(ending);
    },
  );

  it.each([
    [true, false, "End now", "Kill"],
    [true, true, "End now", "Kill"],
    [false, false, null, "Kill"],
  ] as const)(
    "shows held End controls for alive=%s, ending=%s",
    (alive, ending, endLabel, killLabel) => {
      const onCloseStdin = vi.fn();
      const root = renderBanner({
        alive,
        ending,
        endRequested: true,
        canKill: true,
        onCloseStdin,
      });
      const end = root.querySelector<HTMLButtonElement>(".btn-banner-end");
      expect(end?.getAttribute("aria-label") ?? null).toBe(endLabel);
      expect(
        root.querySelector(".btn-banner-stop")?.getAttribute("aria-label") ??
          null,
      ).toBe(killLabel);
      if (endLabel) {
        expect(end?.getAttribute("aria-pressed")).toBe("true");
        expect(end?.title).toBe(
          ending
            ? "The session is already ending"
            : "Ending when it finishes — click to end now (Ctrl+Shift+E)",
        );
        end?.click();
        expect(onCloseStdin).toHaveBeenCalledTimes(ending ? 0 : 1);
      }
    },
  );

  it("describes the first End as graceful", () => {
    const root = renderBanner({ alive: true });
    expect(
      root.querySelector<HTMLButtonElement>(".btn-banner-end")?.title,
    ).toContain("gracefully");
    expect(
      root.querySelector(".btn-banner-end")?.getAttribute("aria-pressed"),
    ).toBe("false");
  });

  it("keeps Kill actionable on a draining task snapshot", async () => {
    vi.stubGlobal("matchMedia", () => ({
      matches: false,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
    }));
    const onKill = vi.fn();
    const root = renderBanner({
      alive: false,
      canKill: true,
      ending: true,
      onKill,
      onSetArchived: vi.fn(),
    });
    await act(() => {
      root.querySelector<HTMLButtonElement>(".btn-banner-stop")!.click();
    });
    expect(onKill).not.toHaveBeenCalled();
    await act(() => {
      root
        .querySelector<HTMLButtonElement>(
          '[role="menuitem"][aria-label="Kill task"]',
        )!
        .click();
    });
    expect(onKill).toHaveBeenCalledExactlyOnceWith("task");
    expect(root.querySelector(".btn-banner-archive")).toBeNull();
  });

  it("uses the kill scope as the Kill button title", () => {
    const killScope = "SIGKILL the Codex app-server for task #17";
    const root = renderBanner({ alive: true, canKill: true, killScope });
    expect(root.querySelector(".btn-banner-stop")?.getAttribute("title")).toBe(
      killScope,
    );
  });
});

describe("ending status band", () => {
  const roots = ownedRoots();

  it.each([
    [true, true, "ending"],
    [true, false, "idle"],
    [false, true, "idle"],
    [false, false, "idle"],
  ] as const)("shows %s/%s as %s (alive/ending)", (alive, ending, status) => {
    const root = roots.create();
    roots.render(
      <StatusBand
        status={deriveBandStatus(
          null,
          false,
          false,
          ending,
          alive,
          false,
          false,
        )}
      />,
      root,
    );
    const band = root.querySelector(".status-band");
    expect(band?.getAttribute("data-status")).toBe(status);
    expect(band!.textContent).toBe("");
  });

  it.each([null, "Compacting context...", "requesting"])(
    "prioritizes ending over processing and session status %s",
    (sessionStatus) => {
      expect(
        deriveBandStatus(sessionStatus, true, true, true, true, false, false),
      ).toBe("ending");
    },
  );

  it.each([
    [true, false, "end-requested"],
    [true, true, "ending"],
    [false, false, "idle"],
  ] as const)(
    "shows an outstanding End request as %s/%s → %s (alive/ending)",
    (alive, ending, status) => {
      expect(
        deriveBandStatus(null, false, false, ending, alive, false, true),
      ).toBe(status);
    },
  );

  it.each([
    [true, false, "paused"],
    [false, false, "paused-no-process"],
    [true, true, "paused"],
  ] as const)(
    "shows a pause as %s/%s → %s (alive/end requested)",
    (alive, endRequested, status) => {
      expect(
        deriveBandStatus(null, false, false, false, alive, true, endRequested),
      ).toBe(status);
    },
  );
});
