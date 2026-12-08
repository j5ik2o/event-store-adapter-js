import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { EventStore } from "../../../event-store";
import { Result } from "../../../result";
import { SqliteEventStore } from "../../../sqlite-event-store";
import { generateQuintTraces, type QuintTrace } from "./quint-runner";
import {
  createEmptyReplayStats,
  type MbtEventPayload,
  type MbtEventStore,
  type MbtSnapshotState,
  type ReplayStats,
  replayQuintTrace,
} from "./replay-driver";

const REPO_ROOT = path.resolve(__dirname, "../../../../../..");
const SPEC_PATH = path.join(REPO_ROOT, ".github/quint/dynamodb_occ_mbt.qnt");

const DEFAULT_TRACES = 20;
const DEFAULT_MAX_STEPS = 40;
const DEFAULT_SEED = 7;

function createMemoryStore(): MbtEventStore {
  const result = EventStore.createMemory<MbtEventPayload, MbtSnapshotState>();
  if (result.type === "err") {
    throw new Error(`createMemory failed: ${result.error.message}`);
  }
  return result.value;
}

async function replayAll(
  traces: readonly QuintTrace[],
  createStore: (index: number) => Promise<{
    store: MbtEventStore;
    cleanup: () => void;
  }>,
): Promise<ReplayStats> {
  const stats = createEmptyReplayStats();
  for (let i = 0; i < traces.length; i++) {
    const { store, cleanup } = await createStore(i);
    try {
      await replayQuintTrace(traces[i], store, stats);
    } finally {
      cleanup();
    }
  }
  return stats;
}

async function replayWithSqlite(
  traces: readonly QuintTrace[],
  prefix: string,
): Promise<ReplayStats> {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "quint-mbt-sqlite-"));
  try {
    return await replayAll(traces, async (index) => {
      const dbPath = path.join(tmpDir, `${prefix}_${index}.sqlite`);
      const init = await SqliteEventStore.initialize<
        MbtEventPayload,
        MbtSnapshotState
      >({ path: dbPath });
      if (init.type === "err") {
        throw new Error(`sqlite initialize failed: ${init.error.message}`);
      }
      const created = await SqliteEventStore.create<
        MbtEventPayload,
        MbtSnapshotState
      >({ path: dbPath });
      if (created.type === "err") {
        throw new Error(`sqlite create failed: ${created.error.message}`);
      }
      return {
        store: created.value,
        cleanup: () => {
          created.value.close();
        },
      };
    });
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

describe("Quint ITF MBT: dynamodb_occ_mbt.qnt", () => {
  let stdTraces: readonly QuintTrace[];
  let highContentionTraces: readonly QuintTrace[];

  beforeAll(() => {
    stdTraces = generateQuintTraces({
      specPath: SPEC_PATH,
      mainModule: "dynamodbOccMbt",
      maxSeq: 4,
      nTraces: DEFAULT_TRACES,
      maxSteps: DEFAULT_MAX_STEPS,
      seed: DEFAULT_SEED,
    });
    highContentionTraces = generateQuintTraces({
      specPath: SPEC_PATH,
      mainModule: "dynamodbOccHighContentionMbt",
      maxSeq: 5,
      nTraces: DEFAULT_TRACES,
      maxSteps: DEFAULT_MAX_STEPS,
      seed: DEFAULT_SEED,
    });
  });

  test("MemoryEventStore matches dynamodbOccMbt", async () => {
    const stats = await replayAll(stdTraces, async () => ({
      store: createMemoryStore(),
      cleanup: () => {},
    }));
    expect(stats.traces).toBe(DEFAULT_TRACES);
    expect(stats.steps).toBe(DEFAULT_TRACES * DEFAULT_MAX_STEPS);
    expect(stats.gapRejects).toBeGreaterThan(0);
    expect(stats.zeroSeqRejects).toBeGreaterThan(0);
    expect(stats.snapMismatchRejects).toBeGreaterThan(0);
  });

  test("MemoryEventStore matches dynamodbOccHighContentionMbt with conflict retries", async () => {
    const stats = await replayAll(highContentionTraces, async () => ({
      store: createMemoryStore(),
      cleanup: () => {},
    }));
    expect(stats.traces).toBe(DEFAULT_TRACES);
    expect(stats.steps).toBe(DEFAULT_TRACES * DEFAULT_MAX_STEPS);
    expect(stats.conflicts).toBeGreaterThan(0);
    expect(stats.retryReads).toBeGreaterThan(0);
    expect(stats.retrySuccesses).toBeGreaterThan(0);
  });

  test("SqliteEventStore matches dynamodbOccMbt", async () => {
    const stats = await replayWithSqlite(stdTraces, "std");
    expect(stats.traces).toBe(DEFAULT_TRACES);
    expect(stats.steps).toBe(DEFAULT_TRACES * DEFAULT_MAX_STEPS);
    expect(stats.gapRejects).toBeGreaterThan(0);
    expect(stats.zeroSeqRejects).toBeGreaterThan(0);
    expect(stats.snapMismatchRejects).toBeGreaterThan(0);
  });

  test("SqliteEventStore matches dynamodbOccHighContentionMbt with conflict retries", async () => {
    const stats = await replayWithSqlite(highContentionTraces, "hc");
    expect(stats.traces).toBe(DEFAULT_TRACES);
    expect(stats.steps).toBe(DEFAULT_TRACES * DEFAULT_MAX_STEPS);
    expect(stats.conflicts).toBeGreaterThan(0);
    expect(stats.retryReads).toBeGreaterThan(0);
    expect(stats.retrySuccesses).toBeGreaterThan(0);
  });

  test("negative control 1: detects swallowed optimistic-lock-conflict", async () => {
    await expect(
      replayAll(highContentionTraces, async () => {
        const base = createMemoryStore();
        const broken: MbtEventStore = {
          ...base,
          async persistEvent(event) {
            const res = await base.persistEvent(event);
            if (
              res.type === "err" &&
              res.error.type === "optimistic-lock-conflict"
            ) {
              return Result.ok(undefined);
            }
            return res;
          },
          async persistEventAndSnapshot(event, snapshot) {
            const res = await base.persistEventAndSnapshot(event, snapshot);
            if (
              res.type === "err" &&
              res.error.type === "optimistic-lock-conflict"
            ) {
              return Result.ok(undefined);
            }
            return res;
          },
        };
        return { store: broken, cleanup: () => {} };
      }),
    ).rejects.toThrow('actual="NoError" expected="OptimisticLock"');
  });

  test("negative control 2: detects dropped snapshot persistence via post-step state verification", async () => {
    await expect(
      replayAll(stdTraces, async () => {
        const base = createMemoryStore();
        const broken: MbtEventStore = {
          ...base,
          async persistEventAndSnapshot(event, snapshot) {
            if (event.seqNr !== snapshot.seqNr) {
              return base.persistEventAndSnapshot(event, snapshot);
            }
            return base.persistEvent(event);
          },
        };
        return { store: broken, cleanup: () => {} };
      }),
    ).rejects.toThrow(/expected snapSeq=\d+, got undefined/);
  });
});
