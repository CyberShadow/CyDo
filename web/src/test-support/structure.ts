type Structure = [
  tagName: string,
  className: string | null,
  role: string | null,
  label: string | null,
  hasPressedState: boolean,
  children: Structure[],
];

export function structure(element: Element): Structure {
  return [
    element.tagName,
    element.getAttribute("class"),
    element.getAttribute("role"),
    element.getAttribute("aria-label"),
    element.hasAttribute("aria-pressed"),
    [...element.children]
      .filter((child) => !child.hasAttribute("hidden"))
      .map(structure),
  ];
}
