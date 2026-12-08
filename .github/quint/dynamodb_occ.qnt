// -*- mode: Bluespec; -*-
//
// event-store-adapter-js の DynamoDB EventStore 実行時プロトコル（OCC・seq_nr 単調増加・
// スナップショット／イベント整合性・非原子的読取りと状態復元）の clean-room Quint 仕様。
// Apalache（quint verify）互換検証（--max-steps=5 / 4）のため、以下を採用している：
//   - 動的範囲境界（to / range / slice）を排し、静的定数上限（1.to(MAX_SEQ)）を使用
//   - 入れ子 List/Set/Map・タプルキーを排し、平坦な整数キー（aid * (MAX_SEQ + 1) + seqNr）と
//     固定幅ビットベクタ SeqBits（MAX_SEQ <= 5 に対応）でスナップショット／復元状態を表現
//   - 状態変数を独立 var に分離し、未変更変数に対する Apalache の UNCHANGED 最適化を有効化
//   - overlapsBits と WriterState.loadedHasDuplicate により重複リプレイ（replayFromHeadBug）を検出
//
// 実コード対応（event-store-adapter-js v5）:
//   公開 API・入力検証（packages/library/src/）:
//     - EventStore 型・EventStore.createDynamoDB（packages/library/src/event-store.ts）
//     - DynamoDBEventStoreInput（packages/library/src/dynamodb-event-store-input.ts）
//     - EventEnvelope（W-6: seqNr == 0 拒否、packages/library/src/event-envelope.ts）
//     - SnapshotEnvelope（packages/library/src/snapshot-envelope.ts）、LatestSnapshot（packages/library/src/latest-snapshot.ts）
//     - validateEvent / validateEventAndSnapshot (W-9)（packages/library/src/internal/validated-event-store.ts）
//     - validateSeqNr (T-9)（packages/library/src/internal/seq-nr-validation.ts）
//     - EventStoreError（packages/library/src/event-store-error.ts）、ContractRule（packages/library/src/contract-rule.ts）
//   DynamoDB 実装（packages/library/src/internal/）:
//     - initializeDynamoDBEventStoreInternal（packages/library/src/internal/dynamodb-event-store.ts）
//     - createDynamoDBPersistEvent / createDynamoDBPersistEventAndSnapshot / persistDynamoDBEvent
//       （packages/library/src/internal/dynamodb-persist-event.ts）
//     - classifyDynamoDBPersistEventError（packages/library/src/internal/dynamodb-persist-event-error.ts）
//     - createDynamoDBGetEvents / restoreDynamoDBEventEnvelope
//       （packages/library/src/internal/dynamodb-get-events.ts・dynamodb-event-envelope-restore.ts）
//     - createDynamoDBGetLatestSnapshot / readDynamoDBBatch / restoreDynamoDBLatestSnapshot
//       （packages/library/src/internal/dynamodb-get-latest-snapshot.ts・dynamodb-batch-get.ts・dynamodb-latest-snapshot-restore.ts）
//     - retainDynamoDBSnapshots（packages/library/src/internal/dynamodb-snapshot-retention.ts：
//       トランザクション確定後のベストエフォート後処理、モデル対象外）
//   適合仕様（conformance/dynamodb/）:
//     - layout.json, read.json (R-1, R-8, DY-9..11), write-errors.json (W-6, W-8, W-9, E-1, E-2),
//       single-aggregate-requests.json (DY-19)
//
module dynamodb_occ {

  // ---------------------------------------------------------------- 定数（インスタンスごとに指定）
  const AGGREGATES: Set[int]          // 対象集約 ID の集合（例: 1.to(2)）
  const WRITERS: Set[int]             // 並列ライター ID の集合（例: 1.to(3)）
  const MAX_SEQ: int                  // 1 集約あたりの最大 seq_nr 上限（1..5、例: 4）

  // 保護機構の切替フラグ（正のインスタンスはすべて true。負の変異インスタンスで 1 つ以上を false にする）
  const CHECK_HEAD_OCC: bool          // head の ConditionExpression（seqNr === 1: attribute_not_exists(aid), seqNr > 1: seq_nr = :prev）
  const CHECK_JOURNAL_NOT_EXISTS: bool // journal の ConditionExpression（attribute_not_exists(aid)）
  const CHECK_SNAPSHOT_SEQ_MATCH: bool // validateEventAndSnapshot の W-9 検証（event.seqNr === snapshot.seqNr）
  const ATOMIC_TX: bool               // TransactWriteItemsCommand の全成功／全ロールバック原子性
  const REPLAY_FROM_SNAP_PLUS_ONE: bool // LatestSnapshot からの復元開始位置（true: snapshot.seqNr + 1 / false: headSeqNr + 1 のバグ）

  // ---------------------------------------------------------------- 型
  // seq_nr ∈ 1..5 の部分集合を表す固定幅ビットベクタ（Z3 で 5 bool に展開される）
  type SeqBits = {
    s1: bool,
    s2: bool,
    s3: bool,
    s4: bool,
    s5: bool,
  }

