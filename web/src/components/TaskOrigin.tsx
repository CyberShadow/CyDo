import { TaskLink } from "./TaskLink";

export function TaskOrigin({ creatorTid }: { creatorTid: number }) {
  return (
    <div class="task-origin">
      <span class="banner-created-by-label">Created by</span>
      <TaskLink layout="row" tid={creatorTid} testId="banner-created-by" />
    </div>
  );
}
