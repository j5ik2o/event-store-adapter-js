// -*- mode: Bluespec; -*-
// dynamodb_occ.qnt の決定論的経路テスト・witness 到達性テスト・負の対照テスト。
// 実行:
//   quint test dynamodb_occ_test.qnt --main=dynamodbOccPathsTest
//   quint test dynamodb_occ_test.qnt --main=dynamodbOccVerifyPathsTest
//   quint test dynamodb_occ_test.qnt --main=replayFromHeadBugTest

module dynamodbOccPathsTest {
  import dynamodb_occ(
    AGGREGATES = 1.to(2),
    WRITERS = 1.to(3),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ).* from "./dynamodb_occ"

  // ヘルパ：ライター w が集約 a を通常順（head → snapshot → events）で読み切る
  action loadNormal(w: int, a: int): bool =
    readHeadFirst(w, a)
      .then(readSnapshotSecond(w))
      .then(readEventsSince(w))

  // 1. イベントのみの連続永続化（seq 1 -> 2 -> 3）と復元確認
  run happyPersistEventTest =
    init
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      .expect(headSeq.get(1) == 1 and wEventOnlyCommitted and safety)
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      .expect(headSeq.get(1) == 2 and safety)
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      .expect(headSeq.get(1) == 3
              and snapSeq.get(1) == 0
              and commitCount.get(1) == 3
              and wReplayCompleted
              and safety)
      .then(loadNormal(2, 1))
      .expect(writers.get(2).loadedSeqNr == 3
              and writers.get(2).loadedBits == prefixBits(commitCount.get(1))
              and not(writers.get(2).loadedHasDuplicate)
              and safety)
      .then(finishReadOnly(2))
      .expect(writers.get(2).phase == Idle and safety)

  // 2. イベント＋スナップショット永続化と、その後のイベント追記からの復元
  run persistEventAndSnapshotReplayTest =
    init
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      .expect(headSeq.get(1) == 2
              and snapSeq.get(1) == 2
              and wEventAndSnapCommitted
              and safety)
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      .expect(headSeq.get(1) == 3
              and snapSeq.get(1) == 2
              and safety)
      .then(loadNormal(2, 1))
      .expect(writers.get(2).observedHeadSeq == 3
              and writers.get(2).observedHasSnap
              and writers.get(2).observedSnapSeq == 2
              and writers.get(2).loadedSeqNr == 3
              and writers.get(2).loadedBits == prefixBits(commitCount.get(1))
              and not(writers.get(2).loadedHasDuplicate)
              and safety)

  // 3. 並列競合（optimistic-lock-conflict）→ 再読込み → 再試行成功（ロストアップデートなし）
  run concurrentConflictAndRetryTest =
    init
      // まず seq 1 を確定
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      // ライター 1 と 2 が同時に seq 1 を読み、どちらも seq 2 を狙う
      .then(loadNormal(1, 1))
      .then(loadNormal(2, 1))
      .then(persistEvent(1))
      .expect(headSeq.get(1) == 2 and safety)
      // ライター 2 の seq 2 書込みは head の seq_nr = :prev 不成立で OptimisticLock
      .then(persistEvent(2))
      .expect(writers.get(2).phase == Conflict
              and writers.get(2).lastError == OptimisticLock
              and headSeq.get(1) == 2
              and wConflictObserved
              and safety)
      // ライター 2 が再読込みして seq 3 で再試行し成功
      .then(retryAfterConflict(2))
      .then(readSnapshotSecond(2))
      .then(readEventsSince(2))
      .expect(writers.get(2).loadedSeqNr == 2 and safety)
      .then(persistEventAndSnapshot(2))
      .expect(headSeq.get(1) == 3
              and snapSeq.get(1) == 3
              and writers.get(2).phase == Idle
              and wConflictThenRetrySucceeded
              and safety)

  // 4. 非原子的 BatchGetItem で snapshot が head より先に進む（conformance: dynamodb-snapshot-ahead-of-head / R-8）
  run nonAtomicReadSnapshotAheadOfHeadTest =
    init
      // e1 + s1 を確定
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      // ライター 2 が head（seq=1）を先に読む
      .then(readHeadFirst(2, 1))
      .expect(writers.get(2).observedHeadSeq == 1 and safety)
      // 合間にライター 1 が e2 + s2 を確定
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      // ライター 2 が snapshot（seq=2）を読む → snapSeq (2) > headSeq (1)
      .then(readSnapshotSecond(2))
      .expect(writers.get(2).observedHeadSeq == 1
              and writers.get(2).observedSnapSeq == 2
              and wSnapAheadOfHeadObserved
              and safety)
      // さらにライター 1 が e3 を確定
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      // ライター 2 は snapshot.seqNr + 1 (= 3) から journal を読んで完全復元する
      .then(readEventsSince(2))
      .expect(writers.get(2).loadedSeqNr == 3
              and writers.get(2).loadedBits == prefixBits(commitCount.get(1))
              and not(writers.get(2).loadedHasDuplicate)
              and safety)

