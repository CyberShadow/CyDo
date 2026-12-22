import { expect, it } from "vitest";
import { CatalogRevision } from "./catalogRevision";
import type { TaskCatalogRow, TasksListMessage } from "./generated/protocol";
import { TaskModel } from "./headless/taskModel";

const row = {
  tid: 1,
  status: "active",
  child_count: 0,
  title: "Original title",
  driver: "codex",
  error: "Agent exited",
} satisfies TaskCatalogRow;

function rowUpdate(catalog_rev: number, title = row.title) {
  return {
    type: "task_catalog_updated",
    catalog_rev,
    draft_images_seq: 0,
    task: { ...row, title },
  } as const;
}

function complete(catalog_rev: number): TasksListMessage {
  return {
    type: "tasks_list",
    complete: true,
    catalog_rev,
    catalog_epoch: "server",
    draft_images_seq: 0,
    tasks: [],
  };
}

function incomplete() {
  return {
    type: "tasks_list" as const,
    complete: false,
    draft_images_seq: 0,
    tasks: [row],
  };
}

it("accepts a complete packet at the last delta revision", () => {
  const revision = new CatalogRevision();
  revision.observe(rowUpdate(3));
  revision.observe(incomplete());
  expect(revision.rev).toBe(3);
  expect(revision.epoch).toBeUndefined();

  revision.observe(complete(3));
  expect(revision.rev).toBe(3);
  expect(revision.epoch).toBe("server");

  revision.observe({ type: "task_deleted", tid: 1, catalog_rev: 5 });
  expect(revision.rev).toBe(5);
});

it.each([3, 2])("rejects delta revision %i after revision 3", (rev) => {
  const revision = new CatalogRevision();
  revision.observe(complete(3));

  expect(() => {
    revision.observe(rowUpdate(rev));
  }).toThrow();
});

it("rejects a complete packet behind a catalog delta", () => {
  const revision = new CatalogRevision();
  revision.observe(rowUpdate(3));

  expect(() => {
    revision.observe(complete(2));
  }).toThrow();
});

it("keeps loaded details when a row-only frame changes the task title", () => {
  const model = new TaskModel();
  model.applyControl({
    type: "task_updated",
    catalog_rev: 1,
    draft_images_seq: 0,
    task: row,
    details: { input_state: "busy" },
  });
  model.applyControl(rowUpdate(2, "Updated title"));

  expect(model.tasks.get(row.tid)).toMatchObject({
    title: "Updated title",
    detailsLoaded: true,
    inputState: "busy",
    configuredDriver: "codex",
    error: "Agent exited",
  });
});

const base = { epoch: "server", rev: 8 };
const resume = {
  type: "tasks_resume" as const,
  catalog_epoch: base.epoch,
  base_rev: base.rev,
  catalog_rev: 10,
  draft_images_seq: 4,
  tasks: [],
  deleted: [],
};

it("accepts resume at the last received catalog delta", () => {
  const revision = new CatalogRevision(base);
  revision.observe(rowUpdate(10));
  revision.observe(resume);
  expect(revision.epoch).toBe(base.epoch);
  expect(revision.rev).toBe(10);
  expect(() => {
    revision.observe(rowUpdate(10));
  }).toThrow();
  revision.observe(rowUpdate(11));
  expect(revision.rev).toBe(11);
});

it.each([
  ["a different epoch", { catalog_epoch: "other" }],
  ["a different base revision", { base_rev: 7 }],
  ["a cut below the last delta", { catalog_rev: 9 }],
])("rejects a resume with %s", (_, patch) => {
  const revision = new CatalogRevision(base);
  revision.observe(rowUpdate(10));
  expect(() => {
    revision.observe({ ...resume, ...patch });
  }).toThrow();
});

it("rejects a resume without an offer or after a list packet", () => {
  expect(() => {
    new CatalogRevision().observe(resume);
  }).toThrow();
  const revision = new CatalogRevision(base);
  revision.observe(incomplete());
  expect(() => {
    revision.observe(resume);
  }).toThrow();
});
