import { expect, it } from "vitest";
import { classifyLinkTarget } from "./localFileLinks";

it.each(["/w", null])(
  "classifies a task link with base directory %s",
  (baseDir) => {
    expect(classifyLinkTarget("/task/123", baseDir)).toEqual({
      kind: "task",
      tid: 123,
    });
  },
);

it.each([
  ["/task/123/x", "/w", "/task/123/x"],
  ["/task/123#x", "/w", "/task/123"],
  ["/task/12a", "/w", "/task/12a"],
  ["/task/", "/w", "/task"],
  ["/tasks/12", "/w", "/tasks/12"],
  ["/w/task/12", "/w", "/w/task/12"],
  ["task/12", "/w", "/w/task/12"],
  ["file:///task/12", null, "/task/12"],
  ["/abs/a.png", null, "/abs/a.png"],
  ["rel/a.md", "/w", "/w/rel/a.md"],
  ["../x", "/w/docs", "/w/x"],
  ["./x", "/w", "/w/x"],
  ["../../x", "/w", "/x"],
  ["src/app.d:42", "/w", "/w/src/app.d"],
  ["app.d:42:7", "/w", "/w/app.d"],
  ["x.md#L12", "/w", "/w/x.md"],
  ["x.md#heading", "/w", "/w/x.md"],
  ["file:///tmp/a%20b.png", null, "/tmp/a b.png"],
  ["file://localhost/x", null, "/x"],
  ["/tmp/a b.png", null, "/tmp/a b.png"],
  ["/tmp/a%20b.png", null, "/tmp/a%20b.png"],
])("resolves %s with working directory %s to %s", (url, baseDir, path) => {
  expect(classifyLinkTarget(url, baseDir)).toEqual({ kind: "local", path });
});

it.each([
  "https://x/task/12",
  "https://example.org/x",
  "https://example.com:8080",
  "mailto:user@example.org",
])("keeps %s as a web destination", (url) => {
  expect(classifyLinkTarget(url, "/w")).toEqual({
    kind: "web",
    url: new URL(url).href,
  });
});

it.each([
  ["//example.org/x", "unsupported web destination"],
  ["tel:123", "unsupported URL scheme"],
  ["file://other/x", "file URL names another host"],
  ["file:///50%.png", "malformed file URL"],
  ["task/12", "relative path; the working directory is not known"],
  ["relative.md", "relative path; the working directory is not known"],
  ["", "empty path"],
])("reports %j as unresolved without a working directory", (url, reason) => {
  expect(classifyLinkTarget(url, null)).toEqual({ kind: "unresolved", reason });
});

it.each(["", "relative"])(
  "rejects a nonabsolute base directory %j",
  (baseDir) => {
    expect(() => classifyLinkTarget("notes.md", baseDir)).toThrow(
      "A local file base directory must be absolute",
    );
  },
);

it.each(["9007199254740993", "9".repeat(310)])(
  "treats an unsafe task ID %s as a local path",
  (digits) => {
    const path = `/task/${digits}`;
    expect(classifyLinkTarget(path, "/w")).toEqual({ kind: "local", path });
  },
);

it.each([
  ["9007199254740991", Number.MAX_SAFE_INTEGER],
  ["007", 7],
])("preserves the task ID for %s", (digits, tid) => {
  expect(classifyLinkTarget(`/task/${digits}`, "/w")).toEqual({
    kind: "task",
    tid,
  });
});

it.each([null, "/base"])(
  "classifies a fragment as inert with local base %s",
  (base) => {
    expect(classifyLinkTarget("#heading", base)).toEqual({
      kind: "unresolved",
      reason: "in-page anchor",
    });
  },
);

it("classifies a fragment as web under a web base", () => {
  expect(
    classifyLinkTarget("#heading", new URL("https://example.org/page")),
  ).toEqual({ kind: "web", url: "https://example.org/page#heading" });
});

it.each([
  ["x-git-object:9C1CB40D", "9c1cb40d"],
  ["X-Git-Object:abcd", "abcd"],
  [`x-git-object:${"a".repeat(64)}`, "a".repeat(64)],
])("uses the working directory for %s", (url, hash) => {
  expect(classifyLinkTarget(url, "/w")).toEqual({
    kind: "git-commit",
    hash,
    repositories: ["/w"],
    repositoryGiven: false,
  });
});

it.each([
  ["/r", ["/r"]],
  ["file:///r%20x", ["/r x"]],
  ["file://localhost/r", ["/r"]],
  ["../r", ["/r"]],
  ["/a&repository=/b&repository=/a", ["/a", "/b"]],
  ["/a+b", ["/a+b"]],
  ["/a&repository=https://h/r.git", ["/a"]],
])("resolves explicit git repositories %j", (query, repositories) => {
  expect(
    classifyLinkTarget(`x-git-object:abcd?repository=${query}`, "/w"),
  ).toEqual({
    kind: "git-commit",
    hash: "abcd",
    repositories,
    repositoryGiven: true,
  });
});

it.each([
  [
    "?repository=https://h/r.git",
    "/w",
    /https:\/\/h\/r\.git.*only local repositories/,
  ],
  ["?repository=host:r", "/w", /remote repository/],
  ["?repository=file://other/r", "/w", /remote repository/],
  [
    "?" +
      Array.from({ length: 9 }, (_, index) => `repository=/r${index}`).join(
        "&",
      ),
    "/w",
    /at most 8/,
  ],
  [`?repository=/${"é".repeat(2048)}`, "/w", /too long/],
  ["?type=commit", "/w", /not supported yet/],
  ["", null, /the working directory is not known/],
  ["?repository=r", null, /relative repository/],
  ["", new URL("https://h/"), /git objects resolve only in local documents/],
] as const)(
  "reports an unresolved git reference for suffix %j and base %s",
  (suffix, base, reason) => {
    const target = classifyLinkTarget(`x-git-object:abcd${suffix}`, base);
    expect(target.kind).toBe("unresolved");
    expect(target).toHaveProperty("reason", expect.stringMatching(reason));
  },
);