  // 5. 非原子的 BatchGetItem 逆順（snapshot 先読み → head 後読み）での head 先行ケース
  run nonAtomicReadHeadAheadOfSnapshotTest =
    init
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      // ライター 2 が snapshot（seq=1）を先に読む
      .then(readSnapshotFirst(2, 1))
      // 合間にライター 1 が e2（イベントのみ）を確定
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      // ライター 2 が head（seq=2）を読む → headSeq (2) > snapSeq (1)
      .then(readHeadSecond(2))
      .expect(writers.get(2).observedHeadSeq == 2
              and writers.get(2).observedSnapSeq == 1
              and safety)
      // snapshot.seqNr + 1 (= 2) から journal を読んで e2 を補完し完全復元
      .then(readEventsSince(2))
      .expect(writers.get(2).loadedSeqNr == 2
              and writers.get(2).loadedBits == prefixBits(commitCount.get(1))
              and not(writers.get(2).loadedHasDuplicate)
              and safety)

  // 6. R-1：head 不存在時に snapshot が合間に書かれても Result.ok(undefined) 扱い（空から replay して完全復元）
  run noHeadReturnsNoneTest =
    init
      .then(readHeadFirst(2, 1))
      .expect(writers.get(2).observedHeadSeq == 0 and safety)
      // 合間にライター 1 が e1 + s1 を確定
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      // ライター 2 は head が 0 だったため R-1 で snapshot を返さず undefined、replayFrom=1 で全件復元
      .then(readSnapshotSecond(2))
      .expect(not(writers.get(2).observedHasSnap) and safety)
      .then(readEventsSince(2))
      .expect(writers.get(2).loadedSeqNr == 1
              and writers.get(2).loadedBits == prefixBits(commitCount.get(1))
              and not(writers.get(2).loadedHasDuplicate)
              and safety)

  // 7. W-8（ギャップ書込み）・W-6（seq=0）・W-9（snapshot.seqNr 不一致）の拒否とストア不変
  run contractViolationsRejectedTest =
    init
      // W-6: seqNr === 0
      .then(attemptZeroSeqWrite(1, 1))
      .expect(writers.get(1).lastError == ContractViolationZeroSeq
              and headSeq.get(1) == 0
              and wInvalidInputRejected
              and safety)
      // W-8: 空集約への seqNr === 2（ギャップ）
      .then(attemptGapWrite(1, 1))
      .expect(writers.get(1).lastError == ContractViolationGap
              and headSeq.get(1) == 0
              and wGapRejected
              and safety)
      // seq 1 を正常確定してから W-9（snapshot.seqNr !== event.seqNr）を試行
      .then(loadNormal(1, 1))
      .then(persistEvent(1))
      .then(loadNormal(1, 1))
      .then(attemptMismatchedSnapshotWrite(1))
      .expect(writers.get(1).lastError == ContractViolationSnapSeq
              and headSeq.get(1) == 1
              and snapSeq.get(1) == 0
              and safety)

  // 8. 複数集約の独立性（DY-19）：集約 1 と集約 2 の並列操作が互いに干渉しない
  run multiAggregateIsolationTest =
    init
      .then(loadNormal(1, 1))
      .then(loadNormal(2, 2))
      .then(persistEventAndSnapshot(1))
      .then(persistEvent(2))
      .expect(headSeq.get(1) == 1
              and headSeq.get(2) == 1
              and snapSeq.get(1) == 1
              and snapSeq.get(2) == 0
              and commitLog.get(eventKey(1, 1)) != commitLog.get(eventKey(2, 1))
              and safety)
}

