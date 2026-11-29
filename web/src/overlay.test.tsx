/** @vitest-environment jsdom */

import { useLayoutEffect } from "preact/hooks";
import { expect, it } from "vitest";
import { OverlayProvider, useOverlay, useOverlayOpen } from "./overlay";
import { ownedRoots } from "./test-support/preactAct";

const roots = ownedRoots();

function RegisteredOverlay() {
  const ref = useOverlay();
  return <div ref={ref} />;
}

it("reports an open overlay until the last registered element unmounts", () => {
  const root = roots.create();
  let openDuringLayout: boolean | undefined;

  function Status() {
    const { overlayOpen, isOverlayOpen } = useOverlayOpen();
    useLayoutEffect(() => {
      // Capture the first layout read before the provider state update renders.
      openDuringLayout ??= isOverlayOpen();
    }, [isOverlayOpen]);
    return (
      <output>
        {String(overlayOpen)}:{String(isOverlayOpen())}
      </output>
    );
  }

  function renderOverlays(first: boolean, second: boolean) {
    roots.render(
      <OverlayProvider>
        <Status />
        {first && <RegisteredOverlay key="first" />}
        {second && <RegisteredOverlay key="second" />}
      </OverlayProvider>,
      root,
    );
    return root.querySelector("output")?.textContent;
  }

  expect(renderOverlays(true, false)).toBe("true:true");
  expect(openDuringLayout).toBe(true);
  expect(renderOverlays(true, true)).toBe("true:true");
  expect(renderOverlays(false, true)).toBe("true:true");
  expect(renderOverlays(false, false)).toBe("false:false");
});
