import type { DiskUsageView } from "../generated/protocol";

export const diskUsageView: DiskUsageView = {
  total_bytes: -1536,
  task_bytes: -1536,
  temporary_bytes: 0,
  shared_temporary_bytes: null,
  task_dir: "/workspace/task",
  temporary_dir: "/workspace/temp",
  shared_tmp_dir: null,
  absent: ["temporary"],
  has_fork_worktree: true,
  candidate_count: 0,
  candidate_bytes: 0,
  unmeasured_count: 0,
  closure_count: 0,
  largest_closure: null,
  measured_at: 1700000000000,
};
