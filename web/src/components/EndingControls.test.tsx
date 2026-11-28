/** @vitest-environment jsdom */

import { describe, expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { deriveBandStatus, StatusBand } from "./StatusBand";
import { SystemBanner } from "./SystemBanner";

describe("task lifecycle controls", () => {
  const roots = ownedRoots();
  const renderBanner = (state: {
    alive: boolean;
    canKill?: boolean;
    ending?: boolean;
    killScope?: string;
  }) => {
    const root = roots.create();
    roots.render(
      <SystemBanner
        {...state}
        connectionStatus="connected"
        tasksLoading={false}
        theme="dark"
        onToggleTheme={() => {}}
      />,
      root,
    );
    return root;
  };

  it.each([
    [true, true, false, "Kill", "End"],
    [true, true, true, "Kill", null],
    [true, false, false, null, "End"],
    [true, false, true, null, null],
    [false, true, false, null, null],
    [false, true, true, null, null],
    [false, false, false, null, null],
    [false, false, true, null, null],
  ] as const)(
    "shows lifecycle actions for alive=%s, canKill=%s, ending=%s",
    (alive, canKill, ending, killLabel, endLabel) => {
      const root = renderBanner({ alive, canKill, ending });
      const kill = root.querySelector<HTMLButtonElement>(
        "button.btn-banner-stop",
      );
      expect(kill?.textContent ?? null).toBe(killLabel);
      expect(kill?.disabled).toBe(killLabel === null ? undefined : false);
      expect(root.querySelector(".btn-banner-end")?.textContent ?? null).toBe(
        endLabel,
      );
    },
  );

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
        status={deriveBandStatus(null, false, false, ending, alive)}
      />,
      root,
    );
    const band = root.querySelector(".status-band");
    expect(band?.getAttribute("data-status")).toBe(status);
    expect(band?.textContent).toBe("");
  });

  it.each([null, "Compacting context...", "requesting"])(
    "prioritizes ending over processing and session status %s",
    (sessionStatus) => {
      expect(deriveBandStatus(sessionStatus, true, true, true, true)).toBe(
        "ending",
      );
    },
  );
});
