// -*- mode: Bluespec; -*-
//
// event-store-adapter-js の dynamodb_occ.qnt に対する ITF Model-Based Testing (MBT) 用ラッパー。
// 既存の dynamodb_occ.qnt / dynamodb_occ_test.qnt / quint-verify.json を無変更に保ったまま、
// DynamoDB の BatchGetItem 非原子性専用 2 相読取り（readHeadFirst / readSnapshotSecond /
// readSnapshotFirst / readHeadSecond / retryAfterConflict）を除外し、公開 EventStore API の
// getLatestSnapshotById に 1:1 対応する単一ステップ原子的読取り（readLatestSnapshot /
// retryReadLatestSnapshot）を含む 9 アクションを stepMbt として定義する。
//
// Conflict 状態は occ::persistEvent / occ::persistEventAndSnapshot（内部の occ::persistTx）が
// OptimisticLock 発生時に生成し、retryReadLatestSnapshot が同一集約を再読込みして
// SnapshotReadDone へ遷移させる。

module dynamodbOccMbt {
  import dynamodb_occ(
    AGGREGATES = 1.to(2),
    WRITERS = 1.to(3),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ) as occ from "./dynamodb_occ"

  action init = occ::init
  val safety = occ::safety

  // 単一ステップ原子的 getLatestSnapshotById（Idle -> SnapshotReadDone）
  action readLatestSnapshot(w: int, a: int): bool = all {
    occ::WRITERS.contains(w),
    occ::AGGREGATES.contains(a),
    occ::writers.get(w).phase == occ::Idle,
    val hSeq = occ::headSeq.get(a)
    val curSnapSeq = occ::snapSeq.get(a)
    val hasSnap = hSeq > 0 and curSnapSeq > 0
    val obsSnapSeq = if (hasSnap) curSnapSeq else 0
    val obsSnapBits = if (hasSnap) occ::snapBits.get(a) else occ::emptyBits
    val nextW = {
      ...occ::idleWriter,
      phase: occ::SnapshotReadDone,
      aid: a,
      observedHeadSeq: hSeq,
      observedHasSnap: hasSnap,
      observedSnapSeq: obsSnapSeq,
      observedSnapBits: obsSnapBits,
    }
    all {
      occ::journal' = occ::journal,
      occ::headSeq' = occ::headSeq,
      occ::headLastEventId' = occ::headLastEventId,
      occ::snapSeq' = occ::snapSeq,
      occ::snapBits' = occ::snapBits,
      occ::writers' = occ::writers.put(w, nextW),
      occ::nextEventId' = occ::nextEventId,
      occ::commitLog' = occ::commitLog,
      occ::commitCount' = occ::commitCount,
      occ::flags' = occ::flags,
    },
  }

  // 単一ステップ原子的競合後リトライ読取り（Conflict -> SnapshotReadDone）
  action retryReadLatestSnapshot(w: int): bool = all {
    occ::WRITERS.contains(w),
    occ::writers.get(w).phase == occ::Conflict,
    val curW = occ::writers.get(w)
    val a = curW.aid
    val hSeq = occ::headSeq.get(a)
    val curSnapSeq = occ::snapSeq.get(a)
    val hasSnap = hSeq > 0 and curSnapSeq > 0
    val obsSnapSeq = if (hasSnap) curSnapSeq else 0
    val obsSnapBits = if (hasSnap) occ::snapBits.get(a) else occ::emptyBits
    val nextW = {
      ...occ::idleWriter,
      phase: occ::SnapshotReadDone,
      aid: a,
      observedHeadSeq: hSeq,
      observedHasSnap: hasSnap,
      observedSnapSeq: obsSnapSeq,
      observedSnapBits: obsSnapBits,
      hadConflict: true,
    }
    all {
      occ::journal' = occ::journal,
      occ::headSeq' = occ::headSeq,
      occ::headLastEventId' = occ::headLastEventId,
      occ::snapSeq' = occ::snapSeq,
      occ::snapBits' = occ::snapBits,
      occ::writers' = occ::writers.put(w, nextW),
      occ::nextEventId' = occ::nextEventId,
      occ::commitLog' = occ::commitLog,
      occ::commitCount' = occ::commitCount,
      occ::flags' = occ::flags,
    },
  }

  action readEventsSince(w: int): bool = occ::readEventsSince(w)
  action persistEvent(w: int): bool = occ::persistEvent(w)
  action persistEventAndSnapshot(w: int): bool = occ::persistEventAndSnapshot(w)
  action finishReadOnly(w: int): bool = occ::finishReadOnly(w)
  action attemptGapWrite(w: int, a: int): bool = occ::attemptGapWrite(w, a)
  action attemptZeroSeqWrite(w: int, a: int): bool = occ::attemptZeroSeqWrite(w, a)
  action attemptMismatchedSnapshotWrite(w: int): bool = occ::attemptMismatchedSnapshotWrite(w)

