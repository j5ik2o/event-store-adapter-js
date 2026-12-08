import { type ModelWriteError, parseModelWriteError } from "./error-mapping";

type ItfBigInt = Readonly<{ "#bigint": string }>;
type ItfMap<K, V> = Readonly<{ "#map": readonly (readonly [K, V])[] }>;
type ItfVariant<T = unknown> = Readonly<{ tag: string; value: T }>;
type SeqBitsRaw = Readonly<{
  s1: boolean;
  s2: boolean;
  s3: boolean;
  s4: boolean;
  s5: boolean;
}>;
type WriterRaw = Readonly<{
  phase: ItfVariant;
  aid: ItfBigInt;
  observedHeadSeq: ItfBigInt;
  observedHasSnap: boolean;
  observedSnapSeq: ItfBigInt;
  observedSnapBits: SeqBitsRaw;
  loadedSeqNr: ItfBigInt;
  loadedBits: SeqBitsRaw;
  loadedHasDuplicate: boolean;
  hadConflict: boolean;
  lastError: ItfVariant;
}>;

export type ModelWriterState = Readonly<{
  phase: string;
  aid: number;
  observedHeadSeq: number;
  observedHasSnap: boolean;
  observedSnapSeq: number;
  observedSnapBits: readonly number[];
  loadedSeqNr: number;
  loadedBits: readonly number[];
  loadedHasDuplicate: boolean;
  hadConflict: boolean;
  lastError: ModelWriteError;
}>;

export type ModelState = Readonly<{
  actionTaken: string;
  picks: Readonly<{ w?: number; a?: number }>;
  headSeq: ReadonlyMap<number, number>;
  snapSeq: ReadonlyMap<number, number>;
  snapBits: ReadonlyMap<number, readonly number[]>;
  journal: ReadonlyMap<number, readonly number[]>;
  writers: ReadonlyMap<number, ModelWriterState>;
}>;

export function parseItfBigInt(raw: unknown): number {
  if (typeof raw !== "object" || raw === null || !("#bigint" in raw)) {
    throw new Error(`expected ITF #bigint object, got ${JSON.stringify(raw)}`);
  }
  const value = Number((raw as ItfBigInt)["#bigint"]);
  if (!Number.isSafeInteger(value)) {
    throw new Error(`unsafe ITF #bigint: ${(raw as ItfBigInt)["#bigint"]}`);
  }
  return value;
}

export function parseSeqBits(bits: SeqBitsRaw): readonly number[] {
  const result: number[] = [];
  if (bits.s1) result.push(1);
  if (bits.s2) result.push(2);
  if (bits.s3) result.push(3);
  if (bits.s4) result.push(4);
  if (bits.s5) result.push(5);
  return Object.freeze(result);
}

function parseIntMap(raw: unknown, fieldName: string): Map<number, number> {
  if (typeof raw !== "object" || raw === null || !("#map" in raw)) {
    throw new Error(`expected ITF #map for ${fieldName}`);
  }
  const map = new Map<number, number>();
  for (const [key, val] of (raw as ItfMap<unknown, unknown>)["#map"]) {
    map.set(parseItfBigInt(key), parseItfBigInt(val));
  }
  return map;
}

function parseOptionInt(raw: ItfVariant | undefined): number | undefined {
  if (raw === undefined || raw.tag === "None") {
    return undefined;
  }
  if (raw.tag === "Some") {
    return parseItfBigInt(raw.value);
  }
  throw new Error(`unexpected ITF option tag: ${raw.tag}`);
}

function parseJournal(
  raw: unknown,
  aggregates: Iterable<number>,
  maxSeq: number,
): Map<number, readonly number[]> {
  if (typeof raw !== "object" || raw === null || !("#map" in raw)) {
    throw new Error("expected ITF #map for journal");
  }
  const grouped = new Map<number, number[]>();
  for (const a of aggregates) {
    grouped.set(a, []);
  }
  const stride = maxSeq + 1;
  for (const [encodedKey] of (raw as ItfMap<unknown, unknown>)["#map"]) {
    const encoded = parseItfBigInt(encodedKey);
    const aid = Math.floor(encoded / stride);
    const seqNr = encoded % stride;
    const list = grouped.get(aid);
    if (list === undefined) {
      throw new Error(`unexpected journal aggregate id: ${aid}`);
    }
    list.push(seqNr);
  }
  const frozen = new Map<number, readonly number[]>();
  for (const [aid, list] of grouped.entries()) {
    list.sort((left, right) => left - right);
    frozen.set(aid, Object.freeze(list));
  }
  return frozen;
}