  type WriteError =
    | NoError
    | OptimisticLock                  // EventStoreError { type: "optimistic-lock-conflict" } (E-1)
    | ContractViolationGap            // EventStoreError { type: "contract-violation", rule: "W-8" }: seqNr >= headSeqNr + 2
    | ContractViolationZeroSeq        // EventStoreError { type: "contract-violation", rule: "W-6" }: seqNr === 0
    | ContractViolationSnapSeq        // EventStoreError { type: "contract-violation", rule: "W-9" }: snapshot.seqNr !== event.seqNr

  type WriterPhase =
    | Idle
    | ReadHeadOnly                    // BatchGetItem で head を先に読み、snapshot(skey=0) は未取得
    | ReadSnapOnly                    // BatchGetItem で snapshot(skey=0) を先に読み、head は未取得
    | SnapshotReadDone                // getLatestSnapshotById 完了（R-8: snapshot.seqNr > headSeqNr になりうる）
    | ReadyToWrite                    // getEventsByIdSinceSeqNr 完了、復元済み (loadedSeqNr, loadedBits) を保持
    | Conflict                        // 直前の書込みが optimistic-lock-conflict で失敗、再読込み・再試行待ち

  type WriterState = {
    phase: WriterPhase,
    aid: int,
    observedHeadSeq: int,             // 0 は head 不存在（getLatestSnapshotById -> Result.ok(undefined)）
    observedHasSnap: bool,
    observedSnapSeq: int,
    observedSnapBits: SeqBits,
    loadedSeqNr: int,
    loadedBits: SeqBits,
    loadedHasDuplicate: bool,
    hadConflict: bool,
    lastError: WriteError,
  }

  type Flags = {
    headStepBroken: bool,             // head.seq_nr の更新が +1 連続性を破ったか
    snapMonoBroken: bool,             // snapshot.seq_nr の更新が厳密単調増加を破ったか
    journalOverwritten: bool,         // 既存 (aid, seq_nr) への上書きが起きたか
    hasConflict: bool,                // optimistic-lock-conflict 検出済みか
    hasRetrySuccess: bool,            // 競合後の再読込み・再試行成功済みか
    hasGapReject: bool,               // W-8 ギャップ拒否済みか
    hasInvalidInputReject: bool,      // W-6 / W-9 入力違反拒否済みか
    hasSnapAheadOfHead: bool,         // R-8（observedSnapSeq > observedHeadSeq）観測済みか
    hasEventOnlyCommit: bool,         // persistEvent 成功済みか
    hasEventAndSnapCommit: bool,      // persistEventAndSnapshot 成功済みか
    hasReplayedRead: bool,            // getLatestSnapshotById + getEventsByIdSinceSeqNr 復元済みか
  }

  // ---------------------------------------------------------------- 状態変数（独立 var で UNCHANGED 最適化）
  // DynamoDB 3 テーブル（journal / head / snapshot(skey=0)）
  var journal: int -> int             // eventKey(aid, seq_nr) -> eventId
  var headSeq: int -> int             // aid -> head.seq_nr（0 = head 不存在）
  var headLastEventId: int -> int     // aid -> head.events[0] の eventId（0 = head 不存在）
  var snapSeq: int -> int             // aid -> snapshot(skey=0).seq_nr（0 = snapshot 不存在）
  var snapBits: int -> SeqBits        // aid -> snapshot(skey=0) に畳み込まれた seq_nr 集合
  // 並列クライアント状態
  var writers: int -> WriterState
  // 仕様検証・witness 用の履歴変数
  var nextEventId: int
  var commitLog: int -> int           // eventKey(aid, seq_nr) -> 確定済み eventId
  var commitCount: int -> int         // aid -> 確定済みイベント総数
  var flags: Flags

  // ---------------------------------------------------------------- 純粋補助関数
  pure val emptyBits: SeqBits = {
    s1: false, s2: false, s3: false, s4: false, s5: false,
  }

  pure def prefixBits(n: int): SeqBits = {
    s1: 1 <= n and 1 <= MAX_SEQ,
    s2: 2 <= n and 2 <= MAX_SEQ,
    s3: 3 <= n and 3 <= MAX_SEQ,
    s4: 4 <= n and 4 <= MAX_SEQ,
    s5: 5 <= n and 5 <= MAX_SEQ,
  }

  pure def addBit(b: SeqBits, k: int): SeqBits = {
    s1: b.s1 or k == 1,
    s2: b.s2 or k == 2,
    s3: b.s3 or k == 3,
    s4: b.s4 or k == 4,
    s5: b.s5 or k == 5,
  }

  pure def unionBits(x: SeqBits, y: SeqBits): SeqBits = {
    s1: x.s1 or y.s1,
    s2: x.s2 or y.s2,
    s3: x.s3 or y.s3,
    s4: x.s4 or y.s4,
    s5: x.s5 or y.s5,
  }

  pure def overlapsBits(x: SeqBits, y: SeqBits): bool =
    (x.s1 and y.s1)
      or (x.s2 and y.s2)
      or (x.s3 and y.s3)
      or (x.s4 and y.s4)
      or (x.s5 and y.s5)

