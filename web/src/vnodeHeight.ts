import {
  isValidElement,
  toChildArray,
  type ComponentChildren,
  type ComponentType,
} from "preact";
import {
  estimateHeight,
  monoSegment,
  plainSegments,
  type Segment,
  type TextStyle,
} from "./messageHeight";

export type Layout = {
  chrome?: number;
  followingChrome?: number;
  inset?: number;
  text?: Partial<TextStyle>;
  markdown?: TextStyle;
  preWrap?: boolean;
  nowrap?: boolean;
  ellipsis?: boolean;
  flowGap?: number;
  rowGap?: number;
  toggleInset?: number;
  flowOnly?: boolean;
  flowItem?: {
    chrome?: number;
    minHeight?: number;
    inset?: number;
    text?: Partial<TextStyle>;
  };
  maxInlineWidth?: number;
  cap?: number;
};

// The registry stores heterogeneous components. sized() typechecks the props
// at registration, and the walk looks up by the same component identity.
export type WalkContext = {
  style: TextStyle;
  markdown?: TextStyle;
  cap?: number;
  resultContainer?: boolean;
  visitComponent?: (component: unknown, props: Record<string, unknown>) => void;
  visitHost?: (tag: string, classes: readonly string[]) => void;
  expandedHeader?: boolean;
  measureInline?: (width: number) => void;
  previousHostClasses?: readonly string[];
  inDiffToggle?: boolean;
  preWrap?: boolean;
  nowrap?: boolean;
};
type WalkProps = Record<string, unknown> & {
  children?: ComponentChildren;
  hidden?: boolean;
  open?: boolean;
  class?: string;
  className?: string;
  dangerouslySetInnerHTML?: { __html: string };
};

type Entry<P> =
  | { expand: (props: P) => ComponentChildren }
  | { transparent: true }
  | { model: (props: P, ctx: WalkContext) => Segment[] | null }
  | { inline: (props: P) => string }
  | { none: true };

export function sized<P>(type: ComponentType<P>, entry: Entry<P>) {
  return [type as unknown, entry as Entry<Record<string, unknown>>] as const;
}

export const fixed = (px: number): Segment => ({ kind: "fixed", px });
const inlineTags = new Set([
  "span",
  "a",
  "code",
  "b",
  "strong",
  "em",
  "button",
  "label",
  "kbd",
  "small",
  "i",
]);