function parseWriters(raw: unknown): Map<number, ModelWriterState> {
  if (typeof raw !== "object" || raw === null || !("#map" in raw)) {
    throw new Error("expected ITF #map for writers");
  }
  const writers = new Map<number, ModelWriterState>();
  for (const [writerKey, writerVal] of (raw as ItfMap<unknown, WriterRaw>)[
    "#map"
  ]) {
    writers.set(
      parseItfBigInt(writerKey),
      Object.freeze({
        phase: writerVal.phase.tag,
        aid: parseItfBigInt(writerVal.aid),
        observedHeadSeq: parseItfBigInt(writerVal.observedHeadSeq),
        observedHasSnap: writerVal.observedHasSnap,
        observedSnapSeq: parseItfBigInt(writerVal.observedSnapSeq),
        observedSnapBits: parseSeqBits(writerVal.observedSnapBits),
        loadedSeqNr: parseItfBigInt(writerVal.loadedSeqNr),
        loadedBits: parseSeqBits(writerVal.loadedBits),
        loadedHasDuplicate: writerVal.loadedHasDuplicate,
        hadConflict: writerVal.hadConflict,
        lastError: parseModelWriteError(writerVal.lastError.tag),
      }),
    );
  }
  return writers;
}

export function parseItfState(
  raw: Readonly<Record<string, unknown>>,
  mainModule: string,
  maxSeq: number,
): ModelState {
  const key = (name: string): string => `${mainModule}::occ::${name}`;
  const headSeq = parseIntMap(raw[key("headSeq")], "headSeq");
  const snapSeq = parseIntMap(raw[key("snapSeq")], "snapSeq");

  const snapBitsRaw = raw[key("snapBits")];
  if (
    typeof snapBitsRaw !== "object" ||
    snapBitsRaw === null ||
    !("#map" in snapBitsRaw)
  ) {
    throw new Error("expected ITF #map for snapBits");
  }
  const snapBits = new Map<number, readonly number[]>();
  for (const [aidKey, bitsVal] of (snapBitsRaw as ItfMap<unknown, SeqBitsRaw>)[
    "#map"
  ]) {
    snapBits.set(parseItfBigInt(aidKey), parseSeqBits(bitsVal));
  }

  const journal = parseJournal(raw[key("journal")], headSeq.keys(), maxSeq);
  const writers = parseWriters(raw[key("writers")]);

  const actionTaken = raw["mbt::actionTaken"];
  if (typeof actionTaken !== "string") {
    throw new Error(
      `missing or invalid mbt::actionTaken: ${JSON.stringify(actionTaken)}`,
    );
  }
  const picksRaw = (raw["mbt::nondetPicks"] ?? {}) as Readonly<
    Record<string, ItfVariant | undefined>
  >;

  return Object.freeze({
    actionTaken,
    picks: Object.freeze({
      w: parseOptionInt(picksRaw.w),
      a: parseOptionInt(picksRaw.a),
    }),
    headSeq,
    snapSeq,
    snapBits,
    journal,
    writers,
  });
}

export function parseItfTrace(
  jsonText: string,
  mainModule: string,
  maxSeq: number,
): readonly ModelState[] {
  const parsed = JSON.parse(jsonText) as {
    states?: readonly Readonly<Record<string, unknown>>[];
  };
  if (!Array.isArray(parsed.states) || parsed.states.length === 0) {
    throw new Error("ITF trace has no states");
  }
  return Object.freeze(
    parsed.states.map((state) => parseItfState(state, mainModule, maxSeq)),
  );
}
