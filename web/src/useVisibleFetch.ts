import { useEffect, useRef, useState } from "preact/hooks";

type VisibleFetchState<T> =
  | { kind: "loading" }
  | { kind: "ready"; value: T }
  | { kind: "unavailable"; reason: string };

const loading = { kind: "loading" } as const;

export function useVisibleFetch<T>(
  url: string,
  parse: (response: Response) => Promise<T>,
) {
  const placeholder = useRef<HTMLDivElement>(null);
  const [state, setState] = useState<VisibleFetchState<T>>(loading);

  useEffect(() => {
    setState(loading);
    const controller = new AbortController();
    let started = false;

    async function load(): Promise<VisibleFetchState<T>> {
      const response = await fetch(url, {
        cache: "no-store",
        signal: controller.signal,
      });
      if (!response.ok) {
        return { kind: "unavailable", reason: await response.text() };
      }
      return { kind: "ready", value: await parse(response) };
    }

    function finish(value: VisibleFetchState<T>) {
      if (!controller.signal.aborted) setState(value);
    }

    const observer = new IntersectionObserver((entries) => {
      if (started || !entries.some((entry) => entry.isIntersecting)) return;
      started = true;
      observer.disconnect();
      void load().then(finish, (error: unknown) => {
        finish({
          kind: "unavailable",
          reason: error instanceof Error ? error.message : String(error),
        });
      });
    });
    observer.observe(placeholder.current!);
    return () => {
      observer.disconnect();
      controller.abort();
    };
  }, [url]);

  return { placeholder, state };
}
