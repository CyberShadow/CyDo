import { createContext, type ComponentChildren, type RefObject } from "preact";
import { useContext, useEffect, useMemo, useState } from "preact/hooks";
import type { GitCommitReference } from "../../generated/protocol";
import { GitSubjectBatch, gitSubjectKey } from "../../lib/gitSubjectBatch";
import { useLocalFileAccess } from "../LocalFileContext";

const SubjectContext = createContext<GitSubjectBatch | null>(null);

export function GitSubjectBatchProvider({
  children,
}: {
  children: ComponentChildren;
}) {
  const { tid } = useLocalFileAccess()!;
  const batch = useMemo(() => new GitSubjectBatch(tid), [tid]);
  useEffect(
    () => () => {
      batch.dispose();
    },
    [batch],
  );
  return (
    <SubjectContext.Provider value={batch}>{children}</SubjectContext.Provider>
  );
}

export function useGitSubject(
  reference: GitCommitReference,
  element?: RefObject<HTMLElement>,
) {
  const batch = useContext(SubjectContext);
  if (!batch) throw new Error("Commit chip has no subject batch provider");
  const key = gitSubjectKey(reference);
  const [, setVersion] = useState(0);

  useEffect(() => {
    function update() {
      setVersion((previous) => previous + 1);
    }
    const unsubscribe = batch.subscribe(
      reference,
      element?.current ?? null,
      update,
    );
    update();
    return unsubscribe;
  }, [batch, key, element]);

  return batch.state(reference);
}