export function walkHeight(
  tree: ComponentChildren,
  registry: ReadonlyMap<unknown, Entry<Record<string, unknown>>>,
  classes: Readonly<Record<string, Layout>>,
  initial: WalkContext,
  onUnknown: (name: string) => void,
): Segment[] | null {
  const state = { unsupported: false };
  function walk(node: ComponentChildren, ctx: WalkContext): Segment[] {
    const segments: Segment[] = [];
    let run = "";
    let previousClasses: readonly string[] = [];
    function flush() {
      if (!run) return;
      const text =
        ctx.preWrap || ctx.nowrap ? run : run.replace(/\s+/g, " ").trim();
      if (text) {
        ctx.measureInline?.(text.length * ctx.style.charWidth);
        if (ctx.nowrap)
          segments.push(
            monoSegment(text, {
              lineHeight: ctx.style.lineHeight,
              chrome: 0,
              cap: ctx.cap,
            }),
          );
        else segments.push(...plainSegments(text, ctx.style, ctx.cap));
      }
      run = "";
    }
    function visit(child: ComponentChildren) {
      if (state.unsupported || child == null || typeof child === "boolean")
        return;
      if (Array.isArray(child)) {
        child.forEach(visit);
        return;
      }
      if (typeof child !== "object") {
        run += String(child);
        return;
      }
      if (!isValidElement(child)) throw new Error("Expected a vnode");
      const { type } = child;
      const props = child.props as WalkProps;
      if (typeof type !== "string") {
        ctx.visitComponent?.(type, props);
        const entry = registry.get(type);
        if (!entry) {
          flush();
          onUnknown(type.displayName ?? type.name);
          state.unsupported = true;
        } else if ("expand" in entry) visit(entry.expand(props));
        else if ("transparent" in entry) visit(props.children);
        else if ("inline" in entry) run += entry.inline(props);
        else if ("model" in entry) {
          flush();
          const modeled = entry.model(props, {
            ...ctx,
            previousHostClasses: previousClasses,
          });
          if (modeled === null) state.unsupported = true;
          else segments.push(...modeled);
        }
        return;
      }
      if (props.hidden) return;
      const names = (props.class ?? props.className ?? "")
        .split(/\s+/)
        .filter(Boolean);
      ctx.visitHost?.(type, names);
      const previous = previousClasses;
      previousClasses = names;
      const children =
        type === "details" && !props.open
          ? toChildArray(props.children).find(
              (child) => isValidElement(child) && child.type === "summary",
            )
          : props.children;
      if (
        inlineTags.has(type) &&
        (ctx.expandedHeader ||
          !names.some(
            (name) =>
              classes[name] && (ctx.measureInline || !classes[name].flowOnly),
          ))
      ) {
        if (names.includes("todo-status")) return;
        if (props.dangerouslySetInnerHTML) run += "■";
        visit(children);
        return;
      }
      if (type === "br") {
        flush();
        return;
      }
      flush();
      const inner = { ...ctx, style: { ...ctx.style } };
      let chrome = 0;
      let cap: number | undefined;
      let inset = 0;
      let ellipsis = false;
      let flowGap: number | undefined;
      let rowGap: number | undefined;
      let maxInlineWidth = Infinity;
      let minHeight = 0;
      for (const name of names) {
        if (
          ctx.resultContainer &&
          [
            "tool-result",
            "tool-result-blocks",
            "tool-input-formatted",
          ].includes(name)
        )
          continue;
        const layout = classes[name];
        if (!layout) continue;
        chrome +=
          (previous.includes(name) ? layout.followingChrome : undefined) ??
          layout.chrome ??
          0;
        inset += layout.inset ?? 0;
        if (ctx.inDiffToggle) inset += layout.toggleInset ?? 0;
        Object.assign(inner.style, layout.text);
        if (ctx.measureInline && layout.flowItem) {
          chrome += layout.flowItem.chrome ?? 0;
          inset += layout.flowItem.inset ?? 0;
          minHeight = Math.max(minHeight, layout.flowItem.minHeight ?? 0);
          Object.assign(inner.style, layout.flowItem.text);
        }
        inner.markdown = layout.markdown ?? inner.markdown;
        inner.preWrap = layout.preWrap ?? inner.preWrap;
        inner.nowrap = layout.nowrap ?? inner.nowrap;
        if (layout.cap !== undefined) cap = layout.cap;
        ellipsis ||= layout.ellipsis ?? false;
        flowGap = layout.flowGap ?? flowGap;
        rowGap = layout.rowGap ?? rowGap;
        maxInlineWidth = layout.maxInlineWidth ?? maxInlineWidth;
        if (name === "tool-header-model") inner.expandedHeader = true;
        if (name === "tool-result-container") inner.resultContainer = true;
      }
      if (type === "pre") inner.preWrap = true;
      if (cap !== undefined) inner.cap = Math.min(ctx.cap ?? Infinity, cap);
      // The nested model owns the box inset. Text segments keep only their leaf inset.
      let content: Segment[];
      if (flowGap !== undefined) {
        const items = toChildArray(children).flatMap((child) => {
          let itemWidth = 0;
          const item = walk(child, {
            ...inner,
            measureInline: (length) => {
              itemWidth += length;
            },
          });
          return item.length
            ? [
                {
                  width: itemWidth,
                  height: estimateHeight(
                    { inset: 0, segments: item },
                    Infinity,
                  ),
                },
              ]
            : [];
        });
        content = [{ kind: "inline-flow", items, gap: flowGap }];
      } else if (rowGap !== undefined) {
        content = toChildArray(children).flatMap((child, index) => [
          ...(index ? [fixed(rowGap)] : []),
          ...walk(child, inner),
        ]);
      } else {
        const parentMeasure = inner.measureInline;
        if (parentMeasure) {
          let itemWidth = inset;
          inner.measureInline = (length) => {
            itemWidth += length;
          };
          const walked = walk(children, inner);
          parentMeasure(Math.min(itemWidth, maxInlineWidth));
          content = ellipsis ? [fixed(inner.style.lineHeight)] : walked;
        } else {
          const walked = walk(children, inner);
          content = ellipsis ? [fixed(inner.style.lineHeight)] : walked;
        }
      }
      if (minHeight > 0) {
        content = [
          fixed(
            Math.max(
              minHeight,
              estimateHeight({ inset: 0, segments: content }, Infinity),
            ),
          ),
        ];
      }
      if (cap !== undefined || inset !== 0) {
        segments.push({
          kind: "capped",
          model: { inset, segments: content },
          chrome,
          cap: cap ?? Infinity,
        });
      } else {
        if (chrome) segments.push(fixed(chrome));
        segments.push(...content);
      }
    }
    visit(node);
    flush();
    return segments;
  }

  const segments = walk(tree, initial);
  return state.unsupported ? null : segments;
}
