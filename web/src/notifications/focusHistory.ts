interface ClientHistory {
  focusTime?: number;
  path?: string;
  signedOut?: true;
}

export interface FocusStore {
  record(id: string, change: ClientHistory): Promise<void>;
  retainAndRead(
    liveIds: ReadonlySet<string>,
  ): Promise<Map<string, ClientHistory>>;
}

export class FocusHistory {
  constructor(
    private readonly store: FocusStore,
    private readonly now = Date.now,
  ) {}

  recordFocus(id: string) {
    return this.store.record(id, { focusTime: this.now() });
  }

  recordPath(id: string, path: string) {
    return this.store.record(id, { path });
  }

  recordSignedOut(id: string) {
    return this.store.record(id, { signedOut: true });
  }

  async rank<Client extends { id: string; url: string }>(
    live: readonly Client[],
  ) {
    const records = await this.store.retainAndRead(
      new Set(live.map(({ id }) => id)),
    );
    return [...live]
      .sort(
        (a, b) =>
          (records.get(b.id)?.focusTime ?? -1) -
          (records.get(a.id)?.focusTime ?? -1),
      )
      .map((client) => {
        const record = records.get(client.id);
        return {
          client,
          signedOut: record?.signedOut === true,
          path: record?.path ?? new URL(client.url).pathname,
        };
      });
  }
}
