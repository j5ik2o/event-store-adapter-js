import type { ContractRule } from "../../../contract-rule";
import { EventStoreError } from "../../../event-store-error";
import {
  mapEventStoreErrorToModel,
  parseModelWriteError,
} from "./error-mapping";

describe("quint-mbt error-mapping", () => {
  test("maps optimistic-lock-conflict to OptimisticLock", () => {
    const error = EventStoreError.optimisticLockConflict({
      aggregateId: "mbt-agg-1",
      seqNr: 2,
      headSeqNr: 2,
    });
    expect(mapEventStoreErrorToModel(error)).toBe("OptimisticLock");
  });

  test.each([
    ["W-6", "ContractViolationZeroSeq"],
    ["W-8", "ContractViolationGap"],
    ["W-9", "ContractViolationSnapSeq"],
  ] as const)("maps contract-violation %s to %s", (rule, expected) => {
    const error = EventStoreError.contractViolation({ rule, seqNr: 1 });
    expect(mapEventStoreErrorToModel(error)).toBe(expected);
  });

  test.each<ContractRule>([
    "T-2",
    "T-9",
    "T-10",
    "T-11",
    "T-12",
    "T-13",
    "D-7",
    "BT-16",
  ])("throws immediately on unmodeled contract-violation rule %s", (rule) => {
    const error = EventStoreError.contractViolation({ rule, detail: "test" });
    expect(() => mapEventStoreErrorToModel(error)).toThrow(
      `unexpected contract-violation rule=${rule}`,
    );
  });

  test("throws immediately on serialization, configuration, and storage errors", () => {
    expect(() =>
      mapEventStoreErrorToModel(
        EventStoreError.serialization("serialize", "bad payload"),
      ),
    ).toThrow("unexpected EventStoreError type=serialization-error");

    expect(() =>
      mapEventStoreErrorToModel(
        EventStoreError.configuration("path", "invalid path"),
      ),
    ).toThrow("unexpected EventStoreError type=configuration-error");

    expect(() =>
      mapEventStoreErrorToModel(EventStoreError.storage("disk full")),
    ).toThrow("unexpected EventStoreError type=storage-error");
  });

  test("parseModelWriteError validates known tags and rejects unknown ones", () => {
    expect(parseModelWriteError("NoError")).toBe("NoError");
    expect(parseModelWriteError("OptimisticLock")).toBe("OptimisticLock");
    expect(() => parseModelWriteError("UnknownError")).toThrow(
      "unexpected model WriteError tag: UnknownError",
    );
  });
});
