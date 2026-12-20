import type { TaskState } from "./types";

export type TaskRouteFields = Partial<
  Pick<TaskState, "workspace" | "projectPath" | "status">
>;

export type TaskHref = (
  id: string,
  task: TaskRouteFields | undefined,
) => string;

// URL construction/decoding for the `/<workspace>/<project>/...` route family.

import {
  workspaceRouteSegments,
  type QuestionEventRef,
} from "./generated/protocol";

export function parseQuestionEventQuery(
  search: string,
): QuestionEventRef | null {
  const params = new URLSearchParams(search);
  const [id, ...extraIds] = params.getAll("qid");
  const [event, ...extraEvents] = params.getAll("event");
  if (!id || !/^[1-9]\d*$/.test(id) || extraIds.length || extraEvents.length)
    return null;
  const qid = Number(id);
  if (qid > 2_147_483_647) return null;
  switch (event) {
    case "question_sent":
    case "question_received":
    case "answer_sent":
    case "answer_received":
      return { qid, event };
    default:
      return null;
  }
}

export function withQuestionEvent(href: string, ref: QuestionEventRef): string {
  const [path, query] = href.split("?");
  const params = new URLSearchParams(query);
  params.set("qid", String(ref.qid));
  params.set("event", ref.event);
  return `${path}?${params}`;
}

const { syntheticWorkspace, task, archive, importSessions } =
  workspaceRouteSegments;

// Keep project route encoding in sync with openRoutePath in source/cydo/cli/program.d.
export function encodeProjectName(projectName: string): string {
  return projectName.split("/").map(encodeURIComponent).join(":");
}

export function decodeProjectSegment(segment: string): string {
  return segment.split(":").map(decodePathSegment).join("/");
}

function decodePathSegment(segment: string): string {
  try {
    return decodeURIComponent(segment);
  } catch {
    return segment;
  }
}

/** Read task selection and project scope from the router's pathname. */
export function parseRoute(path: string): {
  workspace: string | null;
  project: string | null;
  tid: string | null;
} {
  const segments = path.split("/").filter(Boolean);
  const [first, second, third, fourth] = segments;
  if (first === task && second && segments.length === 2)
    return { workspace: null, project: null, tid: decodePathSegment(second) };
  if (first === archive && segments.length <= 2)
    return {
      workspace: null,
      project: null,
      tid: second ? `archive:${decodePathSegment(second)}` : "archive",
    };
  if (first === importSessions && segments.length === 1)
    return { workspace: null, project: null, tid: "import" };
  const scoped =
    segments.length === 2 ||
    (segments.length === 3 &&
      (third === archive || third === importSessions)) ||
    (segments.length === 4 &&
      (third === archive || third === task || third === "session"));
  if (!first || !second || !scoped)
    return { workspace: null, project: null, tid: null };

  const workspace =
    first === syntheticWorkspace ? "" : decodePathSegment(first);
  const project = decodeProjectSegment(second);
  if (third === archive)
    return {
      workspace,
      project,
      tid: fourth ? `archive:${decodePathSegment(fourth)}` : "archive",
    };
  if (third === importSessions) return { workspace, project, tid: "import" };
  return {
    workspace,
    project,
    tid:
      fourth && (third === task || third === "session")
        ? decodePathSegment(fourth)
        : null,
  };
}

export function buildProjectHref(
  workspace: string,
  projectName: string,
): string {
  return `/${encodeURIComponent(workspace) || syntheticWorkspace}/${encodeProjectName(projectName)}`;
}

export function buildScopedHref(
  workspace: string | null,
  projectName: string | null,
  suffix: string,
): string {
  if (workspace !== null && projectName) {
    return `${buildProjectHref(workspace, projectName)}${suffix}`;
  }
  return suffix;
}

export function taskPath(
  workspace: string | null,
  projectName: string | null,
  tid: number | string,
): string {
  return buildScopedHref(workspace, projectName, `/${task}/${tid}`);
}

export function routeHref({
  workspace,
  project,
  tid,
}: ReturnType<typeof parseRoute>): string {
  if (tid === null) return buildScopedHref(workspace, project, "") || "/";
  if (tid === "archive")
    return buildScopedHref(workspace, project, `/${archive}`);
  if (tid === "import")
    return buildScopedHref(workspace, project, `/${importSessions}`);
  if (tid.startsWith("archive:"))
    return buildScopedHref(
      workspace,
      project,
      `/${archive}/${tid.slice("archive:".length)}`,
    );
  return taskPath(workspace, project, tid);
}

/**
 * The path a task URL should be rewritten to, or null when the URL is already
 * canonical or the task's project cannot be resolved.
 */
export function canonicalTaskRedirect(args: {
  tid: number;
  taskWorkspace: string | null;
  taskProject: string | null;
  urlWorkspace: string | null;
  urlProject: string | null;
}): string | null {
  const { tid, taskWorkspace, taskProject, urlWorkspace, urlProject } = args;
  if (taskWorkspace === null || taskProject === null) return null;
  if (urlWorkspace === taskWorkspace && urlProject === taskProject) {
    return null;
  }
  return taskPath(taskWorkspace, taskProject, tid);
}

export function readBrowserRoute(): ReturnType<typeof parseRoute> {
  return parseRoute(location.pathname);
}

/** Convert a canonical numeric task ID to its TID. */
export function parseTaskId(id: string | null): number | null {
  if (id === null) return null;
  const n = parseInt(id, 10);
  return String(n) === id ? n : null;
}
