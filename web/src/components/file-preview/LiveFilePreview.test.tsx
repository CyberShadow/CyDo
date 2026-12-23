// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import "../../test-support/shikiFullTokenization";
import { heldResponse } from "../../test-support/heldResponse";
import {
  actPoll,
  actStep,
  ownedRoots,
  stepAfterReady,
} from "../../test-support/preactAct";
import { warmHighlighting } from "../../test-support/highlightWarmup";
import { LocalFileContext } from "../LocalFileContext";
import { LiveFilePreview } from "./LiveFilePreview";

describe("LiveFilePreview", () => {
  warmHighlighting("diff", "html", "markdown", "typescript", "xml");
  const roots = ownedRoots();
  let notifyIntersection: (entries: { isIntersecting: boolean }[]) => void;
  const observe = vi.fn();

  beforeEach(() => {
    observe.mockClear();
    vi.stubGlobal(
      "IntersectionObserver",
      class {
        constructor(callback: typeof notifyIntersection) {
          notifyIntersection = callback;
        }

        observe = observe;
        disconnect() {}
      },
    );
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  function stubFetch() {
    const fetchMock = vi.fn<typeof fetch>();
    vi.stubGlobal("fetch", fetchMock);
    return fetchMock;
  }

  async function mountPreview(
    path: string,
    withContext = true,
    linkImage = false,
  ) {
    const root = roots.create();
    await act(() => {
      roots.render(
        <LocalFileContext.Provider
          value={
            withContext
              ? {
                  tid: 7,
                  baseDir: null,
                  ancestorPaths: [],
                  openInFileViewer() {},
                }
              : null
          }
        >
          <LiveFilePreview path={path} linkImage={linkImage} />
        </LocalFileContext.Provider>,
        root,
      );
    });
    return root;
  }

  function reportIntersection(isIntersecting = true) {
    return act(() => {
      notifyIntersection([{ isIntersecting }]);
    });
  }

  it.each([
    ["/image.png", false],
    ["image.png", true],
  ] as const)(
    "does not observe or fetch %s with context=%s when live access is unavailable",
    async (path, withContext) => {
      const fetchMock = stubFetch();
      const root = await mountPreview(path, withContext);
      expect(root.childElementCount).toBe(0);
      expect(observe).not.toHaveBeenCalled();
      expect(fetchMock).not.toHaveBeenCalled();
    },
  );

  it("renders a PNG response inline as a data URL", async () => {
    const bytes = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);
    const response = new Response(bytes, {
      headers: { "Content-Type": "image/png" },
    });
    // FileReader in jsdom requires a Blob from its own realm.
    vi.spyOn(response, "blob").mockResolvedValue(
      new Blob([bytes], { type: "image/png" }),
    );
    const held = heldResponse(response);
    stubFetch().mockReturnValue(held.pending);

    const root = await mountPreview("/x/a.png");
    await reportIntersection();
    await held.deliver();
    await actPoll({
      description: "inline PNG preview",
      ready: () => root.querySelector("img.tool-result-image") !== null,
    });
    expect(
      root.querySelector("img.tool-result-image")?.getAttribute("src"),
    ).toBe("data:image/png;base64,iVBORw0KGgo=");
  });

  async function showUnread(path: string, headers: Record<string, string>) {
    const response = new Response(new Uint8Array([0xff]), { headers });
    const cancel = vi.spyOn(response.body!, "cancel");
    const reads = (["text", "blob", "arrayBuffer", "json"] as const).map(
      (method) => vi.spyOn(response, method),
    );
    const held = heldResponse(response);
    stubFetch().mockReturnValue(held.pending);
    const root = await mountPreview(path);
    await reportIntersection();
    await held.deliver();
    await actPoll({
      description: `preview of ${path}`,
      ready: () => !root.textContent.includes("Loading…"),
    });
    expect(cancel).toHaveBeenCalledOnce();
    for (const read of reads) expect(read).not.toHaveBeenCalled();
    return root;
  }

  it.each([
    ["video", "video/mp4", "/x/a.mp4", "tool-result-image"],
    ["audio", "audio/wav", "/x/a.wav", "live-file-audio"],
  ])(
    "plays %s from the versioned live-file URL",
    async (element, mediaType, path, className) => {
      const root = await showUnread(path, {
        "Content-Type": mediaType,
        ETag: '"sha256-abc"',
      });
      const player = root.querySelector(element)!;
      expect(player.getAttribute("src")).toBe(
        `/_/api/live-file?tid=7&path=${encodeURIComponent(path)}&version=%22sha256-abc%22`,
      );
      expect(player.getAttribute("preload")).toBe("metadata");
      expect(player.hasAttribute("controls")).toBe(true);
      expect(player.className).toBe(className);
    },
  );

  it("offers a download when the browser cannot play a file", async () => {
    const root = await showUnread("/x/a.mp4", {
      "Content-Type": "video/mp4",
      ETag: '"sha256-abc"',
    });
    await act(() => {
      root.querySelector("video")!.dispatchEvent(new Event("error"));
    });
    expect(root.querySelector("video")).toBeNull();
    expect(root.textContent).toContain("Cannot play this file in the browser");
    const link = root.querySelector("a")!;
    expect(link.getAttribute("href")).toBe(
      "/_/api/live-file?tid=7&path=%2Fx%2Fa.mp4",
    );
    expect(link.getAttribute("download")).toBe("a.mp4");
  });

  it.each([
    ["application/pdf", "/x/a.pdf", "PDF document, 2 MiB", "Open"],
    ["application/octet-stream", "/x/a.bin", "Binary file, 2 MiB", "Download"],
  ])(
    "describes a %s response and links to it",
    async (mediaType, path, label, action) => {
      const root = await showUnread(path, {
        "Content-Type": mediaType,
        "Content-Length": "2097152",
      });
      expect(root.textContent).toBe(`${label} ${action}`);
      const link = root.querySelector("a")!;
      expect(link.getAttribute("href")).toBe(
        `/_/api/live-file?tid=7&path=${encodeURIComponent(path)}`,
      );
      expect(link.getAttribute("target")).toBe(
        action === "Open" ? "_blank" : null,
      );
      expect(link.getAttribute("download")).toBe(
        action === "Download" ? "a.bin" : null,
      );
    },
  );

  it("omits an unknown size", async () => {
    const root = await showUnread("/x/a.bin", {
      "Content-Type": "application/octet-stream",
    });
    expect(root.textContent).toBe("Binary file Download");
  });

  it.each([404, 422])(
    "shows no player for a media file that answers %s",
    async (status) => {
      const held = heldResponse(new Response("gone", { status }));
      stubFetch().mockReturnValue(held.pending);
      const root = await mountPreview("/x/a.mp4");
      await reportIntersection();
      await held.deliver();
      await actPoll({
        description: "unavailable media file",
        ready: () => root.textContent.includes("Unavailable: gone"),
      });
      expect(root.querySelector("video")).toBeNull();
    },
  );

  it("renders HTML in the trusted wrapper and toggles to highlighted source", async () => {
    const source = "<h1>Local gallery</h1>";
    const held = heldResponse(new Response(source));
    const fetchMock = stubFetch().mockReturnValue(held.pending);
    const root = await mountPreview("/x/gallery.html");
    await reportIntersection();
    await held.deliver();
    const previewFrame = () => root.querySelector(".live-file-frame iframe");
    await actPoll({
      description: "HTML preview wrapper",
      ready: () => previewFrame() !== null,
    });
    expect(previewFrame()?.getAttribute("src")).toBe(
      "/_/preview?tid=7&path=%2Fx%2Fgallery.html",
    );
    expect(previewFrame()?.hasAttribute("sandbox")).toBe(false);
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(fetchMock.mock.calls[0]?.[0]).toBe(
      "/_/api/live-file?tid=7&path=%2Fx%2Fgallery.html",
    );

    await act(() => {
      root
        .querySelector<HTMLButtonElement>('button[title="Show source"]')!
        .click();
    });
    await actPoll({
      description: "highlighted HTML source",
      ready: () => root.querySelector("pre span[style*='color']") !== null,
    });
    expect(root.querySelector("pre")?.textContent).toBe(source);
    expect(previewFrame()).toBeNull();
  });

  it("links an inline SVG image to the trusted wrapper", async () => {
    const held = heldResponse(
      new Response('<svg xmlns="http://www.w3.org/2000/svg"></svg>'),
    );
    stubFetch().mockReturnValue(held.pending);
    const root = await mountPreview("/x/d.svg", true, true);
    await reportIntersection();
    await held.deliver();
    await actPoll(
      stepAfterReady({
        description: "linked SVG preview",
        ready: () => root.querySelector("a img") !== null,
      }),
    );
    const image = root.querySelector("a img");
    const link = image?.closest("a");
    expect(image?.getAttribute("src")).toMatch(/^data:image\/svg\+xml,/);
    expect(link?.getAttribute("href")).toBe(
      "/_/preview?tid=7&path=%2Fx%2Fd.svg",
    );
    expect(link?.target).toBe("_blank");
    expect(link?.rel).toBe("noopener noreferrer");
  });

  it("renders Markdown as a heading by default", async () => {
    const held = heldResponse(new Response("# Preview heading"));
    stubFetch().mockReturnValue(held.pending);
    const root = await mountPreview("/x/a.md");
    await reportIntersection();
    await held.deliver();
    await actPoll(
      stepAfterReady({
        description: "rendered Markdown heading",
        ready: () => root.querySelector("h1") !== null,
      }),
    );
    expect(root.querySelector("h1")?.textContent).toBe("Preview heading");
  });

  it("renders a Git patch as added and removed rows", async () => {
    const patch = [
      "diff --git a/example.txt b/example.txt",
      "--- a/example.txt",
      "+++ b/example.txt",
      "@@ -1 +1 @@",
      "-old value",
      "+new value",
      "",
    ].join("\n");
    const held = heldResponse(new Response(patch));
    stubFetch().mockReturnValue(held.pending);
    const root = await mountPreview("/x/a.diff");
    await reportIntersection();
    await held.deliver();
    await actPoll(
      stepAfterReady({
        description: "structured diff rows",
        ready: () => root.querySelector(".diff-added") !== null,
      }),
    );
    expect(root.querySelector(".diff-removed")?.textContent).toContain(
      "old value",
    );
    expect(root.querySelector(".diff-added")?.textContent).toContain(
      "new value",
    );
  });

  it("renders syntax-highlighted TypeScript source", async () => {
    const source = "const count: number = 7;";
    const held = heldResponse(new Response(source));
    stubFetch().mockReturnValue(held.pending);
    const root = await mountPreview("/x/a.ts");
    await reportIntersection();
    await held.deliver();
    await actPoll({
      description: "highlighted TypeScript source",
      ready: () => root.querySelector("pre span[style*='color']") !== null,
    });
    expect(root.querySelector("pre")?.textContent).toBe(source);
  });

  it("displays the response body when the file is unavailable", async () => {
    const held = heldResponse(new Response("gone", { status: 422 }));
    stubFetch().mockReturnValue(held.pending);
    const root = await mountPreview("/x/gallery.html");
    await reportIntersection();
    await held.deliver();
    await actPoll({
      description: "unavailable response reason",
      ready: () => root.textContent.includes("Unavailable: gone"),
    });
    expect(root.querySelector("iframe")).toBeNull();
  });

  it("displays an unavailable message when fetch rejects", async () => {
    stubFetch().mockRejectedValue(new Error("network offline"));
    const root = await mountPreview("/x/a.txt");
    await actStep(() => {
      notifyIntersection([{ isIntersecting: true }]);
    });
    await actPoll({
      description: "unavailable network error",
      ready: () => root.textContent.includes("Unavailable: network offline"),
    });
  });

  it("requests the file by task ID and encoded path", async () => {
    const fetchMock = stubFetch().mockReturnValue(new Promise(() => {}));
    await mountPreview("/x/a & b.txt");
    await reportIntersection();

    expect(fetchMock.mock.calls[0]?.[0]).toBe(
      "/_/api/live-file?tid=7&path=%2Fx%2Fa%20%26%20b.txt",
    );
  });

  it("fetches once when the preview first enters the viewport", async () => {
    const fetchMock = stubFetch().mockReturnValue(new Promise(() => {}));
    const root = await mountPreview("/x/a.txt");

    expect(root.textContent).toContain("Loading…");
    expect(observe).toHaveBeenCalledOnce();
    expect(fetchMock).not.toHaveBeenCalled();
    await reportIntersection(false);
    expect(fetchMock).not.toHaveBeenCalled();

    await reportIntersection();
    await reportIntersection();
    expect(fetchMock).toHaveBeenCalledOnce();
  });

  it("aborts an in-flight fetch when the preview unmounts", async () => {
    const fetchMock = stubFetch().mockReturnValue(new Promise(() => {}));
    const root = await mountPreview("/x/a.txt");
    await reportIntersection();

    const signal = fetchMock.mock.calls[0]?.[1]?.signal;
    expect(signal?.aborted).toBe(false);

    await act(() => {
      roots.render(null, root);
    });

    expect(signal?.aborted).toBe(true);
  });
});
