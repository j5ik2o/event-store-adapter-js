import type { ModelState, ModelWriterState } from "./itf-parser";
import type { QuintTrace } from "./quint-runner";
import {
  aggregateIdOf,
  assertEqual,
  type MbtEventStore,
  unwrapOk,
  verifyStoreMatchesModel,
} from "./store-verifier";
import {
  handleGapWrite,
  handleMismatchedSnapshotWrite,
  handlePersist,
  handleZeroSeqWrite,
  type ReplayStats,
  requireLocal,
  type WriterLocal,
} from "./write-handlers";

export type {
  MbtEventPayload,
  MbtEventStore,
  MbtSnapshotState,
} from "./store-verifier";
export { createEmptyReplayStats, type ReplayStats } from "./write-handlers";

function requireWriter(
  state: ModelState,
  writerId: number,
  context: string,
): ModelWriterState {
  const writer = state.writers.get(writerId);
  if (writer === undefined) {
    throw new Error(`${context}: missing writer ${writerId}`);
  }
  return writer;
}

async function handleReadLatestSnapshot(
  store: MbtEventStore,
  writerId: number,
  aggregateNumber: number,
  currWriter: ModelWriterState,
  locals: Map<number, WriterLocal>,
  prefix: string,
): Promise<void> {
  const latest = unwrapOk(
    await store.getLatestSnapshotById(aggregateIdOf(aggregateNumber)),
    prefix,
  );
  const observedHeadSeq = latest?.headSeqNr ?? 0;
  const observedHasSnap = latest?.snapshot !== undefined;
  const observedSnapSeq = latest?.snapshot?.seqNr ?? 0;
  const observedSnapBits = latest?.snapshot
    ? [...latest.snapshot.aggregate.bits]
    : [];

  assertEqual(observedHeadSeq, currWriter.observedHeadSeq, `${prefix} head`);
  assertEqual(observedHasSnap, currWriter.observedHasSnap, `${prefix} hasSnap`);
  assertEqual(observedSnapSeq, currWriter.observedSnapSeq, `${prefix} snapSeq`);
  assertEqual(
    observedSnapBits,
    currWriter.observedSnapBits,
    `${prefix} snapBits`,
  );

  locals.set(writerId, {
    aid: aggregateNumber,
    observedHeadSeq,
    observedHasSnap,
    observedSnapSeq,
    observedSnapBits,
    loadedSeqNr: 0,
    loadedBits: [],
  });
}

async function handleReadEventsSince(
  store: MbtEventStore,
  writerId: number,
  currWriter: ModelWriterState,
  locals: Map<number, WriterLocal>,
  prefix: string,
): Promise<void> {
  const local = requireLocal(locals, writerId, prefix);
  const useSnap = local.observedHeadSeq > 0 && local.observedHasSnap;
  const startSeq = useSnap ? local.observedSnapSeq + 1 : 1;
  const baseSeq = useSnap ? local.observedSnapSeq : 0;
  const baseBits = useSnap ? [...local.observedSnapBits] : [];

  const events = unwrapOk(
    await store.getEventsByIdSinceSeqNr(aggregateIdOf(local.aid), startSeq),
    prefix,
  );
  const seen = new Set<number>(baseBits);
  let hasDuplicate = false;
  for (const event of events) {
    if (seen.has(event.seqNr)) {
      hasDuplicate = true;
    }
    seen.add(event.seqNr);
  }
  const restoredBits = [...seen].sort((left, right) => left - right);
  const restoredSeq =
    events.length > 0
      ? Math.max(baseSeq, ...events.map((event) => event.seqNr))
      : baseSeq;

  assertEqual(hasDuplicate, currWriter.loadedHasDuplicate, `${prefix} dup`);
  assertEqual(restoredSeq, currWriter.loadedSeqNr, `${prefix} loadedSeqNr`);
  assertEqual(restoredBits, currWriter.loadedBits, `${prefix} loadedBits`);

  local.loadedSeqNr = restoredSeq;
  local.loadedBits = restoredBits;
}

async function executeStep(
  store: MbtEventStore,
  traceName: string,
  stepIndex: number,
  prev: ModelState,
  curr: ModelState,
  locals: Map<number, WriterLocal>,
  stats: ReplayStats,
): Promise<void> {
  const action = curr.actionTaken;
  const writerId = curr.picks.w;
  const prefix = `${traceName} step=${stepIndex} ${action}`;
  if (writerId === undefined) throw new Error(`${prefix}: missing pick w`);

  stats.steps += 1;
  stats.actions[action] = (stats.actions[action] ?? 0) + 1;
  const prevWriter = requireWriter(prev, writerId, prefix);
  const currWriter = requireWriter(curr, writerId, prefix);

  switch (action) {
    case "readLatestSnapshot": {
      const aid = curr.picks.a;
      if (aid === undefined) throw new Error(`${prefix}: missing pick a`);
      await handleReadLatestSnapshot(
        store,
        writerId,
        aid,
        currWriter,
        locals,
        prefix,
      );
      break;
    }
    case "retryReadLatestSnapshot":
      stats.retryReads += 1;
      await handleReadLatestSnapshot(
        store,
        writerId,
        prevWriter.aid,
        currWriter,
        locals,
        prefix,
      );
      break;
    case "readEventsSince":
      await handleReadEventsSince(store, writerId, currWriter, locals, prefix);
      break;
    case "persistEvent":
      await handlePersist(
        store,
        writerId,
        false,
        stepIndex,
        prevWriter,
        currWriter,
        locals,
        stats,
        prefix,
      );
      break;
    case "persistEventAndSnapshot":
      await handlePersist(
        store,
        writerId,
        true,
        stepIndex,
        prevWriter,
        currWriter,
        locals,
        stats,
        prefix,
      );
      break;
    case "finishReadOnly":
      locals.delete(writerId);
      break;
    case "attemptGapWrite":
      await handleGapWrite(
        store,
        stepIndex,
        prev,
        curr,
        currWriter,
        stats,
        prefix,
      );
      break;
    case "attemptZeroSeqWrite":
      await handleZeroSeqWrite(
        store,
        stepIndex,
        curr,
        currWriter,
        stats,
        prefix,
      );
      break;
    case "attemptMismatchedSnapshotWrite":
      await handleMismatchedSnapshotWrite(
        store,
        writerId,
        stepIndex,
        currWriter,
        locals,
        stats,
        prefix,
      );
      break;
    default:
      throw new Error(`${prefix}: unknown MBT action`);
  }

  await verifyStoreMatchesModel(store, curr, prefix);
}

export async function replayQuintTrace(
  trace: QuintTrace,
  store: MbtEventStore,
  stats: ReplayStats,
): Promise<void> {
  const locals = new Map<number, WriterLocal>();
  await verifyStoreMatchesModel(store, trace.states[0], `${trace.name} step=0`);
  stats.traces += 1;

  for (let i = 1; i < trace.states.length; i++) {
    await executeStep(
      store,
      trace.name,
      i,
      trace.states[i - 1],
      trace.states[i],
      locals,
      stats,
    );
  }
}
