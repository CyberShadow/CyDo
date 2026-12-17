export function code(value) {
  const text = JSON.stringify(value);
  let length = 1;
  for (const [run] of text.matchAll(/`+/g))
    length = Math.max(length, run.length + 1);
  const delimiter = "`".repeat(length);
  return delimiter + text + delimiter;
}

export function table(headings, rows) {
  const row = (cells) =>
    "| " +
    cells.map((cell) => String(cell).replaceAll("|", "\\|")).join(" | ") +
    " |";
  return [row(headings), row(headings.map(() => "---")), ...rows.map(row)].join(
    "\n",
  );
}

export function setDiff(before, after) {
  return {
    added: [...after].filter((value) => !before.has(value)).sort(),
    removed: [...before].filter((value) => !after.has(value)).sort(),
  };
}

export function changes({ added, removed }, render = code) {
  return [
    `- Added (${added.length})`,
    ...added.map((value) => `  - ${render(value, "added")}`),
    `- Removed (${removed.length})`,
    ...removed.map((value) => `  - ${render(value, "removed")}`),
  ].join("\n");
}
