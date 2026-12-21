// Shared synthetic task-list fixture. At 60K this retains the original payload.
export function makeCatalogFixture(count = 60000) {
  const buckets = [[], [], [], []];
  const archiveStart = Math.round((count * 28900) / 60000);
  const importStart = count - Math.round((count * 400) / 60000);
  const projects = ["frontend", "runtime", "cli", "storage"].map((name) => ({
    name,
    path: `/home/bench/work/acme-platform/${name}`,
    exists: true,
    virtual: false,
  }));
  const workspace = "platform";
  const secondWorkspace = "systems";
  const importCapabilities = {
    send: false,
    interrupt: false,
    stop: false,
    resume: false,
    fork: false,
    undo: false,
    edit_message: false,
    edit_raw_event: false,
    unsend: false,
    draft: false,
    configure: false,
    respond: false,
    approve_retry: false,
    manage: false,
    promote: true,
    ask_target: false,
    file_revert: false,
    background_tool_call: false,
  };
  const sessionCapabilities = {
    ...importCapabilities,
    send: true,
    interrupt: true,
    stop: true,
    resume: true,
    fork: true,
    undo: true,
    draft: true,
    configure: true,
    respond: true,
    approve_retry: true,
    manage: true,
    promote: false,
    ask_target: true,
  };
  for (let tid = 1; tid <= count; tid++) {
    const parent =
      tid <= 1600 || tid > importStart
        ? 0
        : tid <= archiveStart
          ? 1 + ((tid - 1601) % 1600)
          : 1 + ((tid - archiveStart - 1) % 1600);
    const project = projects[((parent || tid) - 1) % projects.length];
    const bucket =
      tid <= 1600
        ? 0
        : tid > archiveStart && tid <= importStart
          ? 3
          : parent <= 8 && parent
            ? 1
            : 2;
    const status =
      tid > importStart
        ? "importable"
        : tid % 31 === 0
          ? "failed"
          : tid % 11 === 0
            ? "pending"
            : "completed";
    buckets[bucket].push({
      tid,
      ...(tid <= 8 ? { alive: true } : {}),
      ...(status !== "pending" && status !== "importable"
        ? { resumable: true }
        : {}),
      ...(tid <= 8 ? { isProcessing: true, canKill: true } : {}),
      capabilities:
        status === "importable" ? importCapabilities : sessionCapabilities,
      title: `${["Review", "Investigate", "Implement", "Verify"][tid % 4]} ${project.name} regression in asynchronous task lifecycle (#${tid})`,
      workspace: projects.indexOf(project) < 2 ? workspace : secondWorkspace,
      project_path: project.path,
      ...(parent ? { parent_tid: parent } : {}),
      child_count: 0,
      ...(tid % 13 === 0
        ? { effective_cwd: `${project.path}/worktrees/${tid}` }
        : {}),
      ...(parent ? { relation_type: "spawned" } : {}),
      status,
      task_type: parent ? "quick_research" : "plan",
      agent_name: tid % 7 ? "codex" : "claude",
      driver: tid % 7 ? "codex" : "claude",
      ...(bucket === 3 ? { archived: true } : {}),
      ...(tid % 151 === 0
        ? {
            draft:
              "Follow up with the reproduction and confirm the failing case.",
          }
        : {}),
      last_active: 1700000000000 + tid * 195,
    });
  }
  for (const row of buckets.flat())
    if (row.parent_tid) buckets[0][row.parent_tid - 1].child_count++;
  for (const bucket of buckets)
    bucket.sort(
      (a, b) => (a.parent_tid ?? 0) - (b.parent_tid ?? 0) || a.tid - b.tid,
    );
  const rowsByTid = new Map(buckets.flat().map((row) => [row.tid, row]));
  function* packets(focus) {
    const closure = new Set();
    if (rowsByTid.has(focus)) {
      for (
        let row = rowsByTid.get(focus);
        row;
        row = rowsByTid.get(row.parent_tid)
      )
        closure.add(row.tid);
      for (const row of rowsByTid.values())
        if (row.parent_tid === focus) closure.add(row.tid);
    }
    for (const [index, bucket] of buckets.entries()) {
      const tasks =
        index === 0
          ? bucket.concat(
              [...closure]
                .map((tid) => rowsByTid.get(tid))
                .filter((row) => !bucket.includes(row)),
            )
          : bucket.filter(({ tid }) => !closure.has(tid));
      yield {
        count: tasks.length,
        payload: JSON.stringify({
          type: "tasks_list",
          complete: index === buckets.length - 1,
          ...(index === buckets.length - 1
            ? { catalog_rev: 0, catalog_epoch: "synthetic" }
            : {}),
          draft_images_seq: 0,
          tasks,
        }),
      };
    }
  }
  const workspaces = JSON.stringify({
    type: "workspaces_list",
    workspaces: [workspace, secondWorkspace].map((name, index) => ({
      name,
      projects: projects.slice(index * 2, index * 2 + 2),
      default_agent: "codex",
      default_task_type: "plan",
    })),
  });
  return { packets, rowsByTid, workspaces };
}