  action stepMbt: bool = any {
    nondet w = occ::WRITERS.oneOf()
    nondet a = occ::AGGREGATES.oneOf()
    readLatestSnapshot(w, a),
    nondet w = occ::WRITERS.oneOf()
    readEventsSince(w),
    nondet w = occ::WRITERS.oneOf()
    persistEvent(w),
    nondet w = occ::WRITERS.oneOf()
    persistEventAndSnapshot(w),
    nondet w = occ::WRITERS.oneOf()
    retryReadLatestSnapshot(w),
    nondet w = occ::WRITERS.oneOf()
    finishReadOnly(w),
    nondet w = occ::WRITERS.oneOf()
    nondet a = occ::AGGREGATES.oneOf()
    attemptGapWrite(w, a),
    nondet w = occ::WRITERS.oneOf()
    nondet a = occ::AGGREGATES.oneOf()
    attemptZeroSeqWrite(w, a),
    nondet w = occ::WRITERS.oneOf()
    attemptMismatchedSnapshotWrite(w),
  }
}

module dynamodbOccHighContentionMbt {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(3),
    MAX_SEQ = 5,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ) as occ from "./dynamodb_occ"

  action init = occ::init
  val safety = occ::safety

  action readLatestSnapshot(w: int, a: int): bool = all {
    occ::WRITERS.contains(w),
    occ::AGGREGATES.contains(a),
    occ::writers.get(w).phase == occ::Idle,
    val hSeq = occ::headSeq.get(a)
    val curSnapSeq = occ::snapSeq.get(a)
    val hasSnap = hSeq > 0 and curSnapSeq > 0
    val obsSnapSeq = if (hasSnap) curSnapSeq else 0
    val obsSnapBits = if (hasSnap) occ::snapBits.get(a) else occ::emptyBits
    val nextW = {
      ...occ::idleWriter,
      phase: occ::SnapshotReadDone,
      aid: a,
      observedHeadSeq: hSeq,
      observedHasSnap: hasSnap,
      observedSnapSeq: obsSnapSeq,
      observedSnapBits: obsSnapBits,
    }
    all {
      occ::journal' = occ::journal,
      occ::headSeq' = occ::headSeq,
      occ::headLastEventId' = occ::headLastEventId,
      occ::snapSeq' = occ::snapSeq,
      occ::snapBits' = occ::snapBits,
      occ::writers' = occ::writers.put(w, nextW),
      occ::nextEventId' = occ::nextEventId,
      occ::commitLog' = occ::commitLog,
      occ::commitCount' = occ::commitCount,
      occ::flags' = occ::flags,
    },
  }

  action retryReadLatestSnapshot(w: int): bool = all {
    occ::WRITERS.contains(w),
    occ::writers.get(w).phase == occ::Conflict,
    val curW = occ::writers.get(w)
    val a = curW.aid
    val hSeq = occ::headSeq.get(a)
    val curSnapSeq = occ::snapSeq.get(a)
    val hasSnap = hSeq > 0 and curSnapSeq > 0
    val obsSnapSeq = if (hasSnap) curSnapSeq else 0
    val obsSnapBits = if (hasSnap) occ::snapBits.get(a) else occ::emptyBits
    val nextW = {
      ...occ::idleWriter,
      phase: occ::SnapshotReadDone,
      aid: a,
      observedHeadSeq: hSeq,
      observedHasSnap: hasSnap,
      observedSnapSeq: obsSnapSeq,
      observedSnapBits: obsSnapBits,
      hadConflict: true,
    }
    all {
      occ::journal' = occ::journal,
      occ::headSeq' = occ::headSeq,
      occ::headLastEventId' = occ::headLastEventId,
      occ::snapSeq' = occ::snapSeq,
      occ::snapBits' = occ::snapBits,
      occ::writers' = occ::writers.put(w, nextW),
      occ::nextEventId' = occ::nextEventId,
      occ::commitLog' = occ::commitLog,
      occ::commitCount' = occ::commitCount,
      occ::flags' = occ::flags,
    },
  }

  action readEventsSince(w: int): bool = occ::readEventsSince(w)
  action persistEvent(w: int): bool = occ::persistEvent(w)
  action persistEventAndSnapshot(w: int): bool = occ::persistEventAndSnapshot(w)
  action finishReadOnly(w: int): bool = occ::finishReadOnly(w)
  action attemptGapWrite(w: int, a: int): bool = occ::attemptGapWrite(w, a)
  action attemptZeroSeqWrite(w: int, a: int): bool = occ::attemptZeroSeqWrite(w, a)
  action attemptMismatchedSnapshotWrite(w: int): bool = occ::attemptMismatchedSnapshotWrite(w)

  action stepMbt: bool = any {
    nondet w = occ::WRITERS.oneOf()
    nondet a = occ::AGGREGATES.oneOf()
    readLatestSnapshot(w, a),
    nondet w = occ::WRITERS.oneOf()
    readEventsSince(w),
    nondet w = occ::WRITERS.oneOf()
    persistEvent(w),
    nondet w = occ::WRITERS.oneOf()
    persistEventAndSnapshot(w),
    nondet w = occ::WRITERS.oneOf()
    retryReadLatestSnapshot(w),
    nondet w = occ::WRITERS.oneOf()
    finishReadOnly(w),
    nondet w = occ::WRITERS.oneOf()
    nondet a = occ::AGGREGATES.oneOf()
    attemptGapWrite(w, a),
    nondet w = occ::WRITERS.oneOf()
    nondet a = occ::AGGREGATES.oneOf()
    attemptZeroSeqWrite(w, a),
    nondet w = occ::WRITERS.oneOf()
    attemptMismatchedSnapshotWrite(w),
  }
}
