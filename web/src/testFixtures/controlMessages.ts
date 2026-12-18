import type { TaskSnapshotFixture } from "../test-support/taskSnapshots";
import type {
  AgentInfoEntry,
  TaskCreatedMessage,
  DraftUpdatedMessage,
} from "../protocol";
import { testTaskCapabilities } from "./taskCapabilities";

export function agentInfoEntry(
  entry: Pick<AgentInfoEntry, "name" | "driver" | "availability"> &
    Partial<AgentInfoEntry>,
): AgentInfoEntry {
  return {
    display_name: "",
    supports_effort: false,
    supports_live_model_change: false,
    supports_steering: false,
    models: [],
    pool_members: [],
    hidden: false,
    ...entry,
  };
}

export function taskListEntry(
  entry: Pick<TaskSnapshotFixture, "tid"> & Partial<TaskSnapshotFixture>,
): TaskSnapshotFixture {
  return {
    alive: false,
    ...(entry.alive ? { input_state: "ready" } : {}),
    resumable: false,
    browse_only: false,
    agent_bound: false,
    isProcessing: false,
    ending: false,
    end_requested: false,
    canKill: entry.alive ?? false,
    killScope: null,
    paused: false,
    pause_unavailable: null,
    needsAttention: false,
    hasPendingQuestion: false,
    notificationBody: "",
    title: "",
    workspace: "",
    project_path: "",
    parent_tid: 0,
    child_count: 0,
    relation_type: "",
    creator_tid: 0,
    status: entry.alive ? "active" : entry.resumable ? "completed" : "pending",
    task_type: "",
    entry_point: "",
    agent_name: "",
    agent_session_id: "",
    driver: null,
    runtime_driver: null,
    usage_agent: "",
    archived: false,
    archiving: false,
    draft: "",
    draft_rev: 0,
    outbox: [],
    draft_images: { images: [], seq: 0 },
    error: "",
    created_at: 0,
    last_active: 0,
    overrides: {},
    capabilities: testTaskCapabilities,
    resource_id: "",
    resource_missing: false,
    tool_use_id: "",
    ...entry,
  };
}

export function taskCreatedMessage(
  entry: Pick<TaskCreatedMessage, "tid"> &
    Partial<Omit<TaskCreatedMessage, "type">>,
): TaskCreatedMessage {
  return {
    type: "task_created",
    workspace: "",
    project_path: "",
    parent_tid: 0,
    relation_type: "",
    correlation_id: "",
    capabilities: testTaskCapabilities,
    ...entry,
  };
}

export function draftUpdatedMessage(
  tid: number,
  rev: number,
  text: string,
  correlation_id?: string,
): DraftUpdatedMessage {
  return { type: "draft_updated", tid, rev, op: "set", text, correlation_id };
}
