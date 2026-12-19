import {
  imageSegment,
  markdownSegments,
  messageInset,
  multipartItemGap,
  multipartItemPadding,
  plainSegments,
  preWrappedSegment,
  proseStyle,
  userMessageInset,
  userTextStyle,
  type HeightModel,
  type Segment,
} from "./messageHeight";
import type { CydoMeta } from "./types";

export function selectSystemUserMessageDisplay(meta: CydoMeta) {
  const vars = meta.vars ?? {};
  const entries = Object.entries(vars);
  if (entries.length === 0) return null;

  const bodyText = meta.bodyVar ? vars[meta.bodyVar] : undefined;
  return {
    body:
      bodyText === undefined
        ? undefined
        : { text: bodyText, markdown: meta.bodyMarkdown ?? false },
    otherVars: entries.filter(([key]) => key !== meta.bodyVar),
  };
}

export type SystemPartDisplay = ReturnType<
  typeof selectSystemUserMessageDisplay
>;

// The task link has a 16px line box and 6px vertical padding on either side.
const taskLinkHeight = 28;
const systemHeaderHeight = 18;
const systemDividerHeight = 13;
const chipGap = 6;
const systemLabelStyle = {
  lineHeight: 14,
  charWidth: 8, // 12px uppercase with 0.6px letter spacing.
  inset: 0,
  blankLine: 14,
};

function chippedHeader(
  label: string,
  status: string | undefined,
  inset: number,
): Segment {
  const text = label.toUpperCase();
  // Horizontal padding, task icon, chevron and their margins.
  const chipWidth = 57 + (status ? 24 + status.length * 7 : 0);
  return {
    kind: "label-and-chip",
    label: preWrappedSegment(text, systemLabelStyle),
    labelWidth: text.length * systemLabelStyle.charWidth,
    chipWidth,
    chipHeight: taskLinkHeight,
    gap: chipGap,
    inset,
  };
}

function systemTemplateSegments(
  display: NonNullable<SystemPartDisplay>,
  header: Segment,
): Segment[] {
  const { body, otherVars } = display;
  const segments: Segment[] = [
    { kind: "fixed", px: 48 - systemHeaderHeight },
    header,
  ];
  if (body) {
    segments.push(
      ...(body.markdown
        ? markdownSegments(body.text, proseStyle, "chat")
        : plainSegments(body.text, userTextStyle)),
    );
  }
  for (const [label, value] of otherVars)
    segments.push(...plainSegments(`${label}: ${value}`, userTextStyle));
  return segments;
}

export function systemUserMessageHeight(
  displays: SystemPartDisplay[],
  metas: CydoMeta[],
  imageBlocks: { data: string; media_type: string }[],
  statuses: readonly (string | undefined)[] = [],
): HeightModel | undefined {
  const segments: Segment[] = [];
  if (imageBlocks.length) segments.push({ kind: "fixed", px: 8 });
  for (const image of imageBlocks) {
    segments.push(imageSegment(image), { kind: "fixed", px: 4 });
  }
  const multipart = displays.length > 1;
  if (multipart) {
    const templates = displays.filter(Boolean).length;
    segments.push({
      kind: "fixed",
      px:
        multipartItemPadding * templates +
        multipartItemGap * (displays.length - 1),
    });
  }
  for (const [index, display] of displays.entries()) {
    const meta = metas[index]!;
    const header: Segment =
      meta.tid === undefined
        ? {
            kind: "fixed",
            px: display ? systemHeaderHeight : systemDividerHeight,
          }
        : chippedHeader(
            meta.label,
            statuses[index],
            // Template logo + gap, or divider icon + three gaps.
            display ? 13 + chipGap : 13 + 3 * 8 - userMessageInset,
          );
    if (display) segments.push(...systemTemplateSegments(display, header));
    else if (multipart || meta.tid !== undefined) segments.push(header);
  }
  return multipart || displays[0] || metas[0]!.tid !== undefined
    ? { inset: userMessageInset, segments }
    : undefined;
}

export function expandedSystemMessageHeight(
  collapsed: HeightModel | undefined,
  text: string,
): HeightModel | undefined {
  if (!collapsed) return undefined;
  return {
    inset: messageInset,
    segments: [
      ...collapsed.segments.map((segment) =>
        segment.kind === "label-and-chip" ? { ...segment, inset: 0 } : segment,
      ),
      { kind: "fixed", px: 28 },
      ...plainSegments(text, {
        lineHeight: 16.5,
        charWidth: 6.6,
        inset: 16,
        blankLine: 16.5,
      }),
    ],
  };
}
