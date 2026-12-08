import { AggregateId } from "../../../aggregate-id";
import type { EventStore } from "../../../event-store";
import type { EventStoreError } from "../../../event-store-error";
import type { Result } from "../../../result";
import type { ModelState } from "./itf-parser";

export type MbtEventPayload = Readonly<{ seqNr: number }>;
export type MbtSnapshotState = Readonly<{ bits: readonly number[] }>;
export type MbtEventStore = EventStore<MbtEventPayload, MbtSnapshotState>;

export function unwrapOk<T>(
  result: Result<T, EventStoreError>,
  ctx: string,
): T {
  if (result.type === "err") {
    throw new Error(
      `${ctx}: unexpected ${result.error.type}: ${result.error.message}`,
    );
  }
  return result.value;
}

export function aggregateIdOf(aggregateNumber: number): AggregateId {
  return unwrapOk(
    AggregateId.of("mbt", `agg-${aggregateNumber}`),
    `AggregateId.of(${aggregateNumber})`,
  );
}

export function assertEqual<T>(actual: T, expected: T, context: string): void {
  const actualJson = JSON.stringify(actual);
  const expectedJson = JSON.stringify(expected);
  if (actualJson !== expectedJson) {
    throw new Error(
      `${context}: actual=${actualJson} expected=${expectedJson}`,
    );
  }
}

export async function verifyStoreMatchesModel(
  store: MbtEventStore,
  state: ModelState,
  prefix: string,
): Promise<void> {
  for (const [aid, expectedHead] of state.headSeq.entries()) {
    const id = aggregateIdOf(aid);
    const latest = unwrapOk(
      await store.getLatestSnapshotById(id),
      `${prefix} getLatestSnapshotById(${aid})`,
    );
    const expectedSnapSeq = state.snapSeq.get(aid) ?? 0;
    const expectedSnapBits = state.snapBits.get(aid) ?? [];
    if (expectedHead === 0) {
      assertEqual(latest, undefined, `${prefix} agg=${aid} empty head`);
    } else {
      if (latest === undefined) {
        throw new Error(
          `${prefix} agg=${aid} expected head=${expectedHead}, got undefined`,
        );
      }
      assertEqual(latest.headSeqNr, expectedHead, `${prefix} agg=${aid} head`);
      if (expectedSnapSeq === 0) {
        assertEqual(
          latest.snapshot,
          undefined,
          `${prefix} agg=${aid} no snapshot`,
        );
      } else {
        if (latest.snapshot === undefined) {
          throw new Error(
            `${prefix} agg=${aid} expected snapSeq=${expectedSnapSeq}, got undefined`,
          );
        }
        assertEqual(
          latest.snapshot.seqNr,
          expectedSnapSeq,
          `${prefix} agg=${aid} snapSeq`,
        );
        assertEqual(
          latest.snapshot.aggregate.bits,
          expectedSnapBits,
          `${prefix} agg=${aid} snapBits`,
        );
      }
    }
    const events = unwrapOk(
      await store.getEventsByIdSinceSeqNr(id, 1),
      `${prefix} getEvents(${aid}, 1)`,
    );
    assertEqual(
      events.map((event) => event.seqNr),
      state.journal.get(aid) ?? [],
      `${prefix} agg=${aid} journal`,
    );
  }
}
