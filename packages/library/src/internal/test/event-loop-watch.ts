import type { EventStore } from "../../event-store";
import type { EventStoreError } from "../../event-store-error";
import type { Result } from "../../result";

export type EventLoopObservation = Readonly<{
  ticks: number;
  longestGapMs: number;
}>;

/** run の実行中に 5ms ごとのタイマーが動いた回数と、タイマーの間の最長の空きを測る。 */
export async function observeEventLoop<T>(
  run: () => Promise<T>,
): Promise<Readonly<{ value: T; observation: EventLoopObservation }>> {
  let ticks = 0;
  let longestGapMs = 0;
  let last = performance.now();
  const record = () => {
    const now = performance.now();
    longestGapMs = Math.max(longestGapMs, now - last);
    last = now;
  };
  const timer = setInterval(() => {
    ticks += 1;
    record();
  }, 5);
  try {
    const value = await run();
    record();
    return { value, observation: { ticks, longestGapMs } };
  } finally {
    clearInterval(timer);
  }
}

export const STORE_OPERATIONS = [
  "persistEvent",
  "persistEventAndSnapshot",
  "getLatestSnapshotById",
  "getEventsByIdSinceSeqNr",
] as const;
export type StoreOperation = (typeof STORE_OPERATIONS)[number];

const OCCURRED_AT = new Date("2026-11-12T00:00:00.123Z");
const eventOf = (value: string, seqNr: number) => ({
  aggregateId: { typeName: "Order", value },
  seqNr,
  occurredAt: OCCURRED_AT,
  manifest: "event/v1",
  payload: { seqNr },
});
const snapshotOf = (seqNr: number) => ({
  seqNr,
  manifest: "snapshot/v1",
  aggregate: { seqNr },
});

const expectOk = <T>(result: Result<T, EventStoreError>): T => {
  if (result.type === "err") throw new Error(result.error.message);
  return result.value;
};

/**
 * 集約 value に前提の行を書いてから、operation を 1 回だけ測りながら呼ぶ。
 * 前提の書き込みは測らない。
 */
export async function observeOperation(
  store: EventStore,
  operation: StoreOperation,
  value: string,
): Promise<
  Readonly<{
    result: Result<unknown, EventStoreError>;
    observation: EventLoopObservation;
  }>
> {
  const aggregateId = { typeName: "Order", value };
  let run: () => Promise<Result<unknown, EventStoreError>>;
  switch (operation) {
    case "persistEvent":
      run = () => store.persistEvent(eventOf(value, 1));
      break;
    case "persistEventAndSnapshot":
      expectOk(await store.persistEvent(eventOf(value, 1)));
      run = () =>
        store.persistEventAndSnapshot(eventOf(value, 2), snapshotOf(2));
      break;
    case "getLatestSnapshotById":
      expectOk(
        await store.persistEventAndSnapshot(eventOf(value, 1), snapshotOf(1)),
      );
      run = () => store.getLatestSnapshotById(aggregateId);
      break;
    case "getEventsByIdSinceSeqNr":
      expectOk(await store.persistEvent(eventOf(value, 1)));
      expectOk(await store.persistEvent(eventOf(value, 2)));
      run = () => store.getEventsByIdSinceSeqNr(aggregateId, 1);
      break;
  }
  const { value: result, observation } = await observeEventLoop(run);
  return { result, observation };
}
