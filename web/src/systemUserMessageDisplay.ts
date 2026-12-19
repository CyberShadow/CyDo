import {
  imageSegment,
  markdownSegments,
  multipartItemGap,
  multipartItemPadding,
  plainSegments,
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

function systemTemplateSegments(
  display: NonNullable<SystemPartDisplay>,
): Segment[] {
  const { body, otherVars } = display;
  const segments: Segment[] = [{ kind: "fixed", px: 48 }];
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
  imageBlocks: { data: string; media_type: string }[],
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
  for (const display of displays) {
    if (display) segments.push(...systemTemplateSegments(display));
    // A collapsed divider has a 13px icon and no user box padding.
    else if (multipart) segments.push({ kind: "fixed", px: 13 });
  }
  return multipart || displays[0]
    ? { inset: userMessageInset, segments }
    : undefined;
}
