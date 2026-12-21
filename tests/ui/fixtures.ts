import type { DraftUpdatedMessage } from "../../web/src/protocol";
import { expect, type Locator, type Page } from "../harness-ui/fixtures";

export * from "../harness-ui/fixtures";

export function observeDraftUpdates(page: Page) {
  let connected = false;
  const drafts: Array<Pick<DraftUpdatedMessage, "tid" | "text">> = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/_/ws") return;
    socket.on("framereceived", ({ payload }) => {
      const frame = JSON.parse(payload.toString());
      if (frame.type === "agents_list") connected = true;
      if (frame.type === "draft_updated") drafts.push(frame);
    });
  });
  return {
    ready: () => expect.poll(() => connected).toBe(true),
    waitFor: (tid: number, draft: string) =>
      expect
        .poll(() =>
          drafts.some((frame) => frame.tid === tid && frame.text === draft),
        )
        .toBe(true),
  };
}

export async function openDraftObserver(page: Page) {
  const peer = await page.context().newPage();
  const updates = observeDraftUpdates(peer);
  await peer.goto(new URL("/", page.url()).href);
  await updates.ready();
  return { peer, waitFor: updates.waitFor };
}

export async function expectNativeIcons(scope: Locator) {
  const icons = await scope
    .locator(
      ":is(svg.action-icon, .action-icon > svg, .cydo-tool-logo > svg, " +
        ".tool-icon > svg, .sidebar-search-btn > svg, .btn-attach > svg, " +
        ".disclosure-icon > svg, .task-link-chevron > svg, .task-type-icon, " +
        ".relation-icon):visible",
    )
    .evaluateAll((elements) => {
      function resolvedTranslate(element: Element, translate: string) {
        const components: string[] = [];
        let depth = 0;
        let start = 0;
        for (let i = 0; i < translate.length; i++) {
          const character = translate[i];
          if (character === "(") depth++;
          if (character === ")") depth--;
          if (character === " " && depth === 0) {
            components.push(translate.slice(start, i));
            start = i + 1;
          }
        }
        components.push(translate.slice(start));
        const [x, y = "0px", z = "0px"] = components;

        // Chromium resolves percentages in the computed transform matrix
        // using this element's transform reference box.
        const style = (element as HTMLElement | SVGElement).style;
        const original = element.getAttribute("style");
        try {
          style.setProperty("transition", "none", "important");
          style.setProperty(
            "transform",
            `translate3d(${x}, ${y}, ${z})`,
            "important",
          );
          return getComputedStyle(element).transform;
        } finally {
          if (original === null) element.removeAttribute("style");
          else element.setAttribute("style", original);
        }
      }

      function translationOffsets(transform: string) {
        const { m41, m42, m43 } = new DOMMatrixReadOnly(transform);
        return [m41, m42, m43];
      }

      return elements
        .filter((element) => {
          const { animationName, maskImage } = getComputedStyle(element);
          return (
            element.checkVisibility({ checkOpacity: true }) &&
            !animationName.split(/,\s*/).includes("spin") &&
            (element instanceof SVGSVGElement || maskImage !== "none")
          );
        })
        .map((element) => {
          const { width, height, x, y } = element.getBoundingClientRect();
          const control = element.closest("button, a");
          const name = (control ?? element.parentElement!).outerHTML.split(
            ">",
          )[0];
          const translations = [];
          for (
            let ancestor: Element | null = element;
            ancestor;
            ancestor = ancestor.parentElement
          ) {
            const { transform, translate } = getComputedStyle(ancestor);
            const location = ancestor === element ? "icon" : "ancestor";
            if (transform !== "none") {
              translations.push({
                property: `${location} transform ${transform}`,
                offsets: translationOffsets(transform),
              });
            }
            if (translate !== "none") {
              translations.push({
                property: `${location} translate ${translate}`,
                offsets: translationOffsets(
                  resolvedTranslate(ancestor, translate),
                ),
              });
            }
          }
          if (!(element instanceof SVGSVGElement)) {
            return { name, width, height, translations };
          }

          const viewBox = element.viewBox.baseVal;
          const style = control?.computedStyleMap();
          // Typed OM preserves auto and percentage sizes instead of resolving
          // them to the current layout dimensions.
          const fixedSize =
            style?.get("width")?.toString().endsWith("px") &&
            style.get("height")?.toString().endsWith("px");
          const controlBox = fixedSize
            ? control!.getBoundingClientRect()
            : null;
          return {
            name,
            width,
            height,
            viewBox: { width: viewBox.width, height: viewBox.height },
            offsets: controlBox ? [x - controlBox.x, y - controlBox.y] : [],
            translations,
          };
        });
    });

  expect(icons.length, `${scope} visible icons`).toBeGreaterThan(0);
  for (const { name, width, height, viewBox, offsets, translations } of icons) {
    for (const { property, offsets } of translations) {
      expect(
        offsets.every(Number.isInteger),
        `${name} ${property} uses whole pixels`,
      ).toBe(true);
    }
    if (viewBox) {
      expect({ width, height }, `${name} rendered SVG size`).toEqual(viewBox);
      for (const offset of offsets) {
        expect(offset, `${name} offset within its control`).toBe(
          Math.round(offset),
        );
      }
    } else {
      expect(width, `${name} mask width`).toBe(Math.round(width));
      expect(height, `${name} mask height`).toBe(Math.round(height));
    }
  }
}