  pure def subsetBits(x: SeqBits, y: SeqBits): bool =
    (not(x.s1) or y.s1)
      and (not(x.s2) or y.s2)
      and (not(x.s3) or y.s3)
      and (not(x.s4) or y.s4)
      and (not(x.s5) or y.s5)

  pure def maxBit(b: SeqBits, fallback: int): int =
    if (b.s5 and 5 > fallback) 5
    else if (b.s4 and 4 > fallback) 4
    else if (b.s3 and 3 > fallback) 3
    else if (b.s2 and 2 > fallback) 2
    else if (b.s1 and 1 > fallback) 1
    else fallback

  pure val idleWriter: WriterState = {
    phase: Idle,
    aid: 0,
    observedHeadSeq: 0,
    observedHasSnap: false,
    observedSnapSeq: 0,
    observedSnapBits: emptyBits,
    loadedSeqNr: 0,
    loadedBits: emptyBits,
    loadedHasDuplicate: false,
    hadConflict: false,
    lastError: NoError,
  }

  pure val initFlags: Flags = {
    headStepBroken: false,
    snapMonoBroken: false,
    journalOverwritten: false,
    hasConflict: false,
    hasRetrySuccess: false,
    hasGapReject: false,
    hasInvalidInputReject: false,
    hasSnapAheadOfHead: false,
    hasEventOnlyCommit: false,
    hasEventAndSnapCommit: false,
    hasReplayedRead: false,
  }

  pure def eventKey(a: int, seq: int): int =
    a * (MAX_SEQ + 1) + seq

  pure def journalBitsSince(j: int -> int, a: int, startSeq: int): SeqBits = {
    s1: 1 <= MAX_SEQ and startSeq >= 1 and 1 >= startSeq and j.keys().contains(eventKey(a, 1)),
    s2: 2 <= MAX_SEQ and startSeq >= 1 and 2 >= startSeq and j.keys().contains(eventKey(a, 2)),
    s3: 3 <= MAX_SEQ and startSeq >= 1 and 3 >= startSeq and j.keys().contains(eventKey(a, 3)),
    s4: 4 <= MAX_SEQ and startSeq >= 1 and 4 >= startSeq and j.keys().contains(eventKey(a, 4)),
    s5: 5 <= MAX_SEQ and startSeq >= 1 and 5 >= startSeq and j.keys().contains(eventKey(a, 5)),
  }

  pure def journalBitsOf(j: int -> int, a: int): SeqBits =
    journalBitsSince(j, a, 1)

  pure def maxJournalSeqOf(j: int -> int, a: int): int =
    maxBit(journalBitsOf(j, a), 0)

