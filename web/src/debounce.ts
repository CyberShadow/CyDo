export function debounce<A extends unknown[]>(
  fn: (...args: A) => void,
  ms: number,
): ((...args: A) => void) & {
  cancel: () => void;
  flush: (...overrideArgs: [] | A) => void;
} {
  let timer: ReturnType<typeof setTimeout> | null = null;
  let pendingArgs: A | null = null;

  const invoke = (args = pendingArgs) => {
    timer = null;
    pendingArgs = null;
    if (args === null) throw new Error("Debounced call is missing arguments");
    fn(...args);
  };

  const debounced = (...args: A) => {
    if (timer !== null) clearTimeout(timer);
    pendingArgs = args;
    timer = setTimeout(() => {
      invoke();
    }, ms);
  };
  debounced.cancel = () => {
    if (timer !== null) {
      clearTimeout(timer);
      timer = null;
    }
    pendingArgs = null;
  };
  debounced.flush = (...overrideArgs: [] | A) => {
    if (timer === null) return;
    clearTimeout(timer);
    invoke(overrideArgs.length ? (overrideArgs as A) : pendingArgs);
  };
  return debounced;
}
