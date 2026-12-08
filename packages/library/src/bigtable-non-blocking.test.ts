import { BigtableEventStore } from "./bigtable-event-store";
import type { EventStore } from "./event-store";
import { BigtableEmulator } from "./internal/test/bigtable-emulator";
import {
  observeOperation,
  STORE_OPERATIONS,
} from "./internal/test/event-loop-watch";

const sleep = (ms: number) =>
  new Promise<void>((resolve) => setTimeout(resolve, ms));

describe("Bigtable operations do not block the event loop while the SDK waits (L-1)", () => {
  let emulator: BigtableEmulator;
  let store: EventStore;
  beforeAll(async () => {
    emulator = await BigtableEmulator.start();
    const input = {
      bigtable: emulator.bigtable,
      instanceId: emulator.instanceId,
      tables: await emulator.createTables(),
      // どの要求も、送る前に 50ms 待ってからトークンを返す。
      accessToken: async () => {
        await sleep(50);
        return "test-token";
      },
    };
    const initialized = await BigtableEventStore.initialize(input);
    if (initialized.type === "err") throw new Error(initialized.error.message);
    const opened = await BigtableEventStore.create(input);
    if (opened.type === "err") throw new Error(opened.error.message);
    store = opened.value;
  }, 300_000);
  afterAll(async () => {
    if (emulator !== undefined) await emulator.stop();
  }, 60_000);

  test.each(STORE_OPERATIONS)(
    "%s lets timers run while Bigtable answers slowly",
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