  // 共通の書込み遷移（TransactWriteItemsCommand + classifyDynamoDBPersistEventError）
  action persistTx(
    w: int,
    a: int,
    seqNr: int,
    withSnap: bool,
    snapSeqNr: int,
    fromReadyWriter: bool
  ): bool = {
    val curW = writers.get(w)
    val key = eventKey(a, seqNr)
    val alreadyInJournal = journal.keys().contains(key)
    val journalOk = if (CHECK_JOURNAL_NOT_EXISTS) not(alreadyInJournal) else true
    val curHeadSeq = headSeq.get(a)
    val headOk =
      if (CHECK_HEAD_OCC) {
        if (seqNr == 1) curHeadSeq == 0
        else curHeadSeq > 0 and curHeadSeq == seqNr - 1
      } else {
        true
      }
    val evId = nextEventId
    if (journalOk and headOk) {
      val nextCount = commitCount.get(a) + 1
      val nextW = if (fromReadyWriter) idleWriter else { ...curW, lastError: NoError }
      all {
        journal' = journal.put(key, evId),
        headSeq' = headSeq.put(a, seqNr),
        headLastEventId' = headLastEventId.put(a, evId),
        snapSeq' = if (withSnap) snapSeq.put(a, snapSeqNr) else snapSeq,
        snapBits' = if (withSnap) snapBits.put(a, addBit(curW.loadedBits, seqNr)) else snapBits,
        writers' = writers.put(w, nextW),
        nextEventId' = evId + 1,
        commitLog' = commitLog.put(eventKey(a, nextCount), evId),
        commitCount' = commitCount.put(a, nextCount),
        flags' = {
          ...flags,
          headStepBroken: flags.headStepBroken or (seqNr != curHeadSeq + 1),
          snapMonoBroken: flags.snapMonoBroken or (withSnap and snapSeq.get(a) > 0 and snapSeqNr <= snapSeq.get(a)),
          journalOverwritten: flags.journalOverwritten or alreadyInJournal,
          hasRetrySuccess: flags.hasRetrySuccess or (fromReadyWriter and curW.hadConflict),
          hasEventOnlyCommit: flags.hasEventOnlyCommit or not(withSnap),
          hasEventAndSnapCommit: flags.hasEventAndSnapCommit or withSnap,
        },
      }
    } else {
      val err: WriteError =
        if (not(headOk)) {
          if (seqNr == 1) OptimisticLock
          else if (seqNr <= curHeadSeq) OptimisticLock
          else ContractViolationGap // seqNr >= curHeadSeq + 2 (ContractRule "W-8")
        } else {
          OptimisticLock
        }
      val partialWrite = not(ATOMIC_TX) and journalOk
      val nextPhase = if (fromReadyWriter and err == OptimisticLock) Conflict else curW.phase
      val nextHadConflict = if (fromReadyWriter and err == OptimisticLock) true else curW.hadConflict
      val nextW = { ...curW, phase: nextPhase, hadConflict: nextHadConflict, lastError: err }
      all {
        journal' = if (partialWrite) journal.put(key, evId) else journal,
        headSeq' = headSeq,
        headLastEventId' = headLastEventId,
        snapSeq' = snapSeq,
        snapBits' = snapBits,
        writers' = writers.put(w, nextW),
        nextEventId' = if (partialWrite) evId + 1 else nextEventId,
        commitLog' = commitLog,
        commitCount' = commitCount,
        flags' = {
          ...flags,
          journalOverwritten: flags.journalOverwritten or (partialWrite and alreadyInJournal),
          hasConflict: flags.hasConflict or (err == OptimisticLock),
          hasGapReject: flags.hasGapReject or (err == ContractViolationGap),
        },
      }
    }
  }

  // ---------------------------------------------------------------- 初期状態
  action init: bool = all {
    journal' = Map(),
    headSeq' = AGGREGATES.mapBy(_ => 0),
    headLastEventId' = AGGREGATES.mapBy(_ => 0),
    snapSeq' = AGGREGATES.mapBy(_ => 0),
    snapBits' = AGGREGATES.mapBy(_ => emptyBits),
    writers' = WRITERS.mapBy(_ => idleWriter),
    nextEventId' = 1,
    commitLog' = Map(),
    commitCount' = AGGREGATES.mapBy(_ => 0),
    flags' = initFlags,
  }

  // 到達可能な事前準備済み初期状態（init から e1+s1 確定後に全ライターが seq=1 を読了した状態）。
  // Apalache の短い有界ステップ内で競合書込み・非空リプレイ・R-8 読取り・再試行成功へ到達させる。
  // （init からの到達可能性は dynamodb_occ_test.qnt::seededStateReachableFromInitTest で検証）
  action initSeeded: bool = {
    val seq1Bits = prefixBits(1)
    val readyAtSeq1: WriterState = {
      phase: ReadyToWrite,
      aid: 1,
      observedHeadSeq: 1,
      observedHasSnap: true,
      observedSnapSeq: 1,
      observedSnapBits: seq1Bits,
      loadedSeqNr: 1,
      loadedBits: seq1Bits,
      loadedHasDuplicate: false,
      hadConflict: false,
      lastError: NoError,
    }
    all {
      journal' = Map(eventKey(1, 1) -> 1),
      headSeq' = AGGREGATES.mapBy(a => if (a == 1) 1 else 0),
      headLastEventId' = AGGREGATES.mapBy(a => if (a == 1) 1 else 0),
      snapSeq' = AGGREGATES.mapBy(a => if (a == 1) 1 else 0),
      snapBits' = AGGREGATES.mapBy(a => if (a == 1) seq1Bits else emptyBits),
      writers' = WRITERS.mapBy(_ => readyAtSeq1),
      nextEventId' = 2,
      commitLog' = Map(eventKey(1, 1) -> 1),
      commitCount' = AGGREGATES.mapBy(a => if (a == 1) 1 else 0),
      flags' = { ...initFlags, hasEventAndSnapCommit: true, hasReplayedRead: true },
    }
  }

  // 到達可能な競合直後の初期状態（init から e1+s1 確定・両ライター seq=1 読了・w1 が e2 確定・
  // w2 が optimistic-lock-conflict で Conflict 遷移した状態）。4 ステップで再読込み・非空リプレイ・再試行成功へ到達する。
  // （init からの到達可能性は dynamodb_occ_test.qnt::afterConflictStateReachableFromInitTest で検証）
  action initAfterConflict: bool = {
    val seq1Bits = prefixBits(1)
    val conflictedW2: WriterState = {
      phase: Conflict,
      aid: 1,
      observedHeadSeq: 1,
      observedHasSnap: true,
      observedSnapSeq: 1,
      observedSnapBits: seq1Bits,
      loadedSeqNr: 1,
      loadedBits: seq1Bits,
      loadedHasDuplicate: false,
      hadConflict: true,
      lastError: OptimisticLock,
    }
    all {
      journal' = Map(eventKey(1, 1) -> 1, eventKey(1, 2) -> 2),
      headSeq' = AGGREGATES.mapBy(a => if (a == 1) 2 else 0),
      headLastEventId' = AGGREGATES.mapBy(a => if (a == 1) 2 else 0),
      snapSeq' = AGGREGATES.mapBy(a => if (a == 1) 1 else 0),
      snapBits' = AGGREGATES.mapBy(a => if (a == 1) seq1Bits else emptyBits),
      writers' = WRITERS.mapBy(w => if (w == 2) conflictedW2 else idleWriter),
      nextEventId' = 3,
      commitLog' = Map(eventKey(1, 1) -> 1, eventKey(1, 2) -> 2),
      commitCount' = AGGREGATES.mapBy(a => if (a == 1) 2 else 0),
      flags' = {
        ...initFlags,
        hasEventOnlyCommit: true,
        hasEventAndSnapCommit: true,
        hasReplayedRead: true,
        hasConflict: true,
      },
    }
  }

  // ---------------------------------------------------------------- アクション

  // 1a. getLatestSnapshotById（BatchGetItem 前半）：head を先に強整合読取り
  action readHeadFirst(w: int, a: int): bool = all {
    WRITERS.contains(w),
    AGGREGATES.contains(a),
    writers.get(w).phase == Idle,
    val nextW = {
      ...idleWriter,
      phase: ReadHeadOnly,
      aid: a,
      observedHeadSeq: headSeq.get(a),
    }
    all {
      journal' = journal,
      headSeq' = headSeq,
      headLastEventId' = headLastEventId,
      snapSeq' = snapSeq,
      snapBits' = snapBits,
      writers' = writers.put(w, nextW),
      nextEventId' = nextEventId,
      commitLog' = commitLog,
      commitCount' = commitCount,
      flags' = flags,
    },
  }

  // 1b. getLatestSnapshotById（BatchGetItem 後半）：snapshot(skey=0) を後から強整合読取り
  action readSnapshotSecond(w: int): bool = all {
    WRITERS.contains(w),
    writers.get(w).phase == ReadHeadOnly,
    val curW = writers.get(w)
    val a = curW.aid
    val hasHead = curW.observedHeadSeq > 0
    val curSnapSeq = snapSeq.get(a)
    val hasSnap = hasHead and curSnapSeq > 0
    val obsSnapSeq = if (hasSnap) curSnapSeq else 0
    val obsSnapBits = if (hasSnap) snapBits.get(a) else emptyBits
    val snapAhead = hasSnap and obsSnapSeq > curW.observedHeadSeq
    val nextW = {
      ...curW,
      phase: SnapshotReadDone,
      observedHasSnap: hasSnap,
      observedSnapSeq: obsSnapSeq,
      observedSnapBits: obsSnapBits,
    }
    all {
      journal' = journal,
      headSeq' = headSeq,
      headLastEventId' = headLastEventId,
      snapSeq' = snapSeq,
      snapBits' = snapBits,
      writers' = writers.put(w, nextW),
      nextEventId' = nextEventId,
      commitLog' = commitLog,
      commitCount' = commitCount,
      flags' = { ...flags, hasSnapAheadOfHead: flags.hasSnapAheadOfHead or snapAhead },
    },
  }

  // 2a. getLatestSnapshotById（BatchGetItem 前半・逆順）：snapshot(skey=0) を先に強整合読取り
  action readSnapshotFirst(w: int, a: int): bool = all {
    WRITERS.contains(w),
    AGGREGATES.contains(a),
    writers.get(w).phase == Idle,
    val curSnapSeq = snapSeq.get(a)
    val snapExists = curSnapSeq > 0
    val obsSnapBits = if (snapExists) snapBits.get(a) else emptyBits
    val nextW = {
      ...idleWriter,
      phase: ReadSnapOnly,
      aid: a,
      observedHasSnap: snapExists,
      observedSnapSeq: curSnapSeq,
      observedSnapBits: obsSnapBits,
    }
    all {
      journal' = journal,
      headSeq' = headSeq,
      headLastEventId' = headLastEventId,
      snapSeq' = snapSeq,
      snapBits' = snapBits,
      writers' = writers.put(w, nextW),
      nextEventId' = nextEventId,
      commitLog' = commitLog,
      commitCount' = commitCount,
      flags' = flags,
    },
  }

  // 2b. getLatestSnapshotById（BatchGetItem 後半・逆順）：head を後から強整合読取り
  action readHeadSecond(w: int): bool = all {
    WRITERS.contains(w),
    writers.get(w).phase == ReadSnapOnly,
    val curW = writers.get(w)
    val a = curW.aid
    val hSeq = headSeq.get(a)
    val hasSnap = hSeq > 0 and curW.observedHasSnap
    val obsSnapSeq = if (hasSnap) curW.observedSnapSeq else 0
    val obsSnapBits = if (hasSnap) curW.observedSnapBits else emptyBits
    val snapAhead = hasSnap and obsSnapSeq > hSeq
    val nextW = {
      ...curW,
      phase: SnapshotReadDone,
      observedHeadSeq: hSeq,
      observedHasSnap: hasSnap,
      observedSnapSeq: obsSnapSeq,
      observedSnapBits: obsSnapBits,
    }
    all {
      journal' = journal,
      headSeq' = headSeq,
      headLastEventId' = headLastEventId,
      snapSeq' = snapSeq,
      snapBits' = snapBits,
      writers' = writers.put(w, nextW),
      nextEventId' = nextEventId,
      commitLog' = commitLog,
      commitCount' = commitCount,
      flags' = { ...flags, hasSnapAheadOfHead: flags.hasSnapAheadOfHead or snapAhead },
    },
  }

  // 3. getEventsByIdSinceSeqNr：スナップショット＋イベント列から集約状態を復元
  action readEventsSince(w: int): bool = all {
    WRITERS.contains(w),
    writers.get(w).phase == SnapshotReadDone,
    val curW = writers.get(w)
    val a = curW.aid
    val startSeq =
      if (curW.observedHeadSeq == 0) 1
      else if (REPLAY_FROM_SNAP_PLUS_ONE) {
        if (curW.observedHasSnap) curW.observedSnapSeq + 1 else 1
      } else {
        curW.observedHeadSeq + 1
      }
    val baseSeq =
      if (curW.observedHeadSeq == 0) 0
      else if (REPLAY_FROM_SNAP_PLUS_ONE) {
        if (curW.observedHasSnap) curW.observedSnapSeq else 0
      } else {
        curW.observedHeadSeq
      }
    val baseBits =
      if (curW.observedHeadSeq == 0) emptyBits
      else if (curW.observedHasSnap) curW.observedSnapBits
      else emptyBits
    val fetched = journalBitsSince(journal, a, startSeq)
    val restoredBits = unionBits(baseBits, fetched)
    val restoredDuplicate = overlapsBits(baseBits, fetched)
    val restoredSeq = maxBit(fetched, baseSeq)
    val nextW = {
      ...curW,
      phase: ReadyToWrite,
      loadedSeqNr: restoredSeq,
      loadedBits: restoredBits,
      loadedHasDuplicate: restoredDuplicate,
    }
    all {
      journal' = journal,
      headSeq' = headSeq,
      headLastEventId' = headLastEventId,
      snapSeq' = snapSeq,
      snapBits' = snapBits,
      writers' = writers.put(w, nextW),
      nextEventId' = nextEventId,
      commitLog' = commitLog,
      commitCount' = commitCount,
      flags' = { ...flags, hasReplayedRead: true },
    },
  }

  // 4. persistEvent：復元済み状態から次イベント（seqNr = loadedSeqNr + 1）を永続化
  action persistEvent(w: int): bool = all {
    WRITERS.contains(w),
    writers.get(w).phase == ReadyToWrite,
    writers.get(w).loadedSeqNr < MAX_SEQ,
    val curW = writers.get(w)
    persistTx(w, curW.aid, curW.loadedSeqNr + 1, false, 0, true),
  }

  // 5. persistEventAndSnapshot：イベントとスナップショットを同一 TransactWriteItemsCommand で永続化
  action persistEventAndSnapshot(w: int): bool = all {
    WRITERS.contains(w),
    writers.get(w).phase == ReadyToWrite,
    writers.get(w).loadedSeqNr < MAX_SEQ,
    val curW = writers.get(w)
    val nextSeq = curW.loadedSeqNr + 1
    persistTx(w, curW.aid, nextSeq, true, nextSeq, true),
  }

  // 6. 競合後のリトライ：optimistic-lock-conflict を受けたライターが同一集約を再読込みし直す
  action retryAfterConflict(w: int): bool = all {
    WRITERS.contains(w),
    writers.get(w).phase == Conflict,
    val curW = writers.get(w)
    val a = curW.aid
    val nextW = {
      ...idleWriter,
      phase: ReadHeadOnly,
      aid: a,
      observedHeadSeq: headSeq.get(a),
      hadConflict: true,
    }
    all {
      journal' = journal,
      headSeq' = headSeq,
      headLastEventId' = headLastEventId,
      snapSeq' = snapSeq,
      snapBits' = snapBits,
      writers' = writers.put(w, nextW),
      nextEventId' = nextEventId,
      commitLog' = commitLog,
      commitCount' = commitCount,
      flags' = flags,
    },
  }

  // 7. 読み取り専用完了（復元確認後に書込みせず Idle へ戻る）
  action finishReadOnly(w: int): bool = all {
    WRITERS.contains(w),
    writers.get(w).phase == ReadyToWrite,
    all {
      journal' = journal,
      headSeq' = headSeq,
      headLastEventId' = headLastEventId,
      snapSeq' = snapSeq,
      snapBits' = snapBits,
      writers' = writers.put(w, idleWriter),
      nextEventId' = nextEventId,
      commitLog' = commitLog,
      commitCount' = commitCount,
      flags' = flags,
    },
  }

  // 8. ギャップ書込み試行（W-8：head + 2 の seqNr で persistEvent を呼ぶ）
  action attemptGapWrite(w: int, a: int): bool = all {
    WRITERS.contains(w),
    AGGREGATES.contains(a),
    writers.get(w).phase == Idle,
    headSeq.get(a) + 2 <= MAX_SEQ,
    persistTx(w, a, headSeq.get(a) + 2, false, 0, false),
  }

  // 9. seqNr === 0 の不正書込み試行（W-6：DynamoDB 呼び出し前に EventEnvelope.create / validateEvent で拒否）
  action attemptZeroSeqWrite(w: int, a: int): bool = all {
    WRITERS.contains(w),
    AGGREGATES.contains(a),
    writers.get(w).phase == Idle,
    val nextW = { ...writers.get(w), lastError: ContractViolationZeroSeq }
    all {
      journal' = journal,
      headSeq' = headSeq,
      headLastEventId' = headLastEventId,
      snapSeq' = snapSeq,
      snapBits' = snapBits,
      writers' = writers.put(w, nextW),
      nextEventId' = nextEventId,
      commitLog' = commitLog,
      commitCount' = commitCount,
      flags' = { ...flags, hasInvalidInputReject: true },
    },
  }

  // 10. snapshot.seqNr !== event.seqNr の不正書込み試行（W-9：validateEventAndSnapshot で拒否）
  action attemptMismatchedSnapshotWrite(w: int): bool = all {
    WRITERS.contains(w),
    writers.get(w).phase == ReadyToWrite,
    writers.get(w).loadedSeqNr < MAX_SEQ,
    val curW = writers.get(w)
    if (CHECK_SNAPSHOT_SEQ_MATCH) {
      val nextW = { ...curW, lastError: ContractViolationSnapSeq }
      all {
        journal' = journal,
        headSeq' = headSeq,
        headLastEventId' = headLastEventId,
        snapSeq' = snapSeq,
        snapBits' = snapBits,
        writers' = writers.put(w, nextW),
        nextEventId' = nextEventId,
        commitLog' = commitLog,
        commitCount' = commitCount,
        flags' = { ...flags, hasInvalidInputReject: true },
      }
    } else {
      val nextSeq = curW.loadedSeqNr + 1
      persistTx(w, curW.aid, nextSeq, true, nextSeq + 1, false)
    },
  }

  // Apalache 記号モデル検査向けコア遷移（プロトコル本体の読取り・書込み・競合リトライに絞り、
  // 入力検証でストア無変化のまま拒否されるアクションを除外して遷移分岐と Z3 負荷を抑える）
  action stepCore: bool = any {
    nondet w = WRITERS.oneOf()
    nondet a = AGGREGATES.oneOf()
    readHeadFirst(w, a),
    nondet w = WRITERS.oneOf()
    readSnapshotSecond(w),
    nondet w = WRITERS.oneOf()
    nondet a = AGGREGATES.oneOf()
    readSnapshotFirst(w, a),
    nondet w = WRITERS.oneOf()
    readHeadSecond(w),
    nondet w = WRITERS.oneOf()
    readEventsSince(w),
    nondet w = WRITERS.oneOf()
    persistEvent(w),
    nondet w = WRITERS.oneOf()
    persistEventAndSnapshot(w),
    nondet w = WRITERS.oneOf()
    retryAfterConflict(w),
    nondet w = WRITERS.oneOf()
    finishReadOnly(w),
  }

  // ---------------------------------------------------------------- 非決定ステップ
  action step: bool = any {
    stepCore,
    nondet w = WRITERS.oneOf()
    nondet a = AGGREGATES.oneOf()
    attemptGapWrite(w, a),
    nondet w = WRITERS.oneOf()
    nondet a = AGGREGATES.oneOf()
    attemptZeroSeqWrite(w, a),
    nondet w = WRITERS.oneOf()
    attemptMismatchedSnapshotWrite(w),
  }

  // ---------------------------------------------------------------- 不変条件（基準 3：正の不変条件）

  // I1: seq_nr 単調増加・欠番なし・孤立項目なし
  val seqNrMonotonicAndContiguous: bool =
    not(flags.headStepBroken)
      and AGGREGATES.forall(a => {
        val hSeq = headSeq.get(a)
        if (hSeq > 0) {
          hSeq <= MAX_SEQ
            and journalBitsOf(journal, a) == prefixBits(hSeq)
        } else {
          journalBitsOf(journal, a) == emptyBits
            and snapSeq.get(a) == 0
        }
      })

  // I2: 重複永続化・上書きなし（journal の不変性）
  val noDuplicateOrOverwrite: bool =
    not(flags.journalOverwritten)
      and AGGREGATES.forall(a => {
        val cnt = commitCount.get(a)
        1.to(MAX_SEQ).forall(k =>
          if (journal.keys().contains(eventKey(a, k)))
            k <= cnt
              and commitLog.keys().contains(eventKey(a, k))
              and journal.get(eventKey(a, k)) == commitLog.get(eventKey(a, k))
          else true
        )
      })

  // I3: スナップショットとイベント列の整合性・単調性
  val snapshotConsistentWithJournal: bool =
    not(flags.snapMonoBroken)
      and AGGREGATES.forall(a => {
        val sSeq = snapSeq.get(a)
        if (sSeq > 0) {
          val hSeq = headSeq.get(a)
          val cov = snapBits.get(a)
          hSeq > 0
            and sSeq <= hSeq
            and cov == prefixBits(sSeq)
            and subsetBits(cov, journalBitsOf(journal, a))
        } else {
          true
        }
      })

  // I4: head（OCC バージョン）と最新 journal の一致
  val headMatchesLatestJournal: bool =
    AGGREGATES.forall(a => {
      val hSeq = headSeq.get(a)
      if (hSeq > 0) {
        val k = eventKey(a, hSeq)
        hSeq <= MAX_SEQ
          and journal.keys().contains(k)
          and journal.get(k) == headLastEventId.get(a)
          and maxJournalSeqOf(journal, a) == hSeq
      } else {
        maxJournalSeqOf(journal, a) == 0
      }
    })

  // I5: 状態復元一貫性（getLatestSnapshotById + getEventsByIdSinceSeqNr）
  val replayConsistency: bool =
    WRITERS.forall(w => {
      val stW = writers.get(w)
      if (stW.phase == ReadyToWrite) {
        val a = stW.aid
        val cnt = commitCount.get(a)
        not(stW.loadedHasDuplicate)
          and stW.loadedSeqNr >= 0
          and stW.loadedSeqNr <= cnt
          and stW.loadedBits == prefixBits(stW.loadedSeqNr)
      } else {
        true
      }
    })
    and AGGREGATES.forall(a => {
      val cnt = commitCount.get(a)
      val sSeq = snapSeq.get(a)
      val baseBits = if (sSeq > 0) snapBits.get(a) else emptyBits
      val tailBits = journalBitsSince(journal, a, sSeq + 1)
      not(overlapsBits(baseBits, tailBits))
        and unionBits(baseBits, tailBits) == prefixBits(cnt)
    })

  // I6: OCC 線形化可能性（ロストアップデートなし）
  val occLinearizable: bool =
    AGGREGATES.forall(a => commitCount.get(a) == headSeq.get(a))

  // 全安全性不変条件の論理積
  val safety: bool =
    seqNrMonotonicAndContiguous
      and noDuplicateOrOverwrite
      and snapshotConsistentWithJournal
      and headMatchesLatestJournal
      and replayConsistency
      and occLinearizable

  // ---------------------------------------------------------------- Witness（到達性確認用）
  val wEventOnlyCommitted: bool = flags.hasEventOnlyCommit
  val wEventAndSnapCommitted: bool = flags.hasEventAndSnapCommit
  val wConflictObserved: bool = flags.hasConflict
  val wConflictThenRetrySucceeded: bool = flags.hasRetrySuccess
  val wSnapAheadOfHeadObserved: bool = flags.hasSnapAheadOfHead
  val wGapRejected: bool = flags.hasGapReject
  val wInvalidInputRejected: bool = flags.hasInvalidInputReject
  val wReplayCompleted: bool = flags.hasReplayedRead
}

