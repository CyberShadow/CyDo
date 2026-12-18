import { useState } from "preact/hooks";
import type { ComponentChildren } from "preact";
import { expect, it } from "vitest";
import { estimateHeight } from "./messageHeight";
import { sized, walkHeight, type Layout } from "./vnodeHeight";

const style = { lineHeight: 20, charWidth: 10, inset: 0, blankLine: 20 };
const classes: Record<string, Layout> = {
  nowrap: { nowrap: true },
  capped: { cap: 60 },
};

function walk(tree: ComponentChildren, registry = new Map()) {
  const segments = walkHeight(tree, registry, classes, { style }, (name) => {
    throw new Error(`Missing model for ${name}`);
  });
  if (segments === null) throw new Error("Missing height model");
  return segments;
}

function height(tree: ComponentChildren, width = 300) {
  return estimateHeight({ inset: 0, segments: walk(tree) }, width, 900);
}

it("wraps neighboring inline elements as one text run", () => {
  const tree = (
    <div>
      <span>first</span> <strong>second</strong>
    </div>
  );
  expect(height(tree, 80)).toBe(40);
  expect(height(tree, 120)).toBe(20);
});

it("keeps line breaks in preformatted text", () => {
  expect(height(<pre>{"first\nsecond\nthird"}</pre>)).toBe(60);
});

it("keeps no-wrap text at the same height as the width shrinks", () => {
  const tree = <div class="nowrap">{"first line\nsecond line"}</div>;
  expect(height(tree, 40)).toBe(40);
  expect(height(tree, 300)).toBe(40);
});

it("caps the height of the containing box", () => {
  const measure = (count: number) =>
    height(
      <div class="capped">
        <pre>{Array<string>(count).fill("line").join("\n")}</pre>
      </div>,
    );
  expect(measure(1)).toBe(20);
  expect(measure(10)).toBe(60);
  expect(measure(100)).toBe(60);
});

it("starts a separate text run on each side of a block", () => {
  expect(
    height(
      <div>
        before<div>inside</div>after
      </div>,
    ),
  ).toBe(60);
});

function Label({ text }: { text: string }) {
  return <span>{text}</span>;
}

it("walks the output of a component registered for expansion", () => {
  const registry = new Map([sized(Label, { expand: Label })]);
  expect(walk(<Label text="label" />, registry)).toEqual(
    walk(<span>label</span>),
  );
});

it("names an unregistered component", () => {
  expect(() => walk(<Label text="label" />)).toThrow("Missing model for Label");
});

it("cannot expand a component that calls hooks outside render", () => {
  function HookLabel() {
    const [label] = useState("label");
    return <span>{label}</span>;
  }
  expect(() =>
    walk(<HookLabel />, new Map([sized(HookLabel, { expand: HookLabel })])),
  ).toThrow();
});
