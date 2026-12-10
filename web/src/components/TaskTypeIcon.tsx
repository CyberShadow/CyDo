import { abbreviateDraft } from "../ordinaryDraftStore";
import type { TypeInfo } from "../useSessionManager";

import blankIcon from "../icons/blank.svg?raw";
import conversationIcon from "../icons/conversation.svg?raw";
import planModeIcon from "../icons/plan-mode.svg?raw";
import bugModeIcon from "../icons/bug-mode.svg?raw";
import writeModeIcon from "../icons/write-mode.svg?raw";
import crateIcon from "../icons/crate.svg?raw";
import planIcon from "../icons/plan.svg?raw";
import quickResearchIcon from "../icons/quick-research.svg?raw";
import researchIcon from "../icons/research.svg?raw";
import bugIcon from "../icons/bug.svg?raw";
import reproduceIcon from "../icons/reproduce.svg?raw";
import spikeIcon from "../icons/spike.svg?raw";
import testIcon from "../icons/test.svg?raw";
import workIcon from "../icons/work.svg?raw";
import triageIcon from "../icons/triage.svg?raw";
import decomposeIcon from "../icons/decompose.svg?raw";
import overseeIcon from "../icons/oversee.svg?raw";
import integratorIcon from "../icons/integrator.svg?raw";
import implementIcon from "../icons/implement.svg?raw";
import verifyIcon from "../icons/verify.svg?raw";
import reviewIcon from "../icons/review.svg?raw";
import stewardQualityIcon from "../icons/steward-quality.svg?raw";
import stewardSecurityIcon from "../icons/steward-security.svg?raw";
import checkIcon from "../icons/check.svg?raw";
import dotIcon from "../icons/dot.svg?raw";
import pauseIcon from "../icons/pause.svg?raw";
import plusIcon from "../icons/plus.svg?raw";
import questionIcon from "../icons/question.svg?raw";
import archiveIcon from "../icons/archive.svg?raw";
import importIcon from "../icons/import.svg?raw";
import subtasksIcon from "../icons/subtasks.svg?raw";

import editIcon from "../icons/edit.svg?raw";

const rawIcons: Record<string, string> = {
  "draft-pencil": editIcon,
  check: checkIcon,
  dot: dotIcon,
  pause: pauseIcon,
  plus: plusIcon,
  question: questionIcon,
  archive: archiveIcon,
  import: importIcon,
  subtasks: subtasksIcon,
  blank: blankIcon,
  conversation: conversationIcon,
  "plan-mode": planModeIcon,
  "bug-mode": bugModeIcon,
  "write-mode": writeModeIcon,
  crate: crateIcon,
  plan: planIcon,
  "quick-research": quickResearchIcon,
  research: researchIcon,
  bug: bugIcon,
  reproduce: reproduceIcon,
  spike: spikeIcon,
  test: testIcon,
  work: workIcon,
  triage: triageIcon,
  decompose: decomposeIcon,
  oversee: overseeIcon,
  integrator: integratorIcon,
  implement: implementIcon,
  verify: verifyIcon,
  review: reviewIcon,
  "steward-quality": stewardQualityIcon,
  "steward-security": stewardSecurityIcon,
};

/** Convert raw SVG to a CSS data URI for mask-image. */
function toMaskUri(raw: string): string {
  const mask = raw.replace(/currentColor/g, "black");
  return `url("data:image/svg+xml,${encodeURIComponent(mask)}")`;
}

// Inject a <style> element with one class per icon type, so the mask-image
// data URI is parsed once per icon type rather than once per element.
let styleInjected = false;
export function ensureIconStyles() {
  if (styleInjected) return;
  styleInjected = true;
  const rules = Object.entries(rawIcons)
    .map(([name, raw]) => {
      const uri = toMaskUri(raw);
      return `.task-type-icon-${CSS.escape(
        name,
      )}{mask-image:${uri};-webkit-mask-image:${uri}}`;
    })
    .join("\n");
  const style = document.createElement("style");
  style.textContent = rules;
  document.head.appendChild(style);
}

/** Check whether a task type has a known icon (matches TaskTypeIcon's fallback logic). */
export function hasTaskTypeIcon(
  taskType: string | undefined,
  taskTypes: TypeInfo[],
): boolean {
  if (!taskType) return false;
  const typeInfo = taskTypes.find((tt) => tt.name === taskType);
  const iconName = typeInfo?.icon ?? taskType;
  return iconName in rawIcons;
}

interface TaskTypeIconProps {
  taskType?: string;
  taskTypes: TypeInfo[];
  class?: string;
  title?: string;
}

export function TaskTypeIcon({
  taskType,
  taskTypes,
  class: className,
  title = taskType,
}: TaskTypeIconProps) {
  const typeInfo = taskTypes.find((tt) => tt.name === taskType);
  const iconName = typeInfo?.icon ?? taskType;

  if (!iconName || !rawIcons[iconName]) return null;

  ensureIconStyles();

  return (
    <span
      title={title}
      class={`task-type-icon task-type-icon-${iconName}${
        className ? ` ${className}` : ""
      }`}
    />
  );
}

export function TaskIcon({
  taskType,
  taskTypes,
  class: className,
  title = taskType,
}: TaskTypeIconProps) {
  return hasTaskTypeIcon(taskType, taskTypes) ? (
    <TaskTypeIcon
      taskType={taskType}
      taskTypes={taskTypes}
      class={className}
      title={title}
    />
  ) : (
    <span
      title={title}
      class={`task-type-icon task-type-icon-dot${className ? ` ${className}` : ""}`}
    />
  );
}

export function DraftIndicator({
  tid,
  readInputDraft,
}: {
  tid: number;
  readInputDraft: (tid: number) => string;
}) {
  return (
    <span
      class="draft-indicator task-type-icon-draft-pencil"
      title="Unsent draft"
      onPointerEnter={(event) => {
        event.currentTarget.title = abbreviateDraft(readInputDraft(tid));
      }}
    />
  );
}
