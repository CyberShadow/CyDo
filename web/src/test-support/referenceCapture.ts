import { randomUUID } from "node:crypto";
import { appendFileSync } from "node:fs";
import { join } from "node:path";
import { enableReferenceCapture } from "../testing/replayReferences";

const directory = process.env.CYDO_REFERENCE_STREAMS_OUT;
if (directory) {
  const file = join(directory, `references-${process.pid}.ndjson`);
  enableReferenceCapture((driver) => {
    const stream = randomUUID();
    return (seq, envelope, references) => {
      const frame = {
        stream,
        driver,
        seq,
        envelope,
        base: references?.base,
        anchor_base: references?.anchorBase,
        launcher_base: references?.launcherBase,
        row_base: references?.rowBase,
        echo_pending: references?.echoPending,
        confirmed_bases: references?.confirmedBases,
        ask: references?.ask,
      };
      appendFileSync(file, JSON.stringify(frame) + "\n");
    };
  });
}
