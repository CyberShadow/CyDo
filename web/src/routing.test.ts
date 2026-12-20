import { parseQuestionEventQuery, withQuestionEvent } from "./routing";
import { describe, expect, it } from "vitest";
import {
  buildProjectHref,
  buildScopedHref,
  canonicalTaskRedirect,
  decodeProjectSegment,
  encodeProjectName,
  parseRoute,
  routeHref,
  taskPath,
} from "./routing";

describe("encodeProjectName", () => {
  it("replaces slashes with colons", () => {
    expect(encodeProjectName("a/b")).toBe("a:b");
  });
});

describe("decodeProjectSegment", () => {
  it("replaces colons with slashes", () => {
    expect(decodeProjectSegment("a:b")).toBe("a/b");
  });
});

describe("parseRoute", () => {
  const cases: [string, ReturnType<typeof parseRoute>][] = [
    ["/", { workspace: null, project: null, tid: null }],
    ["/task/32639", { workspace: null, project: null, tid: "32639" }],
    [
      "/cydo/cydo/task/32639",
      { workspace: "cydo", project: "cydo", tid: "32639" },
    ],
    [
      "/local/foo:bar/task/7",
      { workspace: "local", project: "foo/bar", tid: "7" },
    ],
    ["/archive", { workspace: null, project: null, tid: "archive" }],
    ["/archive/5", { workspace: null, project: null, tid: "archive:5" }],
    [
      "/cydo/cydo/archive",
      { workspace: "cydo", project: "cydo", tid: "archive" },
    ],
    [
      "/cydo/cydo/archive/9",
      { workspace: "cydo", project: "cydo", tid: "archive:9" },
    ],
    [
      "/cydo/cydo/import",
      { workspace: "cydo", project: "cydo", tid: "import" },
    ],
    [
      "/cydo/archive/task/5",
      { workspace: "cydo", project: "archive", tid: "5" },
    ],
    ["/cydo/import/task/5", { workspace: "cydo", project: "import", tid: "5" }],
    [
      "/local/foo%3Abar/session/abc%201/",
      { workspace: "local", project: "foo:bar", tid: "abc 1" },
    ],
    ["/local/project", { workspace: "local", project: "project", tid: null }],
    ["/local/project/unknown", { workspace: null, project: null, tid: null }],
    ["/import", { workspace: null, project: null, tid: "import" }],
  ];

  it.each(cases)("parses %s", (path, expected) => {
    expect(parseRoute(path)).toEqual(expected);
  });
});

describe("buildProjectHref", () => {
  it("builds a workspace/project href", () => {
    expect(buildProjectHref("ws", "a/b")).toBe("/ws/a:b");
  });

  it("round-trips an absolute project path in the empty workspace", () => {
    const project = "/outside/project";
    const origin = "https://cydo.example";
    const url = new URL(buildProjectHref("", project), origin);

    expect(url.origin).toBe(origin);
    expect(parseRoute(url.pathname)).toEqual({
      workspace: "",
      project,
      tid: null,
    });
  });
});

describe("taskPath", () => {
  it("builds a task href under the project", () => {
    expect(taskPath("ws", "a/b", 7)).toBe("/ws/a:b/task/7");
  });
});

describe("buildScopedHref", () => {
  it("keeps an unresolvable task at the unscoped /task/<tid> href", () => {
    const currentWorkspace = "current-workspace";
    const currentProject = "current-project";
    const href = buildScopedHref(null, null, "/task/32639");

    expect(href).toBe("/task/32639");
    expect(href).not.toContain(currentWorkspace);
    expect(href).not.toContain(currentProject);
  });

  it("scopes the suffix under the workspace/project href", () => {
    expect(buildScopedHref("ws", "p", "/archive")).toBe("/ws/p/archive");
  });

  it.each([
    ["/task/7", "7"],
    ["/archive", "archive"],
    ["/import", "import"],
  ])("round-trips %s under an absolute project path", (suffix, tid) => {
    const project = "/outside/project";
    const origin = "https://cydo.example";
    const url = new URL(buildScopedHref("", project, suffix), origin);

    expect(url.origin).toBe(origin);
    expect(parseRoute(url.pathname)).toEqual({ workspace: "", project, tid });
  });
});

