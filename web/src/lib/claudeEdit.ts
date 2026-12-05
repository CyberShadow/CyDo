export function applyClaudeEdit(
  original: string,
  oldString: string,
  newString: string,
  replaceAll: boolean,
): string | null {
  const index = original.indexOf(oldString);
  if (index < 0) return null;
  if (replaceAll) return original.split(oldString).join(newString);
  return (
    original.slice(0, index) +
    newString +
    original.slice(index + oldString.length)
  );
}
