import type { EventStore } from "./event-store";
import {
  observeOperation,
  STORE_OPERATIONS,
} from "./internal/test/event-loop-watch";
import { SpannerEmulator } from "./internal/test/spanner-emulator";
import { SpannerEventStore } from "./spanner-event-store";

const sleep = (ms: number) =>
  new Promise<void>((resolve) => setTimeout(resolve, ms));

describe("Spanner operations do not block the event loop while the SDK waits (L-1)", () => {
  let emulator: SpannerEmulator;
  let store: EventStore;
  beforeAll(async () => {
    emulator = await SpannerEmulator.start();
    const tablePrefix = await emulator.createStore({
      configuration: {
        store_id: "5f0c8b8e-3c1a-4d7e-9a4b-2f6d1c0e7a11",
        layout_version: 1,
        keep_snapshot_count: null,
        retention_mode: "delete",
        ttl_grace_days: null,
        change_feed_enabled: false,
      },
    });
    const database = emulator.database;
    // 読み取りと読み書きのトランザクションの取得を、どちらも 50ms 遅らせて返す。
    for (const name of ["getSnapshot", "getTransaction"] as const) {
      const original = (
        database[name] as (...args: unknown[]) => Promise<unknown>
      ).bind(database);
      jest.spyOn(database, name).mockImplementation((async (
        ...args: unknown[]
      ) => {
        const answer = await original(...args);
        await sleep(50);
        return answer;
      }) as never);
    }
    const opened = await SpannerEventStore.create({ database, tablePrefix });
    if (opened.type === "err") throw new Error(opened.error.message);
    store = opened.value;
  }, 240_000);
  afterAll(async () => {
    jest.restoreAllMocks();
    if (emulator !== undefined) await emulator.stop();
  }, 60_000);

  test.each(STORE_OPERATIONS)(
    "%s lets timers run while Spanner answers slowly",
    async (operation) => {
      const { result, observation } = await observeOperation(
        store,
        operation,
        `measured-${operation}`,
      );
      expect(result.type).toBe("ok");
      expect(observation.ticks).toBeGreaterThanOrEqual(3);
      expect(observation.longestGapMs).toBeLessThan(100);
    },
    30_000,
  );
});