describe("routeHref", () => {
  const routes = [
    { tid: null, suffix: "" },
    { tid: "7", suffix: "/task/7" },
    { tid: "archive", suffix: "/archive" },
    { tid: "archive:9", suffix: "/archive/9" },
    { tid: "import", suffix: "/import" },
  ];

  it.each(routes)(
    "preserves special characters through a URL with tid $tid",
    ({ tid, suffix }) => {
      const route = {
        workspace: "Work #?:%20",
        project: "/outside/Project #?:%2F%20 ",
        tid,
      };
      const href = routeHref(route);
      const url = new URL(href, "https://cydo.example");

      expect(href).toBe(
        `/Work%20%23%3F%3A%2520/:outside:Project%20%23%3F%3A%252F%2520%20${suffix}`,
      );
      expect(url.search).toBe("");
      expect(url.hash).toBe("");
      expect(parseRoute(url.pathname)).toEqual(route);
    },
  );

  it.each(routes)(
    "preserves ordinary route bytes with tid $tid",
    ({ tid, suffix }) => {
      expect(routeHref({ workspace: "ws", project: "a/b", tid })).toBe(
        `/ws/a:b${suffix}`,
      );
    },
  );
});

describe("canonicalTaskRedirect", () => {
  it("returns null when the URL is already canonical", () => {
    expect(
      canonicalTaskRedirect({
        tid: 7,
        taskWorkspace: "ws",
        taskProject: "proj",
        urlWorkspace: "ws",
        urlProject: "proj",
      }),
    ).toBeNull();
  });

  it("redirects a legacy /task/<tid> URL to the canonical path", () => {
    expect(
      canonicalTaskRedirect({
        tid: 7,
        taskWorkspace: "ws",
        taskProject: "proj",
        urlWorkspace: null,
        urlProject: null,
      }),
    ).toBe("/ws/proj/task/7");
  });

  it("redirects a URL naming the wrong scope to the correct path", () => {
    expect(
      canonicalTaskRedirect({
        tid: 7,
        taskWorkspace: "ws",
        taskProject: "proj",
        urlWorkspace: "bogus-ws",
        urlProject: "bogus-proj",
      }),
    ).toBe("/ws/proj/task/7");
  });

  it("returns null when the task's workspace cannot be resolved", () => {
    expect(
      canonicalTaskRedirect({
        tid: 7,
        taskWorkspace: null,
        taskProject: "proj",
        urlWorkspace: "ws",
        urlProject: "proj",
      }),
    ).toBeNull();
  });

  it("returns null when the task's project cannot be resolved", () => {
    expect(
      canonicalTaskRedirect({
        tid: 7,
        taskWorkspace: "ws",
        taskProject: null,
        urlWorkspace: "ws",
        urlProject: "proj",
      }),
    ).toBeNull();
  });

  it("returns null for a project name containing '/' whose URL segment is already decoded", () => {
    expect(
      canonicalTaskRedirect({
        tid: 7,
        taskWorkspace: "ws",
        taskProject: "a/b",
        urlWorkspace: "ws",
        urlProject: "a/b",
      }),
    ).toBeNull();
  });

  it("redirects a slash-separated scope to the distinct literal-colon scope", () => {
    expect(
      canonicalTaskRedirect({
        tid: 7,
        taskWorkspace: "ws",
        taskProject: "a:b",
        urlWorkspace: "ws",
        urlProject: "a/b",
      }),
    ).toBe("/ws/a%3Ab/task/7");
  });
});

describe("question event routes", () => {
  it.each([
    "question_sent",
    "question_received",
    "answer_sent",
    "answer_received",
  ] as const)("round-trips %s and preserves other parameters", (event) => {
    const href = withQuestionEvent("/ws/project/task/7?panel=open", {
      qid: 42,
      event,
    });
    const url = new URL(href, "https://example.test");
    expect(url.pathname).toBe("/ws/project/task/7");
    expect(url.searchParams.get("panel")).toBe("open");
    expect(parseQuestionEventQuery(url.search)).toEqual({ qid: 42, event });
  });

  it.each([
    "",
    "?qid=42",
    "?event=answer_sent",
    "?qid=0&event=answer_sent",
    "?qid=-1&event=answer_sent",
    "?qid=1.5&event=answer_sent",
    "?qid=2147483648&event=answer_sent",
    "?qid=42&event=unknown",
    "?qid=42&qid=7&event=answer_sent",
    "?qid=42&event=answer_sent&event=question_sent",
  ])("rejects malformed search %j", (search) => {
    expect(parseQuestionEventQuery(search)).toBeNull();
  });
});