// Apalache 検証構成（AGGREGATES = Set(1), WRITERS = 1.to(2), MAX_SEQ = 3）向けの
// 事前初期状態到達性・有界ステップ到達性テスト。
module dynamodbOccVerifyPathsTest {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 3,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ).* from "./dynamodb_occ"

  action loadNormal(w: int, a: int): bool =
    readHeadFirst(w, a)
      .then(readSnapshotSecond(w))
      .then(readEventsSince(w))

  // 1. initSeeded が init から正規遷移のみで到達可能な状態であることを確認
  run seededStateReachableFromInitTest =
    init
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      .then(loadNormal(1, 1))
      .then(loadNormal(2, 1))
      .expect(journal == Map(eventKey(1, 1) -> 1)
              and headSeq.get(1) == 1
              and headLastEventId.get(1) == 1
              and snapSeq.get(1) == 1
              and snapBits.get(1) == prefixBits(1)
              and writers.get(1).phase == ReadyToWrite
              and writers.get(1).loadedSeqNr == 1
              and not(writers.get(1).loadedHasDuplicate)
              and writers.get(2).phase == ReadyToWrite
              and writers.get(2).loadedSeqNr == 1
              and not(writers.get(2).loadedHasDuplicate)
              and nextEventId == 2
              and commitLog == Map(eventKey(1, 1) -> 1)
              and commitCount.get(1) == 1
              and flags.hasEventAndSnapCommit
              and flags.hasReplayedRead
              and safety)

  // 2. initAfterConflict が init から正規遷移のみで到達可能な状態であることを確認
  run afterConflictStateReachableFromInitTest =
    init
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      .then(loadNormal(1, 1))
      .then(loadNormal(2, 1))
      .then(persistEvent(1))
      .then(persistEvent(2))
      .expect(journal == Map(eventKey(1, 1) -> 1, eventKey(1, 2) -> 2)
              and headSeq.get(1) == 2
              and headLastEventId.get(1) == 2
              and snapSeq.get(1) == 1
              and snapBits.get(1) == prefixBits(1)
              and writers.get(1) == idleWriter
              and writers.get(2).phase == Conflict
              and writers.get(2).hadConflict
              and not(writers.get(2).loadedHasDuplicate)
              and writers.get(2).lastError == OptimisticLock
              and nextEventId == 3
              and commitLog == Map(eventKey(1, 1) -> 1, eventKey(1, 2) -> 2)
              and commitCount.get(1) == 2
              and flags.hasEventOnlyCommit
              and flags.hasEventAndSnapCommit
              and flags.hasReplayedRead
              and flags.hasConflict
              and safety)

  // 3. dynamodbOccContentionVerify（max_steps=4）で競合書込みが 2 ステップで到達可能
  run contentionConflictReachableIn2StepsTest =
    initSeeded
      .then(persistEvent(1))
      .then(persistEvent(2))
      .expect(headSeq.get(1) == 2
              and writers.get(2).phase == Conflict
              and writers.get(2).lastError == OptimisticLock
              and wConflictObserved
              and safety)

  // 4. dynamodbOccContentionVerify（max_steps=4）で非空リプレイが 4 ステップで到達可能
  run contentionNonEmptyReplayReachableIn4StepsTest =
    initSeeded
      .then(persistEvent(1))
      .then(readHeadFirst(1, 1))
      .then(readSnapshotSecond(1))
      .then(readEventsSince(1))
      .expect(headSeq.get(1) == 2
              and writers.get(1).phase == ReadyToWrite
              and writers.get(1).loadedSeqNr == 2
              and writers.get(1).loadedBits == prefixBits(2)
              and not(writers.get(1).loadedHasDuplicate)
              and wReplayCompleted
              and safety)

  // 5. dynamodbOccRetryVerify（max_steps=4）で非空リプレイ（3 ステップ）と再試行成功（4 ステップ）が到達可能
  run retrySuccessReachableIn4StepsTest =
    initAfterConflict
      .then(retryAfterConflict(2))
      .then(readSnapshotSecond(2))
      .then(readEventsSince(2))
      .expect(writers.get(2).phase == ReadyToWrite
              and writers.get(2).loadedSeqNr == 2
              and writers.get(2).loadedBits == prefixBits(2)
              and not(writers.get(2).loadedHasDuplicate)
              and safety)
      .then(persistEventAndSnapshot(2))
      .expect(headSeq.get(1) == 3
              and snapSeq.get(1) == 3
              and writers.get(2).phase == Idle
              and wConflictThenRetrySucceeded
              and safety)
}

// 負の対照テスト：replayFromHeadBug（REPLAY_FROM_SNAP_PLUS_ONE = false）の R-8 経路で
// headSeq=1 / snapSeq=2 を観測したあとに event 2 を二重適用するバグが replayConsistency 違反として検出されること
module replayFromHeadBugTest {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = false
  ).* from "./dynamodb_occ"

  action loadNormal(w: int, a: int): bool =
    readHeadFirst(w, a)
      .then(readSnapshotSecond(w))
      .then(readEventsSince(w))

  run duplicateReplayDetectedOnR8Test =
    init
      // e1 + s1 を確定
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      // ライター 2 が head (seq=1) を先に読む
      .then(readHeadFirst(2, 1))
      .expect(writers.get(2).observedHeadSeq == 1 and replayConsistency)
      // 合間にライター 1 が e2 + s2 を確定
      .then(loadNormal(1, 1))
      .then(persistEventAndSnapshot(1))
      // ライター 2 が snapshot (seq=2) を読む → R-8 (observedSnapSeq=2 > observedHeadSeq=1)
      .then(readSnapshotSecond(2))
      .expect(writers.get(2).observedHeadSeq == 1
              and writers.get(2).observedSnapSeq == 2
              and wSnapAheadOfHeadObserved
              and replayConsistency)
      // REPLAY_FROM_SNAP_PLUS_ONE=false のため observedHeadSeq + 1 (=2) から再読込みし event 2 を二重適用する
      .then(readEventsSince(2))
      .expect(writers.get(2).phase == ReadyToWrite
              and writers.get(2).loadedSeqNr == 2
              and writers.get(2).loadedHasDuplicate
              and not(replayConsistency))
}
