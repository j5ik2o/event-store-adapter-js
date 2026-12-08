import type { EventStoreError } from "../../../event-store-error";

export type ModelWriteError =
  | "NoError"
  | "OptimisticLock"
  | "ContractViolationGap"
  | "ContractViolationZeroSeq"
  | "ContractViolationSnapSeq";

const MODEL_WRITE_ERRORS: ReadonlySet<string> = new Set([
  "NoError",
  "OptimisticLock",
  "ContractViolationGap",
  "ContractViolationZeroSeq",
  "ContractViolationSnapSeq",
]);

export function parseModelWriteError(tag: string): ModelWriteError {
  if (MODEL_WRITE_ERRORS.has(tag)) {
    return tag as ModelWriteError;
  }
  throw new Error(`unexpected model WriteError tag: ${tag}`);
}

export function mapEventStoreErrorToModel(
  error: EventStoreError,
): ModelWriteError {
  switch (error.type) {
    case "optimistic-lock-conflict":
      return "OptimisticLock";
    case "contract-violation":
      switch (error.rule) {
        case "W-6":
          return "ContractViolationZeroSeq";
        case "W-8":
          return "ContractViolationGap";
        case "W-9":
          return "ContractViolationSnapSeq";
        case "T-2":
        case "T-9":
        case "T-10":
        case "T-11":
        case "T-12":
        case "T-13":
        case "D-7":
        case "BT-16":
          throw new Error(
            `unexpected contract-violation rule=${error.rule}: ${error.message}`,
          );
      }
      throw new Error(
        `unhandled contract-violation rule=${String((error as { rule: unknown }).rule)}`,
      );
    case "serialization-error":
    case "configuration-error":
    case "storage-error":
      throw new Error(
        `unexpected EventStoreError type=${error.type}: ${error.message}`,
      );
  }
}
