import { EventStore } from "../../event-store";
import {
  observeEventLoop,
  observeOperation,
  STORE_OPERATIONS,
} from "./event-loop-watch";

const sleep = (ms: number) =>
  new Promise<void>((resolve) => setTimeout(resolve, ms));

describe("observeEventLoop", () => {
  test("timers keep running while the observed run awaits a timer", async () => {
    const { observation } = await observeEventLoop(() => sleep(60));
    expect(observation.ticks).toBeGreaterThanOrEqual(3);
    expect(observation.longestGapMs).toBeLessThan(100);
  });

  test("a synchronous wait inside the observed run shows up as a long gap", async () => {
    const { observation } = await observeEventLoop(async () => {
      await sleep(10);
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 200);
      await sleep(10);
    });
    expect(observation.longestGapMs).toBeGreaterThanOrEqual(200);
  });
});

describe("observeOperation", () => {
  test.each(STORE_OPERATIONS)(
    "%s succeeds on the memory store after its own preparation",
    async (operation) => {
      const store = EventStore.createMemory();
      if (store.type === "err") throw new Error(store.error.message);
      const { result } = await observeOperation(store.value, operation, "a");
      expect(result.type).toBe("ok");
    },
  );
});
