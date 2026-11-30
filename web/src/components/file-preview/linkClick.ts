export function isPlainLinkClick(event: MouseEvent): boolean {
  return (
    event.button === 0 &&
    !event.ctrlKey &&
    !event.metaKey &&
    !event.shiftKey &&
    !event.altKey
  );
}

export function ownsLinkClick(event: MouseEvent): boolean {
  return (
    (event.target as Element).closest("a, button, .git-commit-chip") ===
    event.currentTarget
  );
}