// ================================================================ インスタンス定義

// ---- 正のインスタンス（違反なしを期待）

// 標準構成：2 集約・3 並列ライター・MAX_SEQ=4・全保護有効
module dynamodbOcc {
  import dynamodb_occ(
    AGGREGATES = 1.to(2),
    WRITERS = 1.to(3),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ).*
}

// 高競合構成：1 集約に 3 並列ライターが集中（競合・リトライ・R-8 読取りを高密度に探索）
module dynamodbOccHighContention {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(3),
    MAX_SEQ = 5,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ).*
}

// Apalache 記号モデル検査向け有界構成（初期化・初回書込み）：1 集約・2 並列ライター・MAX_SEQ=3・全保護有効
module dynamodbOccVerify {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 3,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ) as occ

  action init = occ::init
  action step = occ::stepCore
  val safety = occ::safety
}

// Apalache 記号モデル検査向け競合・リプレイ構成（到達可能な seq=1 読了済み状態から開始）：
// 2 ステップで競合、4 ステップで非空リプレイへ到達
module dynamodbOccContentionVerify {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 3,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ) as occ

  action init = occ::initSeeded
  action step = occ::stepCore
  val safety = occ::safety
}

// Apalache 記号モデル検査向け競合後リトライ構成（到達可能な Conflict 直後状態から開始）：
// 3 ステップで非空リプレイ、4 ステップで再試行コミット成功（wConflictThenRetrySucceeded）へ到達
module dynamodbOccRetryVerify {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 3,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ) as occ

  action init = occ::initAfterConflict
  action step = occ::stepCore
  val safety = occ::safety
}

