import { describe, expect, it } from "vitest";
import { taskLinkStatus } from "./taskProjections";
import { computeStatusClass } from "./taskStatus";
import { makeTaskState } from "./types";

describe("computeStatusClass", () => {
  it("maps sleeping tasks to sleeping", () => {
    expect(
      computeStatusClass({
        status: "sleeping",
        alive: false,
        resumable: false,
        isProcessing: false,
      }),
    ).toBe("sleeping");
  });

  it("keeps a waking task sleeping while its agent starts", () => {
    expect(
      computeStatusClass({
        status: "sleeping",
        alive: true,
        resumable: false,
        isProcessing: true,
      }),
    ).toBe("sleeping");
  });

  it("lets paused override sleeping", () => {
    expect(
      computeStatusClass({
        status: "sleeping",
        paused: true,
        alive: false,
        resumable: false,
        isProcessing: false,
      }),
    ).toBe("paused");
  });
});

describe("taskLinkStatus (sleeping)", () => {
  it("reports tone sleeping and label Sleeping", () => {
    expect(
      taskLinkStatus({
        ...makeTaskState(7),
        status: "sleeping",
        alive: false,
        resumable: false,
      }),
    ).toEqual({ tone: "sleeping", label: "Sleeping" });
  });
});
