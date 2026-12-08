import { expect, it } from "vitest";
import { dispatchServerFrame } from "./frameDispatch";

it.each([{}, { base: -1 }, { base: 3 }, { base: "1" }])(
  "rejects a missing or invalid receipt base (%j)",
  (reference) => {
    expect(() => {
      dispatchServerFrame(
        {
          tid: 1,
          seq: 3,
          unconfirmedUserEvent: {},
          browser_nonce: "browser",
          ...reference,
        },
        {
          onTaskMessage: null,
          onHistoryBoundaryReplaced: null,
          onUnconfirmedUserMessage: null,
          onControlMessage: null,
          reportClientError: (message) => {
            throw new Error(message);
          },
        },
      );
    }).toThrow(/history base/);
  },
);
