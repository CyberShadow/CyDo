// @vitest-environment jsdom
import { expect, it, vi } from "vitest";
import { ownedRoots } from "./preactAct";

const roots = ownedRoots();

it("maps text input changes to input events under Preact compat", () => {
  const root = roots.create();
  const onChange = vi.fn();
  roots.render(<input onChange={onChange} />, root);
  root
    .querySelector("input")!
    .dispatchEvent(new Event("input", { bubbles: true }));
  expect(onChange).toHaveBeenCalledExactlyOnceWith(expect.any(Event));
});