// ---- 負の変異インスタンス（各保護を外すと期待不変条件が [violation] になることを証明）

// 変異 1：head の OCC ConditionExpression 欠落 → seqNrMonotonicAndContiguous 違反
module noHeadOccCheck {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = false,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ).*
}

// 変異 2：journal の attribute_not_exists(aid) 欠落（head OCC も欠落）→ noDuplicateOrOverwrite 違反
module noJournalNotExists {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = false,
    CHECK_JOURNAL_NOT_EXISTS = false,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ).*
}

// 変異 3：W-9（snapshot.seqNr === event.seqNr）検証欠落 → snapshotConsistentWithJournal 違反
module noSnapshotSeqCheck {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = false,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ).*
}

// 変異 4：TransactWriteItemsCommand 原子性欠落（journal 部分書込み残留）→ seqNrMonotonicAndContiguous 違反
module nonAtomicWrite {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = false,
    REPLAY_FROM_SNAP_PLUS_ONE = true
  ).*
}

// 変異 5：状態復元時に snapshot.seqNr + 1 ではなく headSeqNr + 1 から読むバグ → replayConsistency 違反
module replayFromHeadBug {
  import dynamodb_occ(
    AGGREGATES = Set(1),
    WRITERS = 1.to(2),
    MAX_SEQ = 4,
    CHECK_HEAD_OCC = true,
    CHECK_JOURNAL_NOT_EXISTS = true,
    CHECK_SNAPSHOT_SEQ_MATCH = true,
    ATOMIC_TX = true,
    REPLAY_FROM_SNAP_PLUS_ONE = false
  ).*
}
