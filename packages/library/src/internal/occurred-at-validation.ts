import { EventStoreError } from "../event-store-error";
import { Result } from "../result";

const NANOS_PER_MILLI = BigInt(1000000);
const MIN_NANOS = BigInt("-9223372036854775808");
const MAX_NANOS = BigInt("9223372036854775807");

export function validateOccurredAt(
  occurredAt: unknown,
  seqNr?: number,
): Result<Date, EventStoreError> {
  const violation = (detail: string) =>
    Result.err(
      EventStoreError.contractViolation({
        rule: "T-13",
        detail,
        ...(seqNr !== undefined ? { seqNr } : {}),
      }),
    );
  if (!(occurredAt instanceof Date)) {
    return violation("occurredAt must be a Date");
  }
  const millis = occurredAt.getTime();
  if (Number.isNaN(millis)) {
    return violation("occurredAt must be a valid Date");
  }
  const nanos = BigInt(millis) * NANOS_PER_MILLI;
  if (nanos < MIN_NANOS || nanos > MAX_NANOS) {
    return violation(
      "occurredAt must fit in signed 64-bit nanoseconds since the epoch",
    );
  }
  return Result.ok(new Date(millis));
}

/**
 * 保存されたエポックナノ秒（T-13 の範囲の内側）を Date にする。
 * ミリ秒へは負の無限大の向きに切り下げる。ただし T-13 の下端の近くでは、切り下げると
 * 範囲の外になるので、そのときだけ切り上げる。読んだ封筒をそのまま書き直せるようにするためである。
 */
export function occurredAtFromEpochNanos(nanos: bigint): Date {
  let millis = nanos / NANOS_PER_MILLI;
  if (nanos % NANOS_PER_MILLI < BigInt(0)) millis -= BigInt(1);
  if (millis * NANOS_PER_MILLI < MIN_NANOS) millis += BigInt(1);
  return new Date(Number(millis));
}
