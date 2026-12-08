import { EventEnvelope } from "../../../event-envelope";
import type { EventStoreError } from "../../../event-store-error";
import type { Result } from "../../../result";
import { SnapshotEnvelope } from "../../../snapshot-envelope";
import {
  type ModelWriteError,
  mapEventStoreErrorToModel,
} from "./error-mapping";
import type { ModelState, ModelWriterState } from "./itf-parser";
import {
  aggregateIdOf,
  assertEqual,
  type MbtEventStore,
  unwrapOk,
} from "./store-verifier";

export type WriterLocal = {
  aid: number;
  observedHeadSeq: number;
  observedHasSnap: boolean;
  observedSnapSeq: number;
  observedSnapBits: readonly number[];
  loadedSeqNr: number;
  loadedBits: readonly number[];
};

export type ReplayStats = {
  traces: number;
  steps: number;
  actions: Record<string, number>;
  conflicts: number;
  retryReads: number;
  retrySuccesses: number;
  gapRejects: number;
  zeroSeqRejects: number;
  snapMismatchRejects: number;
};

export function createEmptyReplayStats(): ReplayStats {
  return {
    traces: 0,
    steps: 0,
    actions: {},
    conflicts: 0,
    retryReads: 0,
    retrySuccesses: 0,
    gapRejects: 0,
    zeroSeqRejects: 0,
    snapMismatchRejects: 0,
  };
}

export function requireLocal(
  locals: ReadonlyMap<number, WriterLocal>,
  writerId: number,
  context: string,
): WriterLocal {
  const local = locals.get(writerId);
  if (local === undefined) {
    throw new Error(`${context}: missing local writer state for ${writerId}`);
  }
  return local;
}

function toModelError(
  result: Result<unknown, EventStoreError>,
): ModelWriteError {
  return result.type === "ok"
    ? "NoError"
    : mapEventStoreErrorToModel(result.error);
}

export async function handlePersist(
  store: MbtEventStore,
  writerId: number,
  withSnapshot: boolean,
  stepIndex: number,
  prevWriter: ModelWriterState,
  currWriter: ModelWriterState,
  locals: Map<number, WriterLocal>,
  stats: ReplayStats,
  prefix: string,
): Promise<void> {
  const local = requireLocal(locals, writerId, prefix);
  const nextSeq = local.loadedSeqNr + 1;
  const event = unwrapOk(
    EventEnvelope.create({
      aggregateId: aggregateIdOf(local.aid),
      seqNr: nextSeq,
      occurredAt: new Date(1700000000000 + stepIndex),
      manifest: "mbt-event",
      payload: { seqNr: nextSeq },
    }),
    `${prefix} EventEnvelope.create`,
  );

  let result: Result<void, EventStoreError>;
  if (withSnapshot) {
    const nextBits = [...new Set([...local.loadedBits, nextSeq])].sort(
      (left, right) => left - right,
    );
    const snapshot = unwrapOk(
      SnapshotEnvelope.create({
        seqNr: nextSeq,
        manifest: "mbt-snap",
        aggregate: { bits: nextBits },
      }),
      `${prefix} SnapshotEnvelope.create`,
    );
    result = await store.persistEventAndSnapshot(event, snapshot);
  } else {
    result = await store.persistEvent(event);
  }

  const actualError = toModelError(result);
  assertEqual(actualError, currWriter.lastError, `${prefix} error`);

  if (actualError === "OptimisticLock") {
    stats.conflicts += 1;
  } else if (actualError === "NoError") {
    if (prevWriter.hadConflict) {
      stats.retrySuccesses += 1;
    }
    locals.delete(writerId);
  }
}

export async function handleGapWrite(
  store: MbtEventStore,
  stepIndex: number,
  prev: ModelState,
  curr: ModelState,
  currWriter: ModelWriterState,
  stats: ReplayStats,
  prefix: string,
): Promise<void> {
  const aid = curr.picks.a;
  if (aid === undefined) throw new Error(`${prefix} missing pick a`);
  const gapSeq = (prev.headSeq.get(aid) ?? 0) + 2;
  const event = unwrapOk(
    EventEnvelope.create({
      aggregateId: aggregateIdOf(aid),
      seqNr: gapSeq,
      occurredAt: new Date(1700000000000 + stepIndex),
      manifest: "mbt-event",
      payload: { seqNr: gapSeq },
    }),
    `${prefix} EventEnvelope.create`,
  );
  const res = await store.persistEvent(event);
  assertEqual(toModelError(res), currWriter.lastError, `${prefix} error`);
  stats.gapRejects += 1;
}

export async function handleZeroSeqWrite(
  store: MbtEventStore,
  stepIndex: number,
  curr: ModelState,
  currWriter: ModelWriterState,
  stats: ReplayStats,
  prefix: string,
): Promise<void> {
  const aid = curr.picks.a;
  if (aid === undefined) throw new Error(`${prefix} missing pick a`);
  const zeroInput = {
    aggregateId: aggregateIdOf(aid),
    seqNr: 0,
    occurredAt: new Date(1700000000000 + stepIndex),
    manifest: "mbt-event",
    payload: { seqNr: 0 },
  };
  assertEqual(
    toModelError(EventEnvelope.create(zeroInput)),
    currWriter.lastError,
    `${prefix} EventEnvelope.create`,
  );
  const directRes = await store.persistEvent(zeroInput);
  assertEqual(
    toModelError(directRes),
    currWriter.lastError,
    `${prefix} store.persistEvent`,
  );
  stats.zeroSeqRejects += 1;
}

export async function handleMismatchedSnapshotWrite(
  store: MbtEventStore,
  writerId: number,
  stepIndex: number,
  currWriter: ModelWriterState,
  locals: ReadonlyMap<number, WriterLocal>,
  stats: ReplayStats,
  prefix: string,
): Promise<void> {
  const local = requireLocal(locals, writerId, prefix);
  const nextSeq = local.loadedSeqNr + 1;
  const event = unwrapOk(
    EventEnvelope.create({
      aggregateId: aggregateIdOf(local.aid),
      seqNr: nextSeq,
      occurredAt: new Date(1700000000000 + stepIndex),
      manifest: "mbt-event",
      payload: { seqNr: nextSeq },
    }),
    `${prefix} EventEnvelope.create`,
  );
  const snapshot = unwrapOk(
    SnapshotEnvelope.create({
      seqNr: nextSeq + 1,
      manifest: "mbt-snap",
      aggregate: { bits: [...local.loadedBits, nextSeq] },
    }),
    `${prefix} SnapshotEnvelope.create`,
  );
  const res = await store.persistEventAndSnapshot(event, snapshot);
  assertEqual(toModelError(res), currWriter.lastError, `${prefix} error`);
  stats.snapMismatchRejects += 1;
}
