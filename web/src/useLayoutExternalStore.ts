import { useCallback, useLayoutEffect, useRef, useState } from "preact/hooks";

export function useLayoutExternalStore<Value>(
  subscribe: (listener: () => void) => () => void,
  getSnapshot: () => Value,
): Value {
  const value = getSnapshot();
  const committed = useRef({ value, getSnapshot });
  const [, setRevision] = useState(0);
  const checkForUpdates = useCallback(() => {
    const { value, getSnapshot } = committed.current;
    if (!Object.is(value, getSnapshot()))
      setRevision((revision) => revision + 1);
  }, []);

  // A subscription can notify synchronously as it is installed.
  useLayoutEffect(() => {
    committed.current = { value, getSnapshot };
  });
  useLayoutEffect(
    () => subscribe(checkForUpdates),
    [subscribe, checkForUpdates],
  );
  useLayoutEffect(checkForUpdates);
  return value;
}
