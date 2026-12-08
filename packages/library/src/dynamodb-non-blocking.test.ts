import { EventStore } from "./event-store";
import { DynamoDBLocal } from "./internal/test/dynamodb-local";
import {
  observeOperation,
  STORE_OPERATIONS,
} from "./internal/test/event-loop-watch";

const sleep = (ms: number) =>
  new Promise<void>((resolve) => setTimeout(resolve, ms));

describe("DynamoDB operations do not block the event loop while the SDK waits (L-1)", () => {
  let local: DynamoDBLocal;
  let store: EventStore;
  beforeAll(async () => {
    local = await DynamoDBLocal.start();
    const client = local.createClient();
    // DynamoDB Local の応答を、どの要求も 50ms 遅らせて返す。
    client.middlewareStack.add(
      (next) => async (args) => {
        const output = await next(args);
        await sleep(50);
        return output;
      },
      { step: "build", name: "slowResponse" },
    );
    const opened = await EventStore.createDynamoDB({
      ...(await local.createTables()),
      client,
    });
    if (opened.type === "err") throw new Error(opened.error.message);
    store = opened.value;
  }, 120_000);
  afterAll(async () => {
    if (local !== undefined) await local.stop();
  }, 120_000);

  test.each(STORE_OPERATIONS)(
    "%s lets timers run while DynamoDB answers slowly",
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
