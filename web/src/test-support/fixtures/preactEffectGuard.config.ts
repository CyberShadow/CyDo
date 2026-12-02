import { BaseSequencer } from "vitest/node";
import config from "../../../vitest.config";

class FixtureSequencer extends BaseSequencer {
  override sort(files: Parameters<BaseSequencer["sort"]>[0]) {
    // Run the escape suite before the isolation suite.
    return Promise.resolve(
      [...files].sort((a, b) => a.moduleId.localeCompare(b.moduleId)),
    );
  }
}

export default {
  ...config,
  test: {
    ...config.test,
    include: [
      "src/test-support/fixtures/preactEffectGuard.concurrent.fixture.ts",
      "src/test-support/fixtures/preactEffectGuard.escape.fixture.tsx",
      "src/test-support/fixtures/preactEffectGuard.isolation.fixture.tsx",
      "src/test-support/fixtures/preactEffectGuard.suiteScope.fixture.tsx",
    ],
    // Vitest's default pool isolates each file. The guard rejects a shared
    // Preact scheduler at setup if file isolation is disabled.
    sequence: { sequencer: FixtureSequencer },
  },
};
