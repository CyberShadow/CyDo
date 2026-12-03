Claude sessions with omitted-content mid-turn steering removes now load history

Mid-turn block-array prompts from older Claude Code releases can omit both `content` and `commandUuid` on `absorbed_mid_turn` `remove` queue records. Preserving omitted-content evidence on those removes lets them match their omitted-content `enqueue` records instead of failing session history load.
