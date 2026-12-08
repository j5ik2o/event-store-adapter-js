import { parseItfBigInt, parseItfTrace, parseSeqBits } from "./itf-parser";

describe("quint-mbt itf-parser", () => {
  test("parses #bigint and rejects invalid values", () => {
    expect(parseItfBigInt({ "#bigint": "42" })).toBe(42);
    expect(() => parseItfBigInt("42")).toThrow("expected ITF #bigint object");
    expect(() =>
      parseItfBigInt({ "#bigint": "9999999999999999999999999" }),
    ).toThrow("unsafe ITF #bigint");
  });

  test("parses SeqBits into ascending sequence numbers", () => {
    expect(
      parseSeqBits({ s1: true, s2: false, s3: true, s4: false, s5: true }),
    ).toEqual([1, 3, 5]);
  });

  test("parses a qualified MBT ITF trace with camelCase metadata", () => {
    const traceJson = JSON.stringify({
      states: [
        {
          "dynamodbOccMbt::occ::headSeq": {
            "#map": [
              [{ "#bigint": "1" }, { "#bigint": "2" }],
              [{ "#bigint": "2" }, { "#bigint": "0" }],
            ],
          },
          "dynamodbOccMbt::occ::snapSeq": {
            "#map": [
              [{ "#bigint": "1" }, { "#bigint": "1" }],
              [{ "#bigint": "2" }, { "#bigint": "0" }],
            ],
          },
          "dynamodbOccMbt::occ::snapBits": {
            "#map": [
              [
                { "#bigint": "1" },
                { s1: true, s2: false, s3: false, s4: false, s5: false },
              ],
              [
                { "#bigint": "2" },
                { s1: false, s2: false, s3: false, s4: false, s5: false },
              ],
            ],
          },
          "dynamodbOccMbt::occ::journal": {
            "#map": [
              [{ "#bigint": "7" }, { "#bigint": "2" }],
              [{ "#bigint": "6" }, { "#bigint": "1" }],
            ],
          },
          "dynamodbOccMbt::occ::writers": {
            "#map": [
              [
                { "#bigint": "1" },
                {
                  phase: { tag: "SnapshotReadDone", value: { "#tup": [] } },
                  aid: { "#bigint": "1" },
                  observedHeadSeq: { "#bigint": "2" },
                  observedHasSnap: true,
                  observedSnapSeq: { "#bigint": "1" },
                  observedSnapBits: {
                    s1: true,
                    s2: false,
                    s3: false,
                    s4: false,
                    s5: false,
                  },
                  loadedSeqNr: { "#bigint": "0" },
                  loadedBits: {
                    s1: false,
                    s2: false,
                    s3: false,
                    s4: false,
                    s5: false,
                  },
                  loadedHasDuplicate: false,
                  hadConflict: true,
                  lastError: { tag: "OptimisticLock", value: { "#tup": [] } },
                },
              ],
            ],
          },
          "mbt::actionTaken": "retryReadLatestSnapshot",
          "mbt::nondetPicks": {
            w: { tag: "Some", value: { "#bigint": "1" } },
            a: { tag: "None", value: { "#tup": [] } },
          },
        },
      ],
    });

    const states = parseItfTrace(traceJson, "dynamodbOccMbt", 4);
    expect(states).toHaveLength(1);
    const [state] = states;
    expect(state.actionTaken).toBe("retryReadLatestSnapshot");
    expect(state.picks).toEqual({ w: 1, a: undefined });
    expect(state.headSeq.get(1)).toBe(2);
    expect(state.snapSeq.get(1)).toBe(1);
    expect(state.snapBits.get(1)).toEqual([1]);
    expect(state.journal.get(1)).toEqual([1, 2]);
    expect(state.journal.get(2)).toEqual([]);
    expect(state.writers.get(1)).toEqual({
      phase: "SnapshotReadDone",
      aid: 1,
      observedHeadSeq: 2,
      observedHasSnap: true,
      observedSnapSeq: 1,
      observedSnapBits: [1],
      loadedSeqNr: 0,
      loadedBits: [],
      loadedHasDuplicate: false,
      hadConflict: true,
      lastError: "OptimisticLock",
    });
  });

  test("rejects empty trace or missing mbt::actionTaken", () => {
    expect(() =>
      parseItfTrace(JSON.stringify({ states: [] }), "dynamodbOccMbt", 4),
    ).toThrow("ITF trace has no states");
  });
});
