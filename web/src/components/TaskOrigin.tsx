import { TaskLink } from "./TaskLink";

export function TaskOrigin({ creatorTid }: { creatorTid: number }) {
  return (
    <div class="task-panel-row">
      <span>Created by</span>
      <TaskLink layout="chip" tid={creatorTid} testId="banner-created-by" />
    </div>
  );
}
