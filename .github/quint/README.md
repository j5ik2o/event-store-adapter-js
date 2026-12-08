# Release path model (Quint)

`release_path.qnt` models the release path: the version pull request, the merge, the release gate, the tag, the publish job, the publish target, the checks after publishing and the GitHub release. `release_path_test.qnt` runs fixed paths through the model.

`release_path.qnt` and `release_path_test.qnt` are copies of `.github/quint/` in j5ik2o/event-store-adapter-rs at `f3273c4d` (`rs#399` and `rs#401`), byte for byte, so that the model stays the same in every repository until it moves to a shared source. Check them with:

```sh
shasum -a 256 .github/quint/release_path.qnt .github/quint/release_path_test.qnt
# 1b7bdf8ac589ad557183bee0281dd3881e104f36005f9dc93f5c868e87e44d02  release_path.qnt
# 26b013ba334b4374d5659e20d67adaaca5aab0008ef0e4086f58b0b201173dbb  release_path_test.qnt
```

The js parts are in their own files, which import the model with `from "./release_path"`:

- `release_path_js.qnt`: the instances of `.github/workflows/release.yml` after j5ik2o/event-store-adapter-js#1161.
- `release_path_js_test.qnt`: `jsPathsTest`, the fixed js paths.

## The js instances

One clock tick is 60 seconds (one check). The instance `jsBefore1161` in `release_path.qnt` counts 10-second ticks; it is the shape before #1161 (6 checks 10 seconds apart, about 3 minutes of delay).

- `js`: the `confirm` job waits up to `CONFIRM_ATTEMPTS = 10` ticks (600 seconds; polls run at `t0` through `t0 + 9`). The real wait is 900 seconds; a longer wait only removes timeouts, so the model is the stricter case. The delay is up to `MAX_DELAY = 9` ticks (540 seconds): the origin delay of v5.3.0 (about 190 seconds) plus the CDN cache of the packument (`max-age=300`). `RELEASE_AFTER_CONFIRM = true`: `github-release` needs a successful `confirm`. `TARGET_REFUSES_REPUBLISH = true` (`rs#401`): npm rejects republishing an already-published version and fails the job. The precheck is assumed to see a published version (`PRECHECK_SEES_DEPLOYMENTS = true`); `jsPrecheckMisses` checks the path where it does not. The npm `latest` lags (`PRECHECK_ACCEPTED_LATEST = false`), and `final_tag_check` checks the latest tag (`PRECHECK_LATEST_TAG = true`). Expected: no violation of `safety` and of `neverTimesOutAfterPublished`.
- `jsShortConfirm`: a delay of 12 ticks, longer than the wait. Expected: a violation of `neverTimesOutAfterPublished`. It shows that 30 steps reach a timeout, so the check of `js` is not empty.
- `jsReleaseNotGated`: the confirm gate is removed on purpose, so `github-release` does not wait for `confirm`. This is not the shape before #1161: there, a timeout of `npm_after` failed the `release` job, so `github-release` did not run (`jsBefore1161` models the wait of that shape). Expected: a violation of `releaseOnlyAfterConfirmed`.
- `jsPrecheckMisses`: `npm view` in `npm_before` reads a delayed value, so the precheck can miss a published version (`PRECHECK_SEES_DEPLOYMENTS = false`). When the `release` job fails after the publish and is re-run, it can then try to publish again, and npm refuses and fails the job. With `TARGET_REFUSES_REPUBLISH = true` (`rs#401`), `submit` refuses a version that is already published, counts the try in `duplicateAttempts`, records it in `publishFailed`, and leaves `jobOk` unset. Expected: no violation of `publishedMonotonic` (no version is published twice) or `publishedReleaseRecoverable` (every published latest-tag version remains recoverable); `noDuplicatePublish` (and therefore `safety` as a whole) is violated because the precheck can miss and attempt a duplicate publish, which shows that the check reaches that path. Every other invariant in `safety` holds. Out of scope: in the real workflow, `npm_before` stops a re-run with an error instead of resuming via `resumePublishJob`, and CONTRIBUTING gives the manual recovery steps.
- `jsPathsTest`: a release within the wait (`delay = 9` confirmed on the 10th poll at `t0 + 9`), a release refused right after `publishJob` sets `jobOk` (before the first `confirmPoll`) and while `confirm` waits, a timeout recovered by re-running only the failed jobs (`confirm`, then `github-release`) with one publish, a second publish refused by npm with `failAfterSubmit = false` recording `publishFailed` without `jobOk` while keeping `publishedReleaseRecoverable` (`PRECHECK_SEES_DEPLOYMENTS = false`, `TARGET_REFUSES_REPUBLISH = true`, as in `jsPrecheckMisses`), and two releases in a row.

How the jobs map to the model: the `release` job is `publishJob` (up to the publish). For synchronous targets (`ASYNC_PORTAL = false`, such as npm), `jobOk` is recorded when `publishJob` completes without failure or duplicate refusal (`rs#401`), matching the real workflow where `confirm` starts after `release` succeeds. The `confirm` job is `confirmPoll` (polling at `t0` first and advancing `clock` by 1 only when waiting for the next poll, `rs#399`), and re-running it is `rerunConfirm`. The `github-release` job is `githubRelease`. Outside the model: the provenance, a manual start without provenance, a `latest` newer than the version, and which release is GitHub's Latest; the tests in `.github/tests/` check them. The copied model lets a re-run `release` job end with success when the precheck reads the version as published (`resumePublishJob`); the real `npm_before` stops with an error instead, and CONTRIBUTING gives the steps by hand.

## Legacy wait-timeout design (`rs#390`, `scala#937`, `rs#385`)

Pre-migration versions (`LEGACY`, e.g. `v5.2.0` in kotlin and scala) are published by re-running the old release workflow (`publishLegacy`) under manual procedure R3 (verify no `Processing` or `Published` deployment exists on Central Portal before re-running). They do not run the new `publishJob` / `resumePublishJob` workflow.

- **State on `confirmPoll` wait timeout (`waitTimedOut`)**: For `LEGACY` versions, `confirmPoll` does not delete `confirm[v]` and does not add `v` to `publishFailed` (matching `portalResolveAt`'s `Failed` branch). Instead, it marks `confirm[v]` as `TimedOut` with `whileProcessing: true`.
- **Recovery paths**:
  - While `Processing` or after `Published` (with reflection delay `d > 0`): `rerunConfirm(v)` resets `confirm[v]` to `Waiting` (allowed for `LEGACY` even when `whileProcessing` is `true`, modeling the operator re-checking Central Portal / repo1), and `confirmPoll(v)` advances `clock` until `isVisible(s, v)` and `Confirmed` hold.
  - If Central Portal resolves to `Failed`: `publishLegacy(v)` can resubmit under R3.
- **No duplicate legacy publish**: Because `LEGACY` versions never enter `publishPending`, `publishFailed`, or `publishSkipped`, `rerunPublishJob` / `publishJob` (including `OLD_PUBLISH` in `scalaBeforeR5`) can never run on a `LEGACY` version or race with manual `publishLegacy`.
- **Invariant and witness**: `I8d` (`legacyRecoverable`, included in `safety`) asserts that `LEGACY` versions never enter `publishPending`/`publishFailed`/`publishSkipped` and always keep a recoverable `confirm` entry while `inFlightOrDone` and not yet visible. `wLegacyWaitTimedOut` witnesses reachability of the `LEGACY` wait-timeout state, and `legacyTimeoutTest` exercises the `scala#937` path end to end.
- **Scope and limits**: `confirmPoll` polls at the current `clock` (`t0`) first and advances `clock` by 1 only when waiting for the next poll (`rs#386` / `rs#399`), so the `k`-th poll runs at `t0 + (k - 1)` matching the implementation's sleep position. Time is abstracted as discrete `confirmPoll` ticks; wall-clock drift and out-of-band workflow edits outside the modeled actions are not modeled.

## Running

```sh
bash .github/quint/run-quint.sh ci          # what CI runs: typecheck, jsPathsTest/confirmBoundaryTest/targetRefusesRepublishTest/targetAllowsRepublishBoundaryTest, js with two invariants, jsPrecheckMisses with two invariants, 5 negative checks with 500 samples
bash .github/quint/run-quint.sh full 3000   # every instance; run it locally when the model changes and put the result in the pull request
```

The script uses `quint` from `PATH`, or the command in `QUINT` (CI uses `npx --yes @informalsystems/quint@0.32.0`).

quint fetches its Rust evaluator (`evaluator/v0.6.0`) from the GitHub API without authentication when `$QUINT_HOME/rust-evaluator-v0.6.0/quint_evaluator` is missing (`QUINT_HOME` defaults to `~/.quint`). That API allows 60 requests an hour per IP, which shared runners often have used up. CI therefore runs `fetch-evaluator.sh` (copied from the rs repository) first: it downloads the evaluator with `gh` and the job's token, checks its SHA-256, and puts it in `$QUINT_HOME`.

When `release.yml` or `npm-registry.py` changes what it decides, change the model first, then the code.

---

# DynamoDB EventStore OCC model (`dynamodb_occ.qnt`)

`dynamodb_occ.qnt` is a clean-room Quint specification of the runtime DynamoDB EventStore protocol implemented in `event-store-adapter-js`: optimistic concurrency control (OCC), monotonic contiguous `seq_nr`, snapshot/event consistency, concurrent conflict-and-retry, and non-atomic `BatchGetItem` snapshot reads with replay consistency. `dynamodb_occ_test.qnt` executes deterministic paths, witness reachability tests, and negative control tests against the model.

Unlike dynamic-range specs that fail Apalache's constant-bound requirement (`Expected a constant integer expression`), `dynamodb_occ.qnt` is designed for both random simulation (`quint run`) and Apalache symbolic bounded model checking (`quint verify`) by using static constant bounds (`1.to(MAX_SEQ)`), flat integer event keys (`a * (MAX_SEQ + 1) + seqNr`), fixed-width `SeqBits` bitvectors (`MAX_SEQ <= 5`), independent `var` state variables (enabling Apalache `UNCHANGED` frame pruning), and `overlapsBits` / `loadedHasDuplicate` to detect duplicate event replay.

## Criterion 1: Real-System Correspondence

`event-store-adapter-js` exposes `EventStore` and `EventStore.createDynamoDB` (`packages/library/src/event-store.ts`), configured via `DynamoDBEventStoreInput` (`packages/library/src/dynamodb-event-store-input.ts`) and initialized by `initializeDynamoDBEventStoreInternal` (`packages/library/src/internal/dynamodb-event-store.ts`). Entry validation lives in `EventEnvelope.create` (`packages/library/src/event-envelope.ts`, `W-6`), `SnapshotEnvelope.create` (`packages/library/src/snapshot-envelope.ts`), `validateEvent` / `validateEventAndSnapshot` (`packages/library/src/internal/validated-event-store.ts`, `W-9`), and `validateSeqNr` (`packages/library/src/internal/seq-nr-validation.ts`, `T-9`), with error taxonomy in `EventStoreError` (`packages/library/src/event-store-error.ts`) and `ContractRule` (`packages/library/src/contract-rule.ts`). DynamoDB write preparation and `TransactWriteItemsCommand` construction live in `packages/library/src/internal/dynamodb-persist-event.ts`, error classification in `packages/library/src/internal/dynamodb-persist-event-error.ts`, journal queries in `packages/library/src/internal/dynamodb-get-events.ts`, and `BatchGetItem` snapshot reads in `packages/library/src/internal/dynamodb-get-latest-snapshot.ts`, `packages/library/src/internal/dynamodb-batch-get.ts`, and `packages/library/src/internal/dynamodb-latest-snapshot-restore.ts`. The wire protocol is verified by `conformance/dynamodb/*.json`.

### State Variables

| Model State Variable | Real DynamoDB / TypeScript Implementation Correspondence |
|---|---|
| `journal: int -> int` (`eventKey(aid, seq_nr) -> eventId`) | `journal` table (`PK=aid (S)`, `SK=seq_nr (N)`): `persistDynamoDBEvent` Put (`packages/library/src/internal/dynamodb-persist-event.ts`), `createDynamoDBGetEvents` Query (`packages/library/src/internal/dynamodb-get-events.ts`, `conformance/dynamodb/layout.json`) |
| `headSeq: aid -> int`, `headLastEventId: aid -> int` | `head` table (`PK=aid (S)`, `seq_nr (N)` serves as both current head and OCC version token, `events (L)`): `persistDynamoDBEvent` Put/Update (`packages/library/src/internal/dynamodb-persist-event.ts`, `0` = absent) |
| `snapSeq: aid -> int`, `snapBits: aid -> SeqBits` | `snapshot` table current item (`PK=aid (S)`, `SK=skey (N)=0`, `seq_nr (N)`, `payload (B)`): `persistDynamoDBEvent` Put (`packages/library/src/internal/dynamodb-persist-event.ts`), `createDynamoDBGetLatestSnapshot` BatchGetItem (`packages/library/src/internal/dynamodb-get-latest-snapshot.ts`, `0` = absent) |
| `writers: w -> WriterState` | Concurrent callers holding `EventStore<PE, PS>` (`packages/library/src/event-store.ts`) and `LatestSnapshot<PS>` (`headSeqNr`, `snapshot`, `packages/library/src/latest-snapshot.ts`) |
| `commitLog`, `commitCount`, `nextEventId`, `flags` | Ghost / specification history variables and witness flags used only by invariants and witnesses |

### Actions and DynamoDB Condition Expressions

| Model Action | TypeScript Method & DynamoDB Request | Guard / `ConditionExpression` |
|---|---|---|
| `readHeadFirst` → `readSnapshotSecond` | `getLatestSnapshotById` → `readDynamoDBBatch` + `restoreDynamoDBLatestSnapshot` (`packages/library/src/internal/dynamodb-get-latest-snapshot.ts`, `dynamodb-batch-get.ts`, `dynamodb-latest-snapshot-restore.ts`, `BatchGetItemCommand`, `ConsistentRead: true`) | Non-atomic across `head` and `snapshot(skey=0)`; concurrent commits may interleave (`DY-9` / `R-8`: `snapshot.seqNr > headSeqNr`, not cross-checked). If `head` is absent, `restoreDynamoDBLatestSnapshot` returns `Result.ok(undefined)` (`R-1`). |
| `readSnapshotFirst` → `readHeadSecond` | Same `BatchGetItemCommand` with opposite item arrival order | Models `head` advancing ahead of `snapshot(skey=0)` (`headSeqNr > snapshot.seqNr`) and `R-1` when `head` is absent. |
| `readEventsSince` | `getEventsByIdSinceSeqNr` → `createDynamoDBGetEvents` (`packages/library/src/internal/dynamodb-get-events.ts`, `QueryCommand`, `aid = :aid AND seq_nr >= :seq_nr`, `ConsistentRead: true`, `ScanIndexForward: true`) | Replays from `snapshot.seqNr + 1` (or `1` when `LatestSnapshot` or `snapshot` is `undefined`), matching the `LatestSnapshot` contract. Tracks duplicate overlap via `overlapsBits` / `loadedHasDuplicate`. |
| `persistEvent` | `persistEvent` → `persistDynamoDBEvent` (`packages/library/src/internal/dynamodb-persist-event.ts`, `TransactWriteItemsCommand`: `journal` Put + `head` Put/Update) | `journal` (action `0`): `attribute_not_exists(aid)` (composite key `(aid, seq_nr)`). `head` (action `1`, `seqNr === 1`): `attribute_not_exists(aid)` (`ReturnValuesOnConditionCheckFailure: "ALL_OLD"`). `head` (`seqNr > 1`): `seq_nr = :prev` (`:prev = seqNr - 1`, `ALL_OLD`). |
| `persistEventAndSnapshot` | `persistEventAndSnapshot` → `persistDynamoDBEvent` (`packages/library/src/internal/dynamodb-persist-event.ts`, `TransactWriteItemsCommand`: `journal` Put + `head` Put/Update + `snapshot(skey=0)` Put) | Same `journal` and `head` conditions + `validateEventAndSnapshot` (`packages/library/src/internal/validated-event-store.ts`, `W-9`: `event.seqNr === snapshot.seqNr`). `snapshot(skey=0)` Put has no condition of its own and relies on `TransactWriteItemsCommand` atomicity. |
| `retryAfterConflict` | Caller retry loop after `EventStoreError { type: "optimistic-lock-conflict" }` (`classifyDynamoDBPersistEventError` in `packages/library/src/internal/dynamodb-persist-event-error.ts` on `TransactionConflict`, `reasons[1]` `ConditionalCheckFailed` with `seqNr === 1 || seqNr <= headSeqNr`, or `reasons[0]` `ConditionalCheckFailed`) | Reloads via `getLatestSnapshotById` + `getEventsByIdSinceSeqNr` before re-attempting write. |
| `attemptGapWrite` | `persistEvent` with `seqNr = head + 2` | Rejected by `head` condition (`seq_nr = :prev` / `attribute_not_exists(aid)`); classified by `classifyDynamoDBPersistEventError` as `EventStoreError { type: "contract-violation", rule: "W-8" }` when `seqNr >= headSeqNr + 2`. |
| `attemptZeroSeqWrite` | `persistEvent` with `seqNr = 0` | Rejected before DynamoDB call by `EventEnvelope.create` / `validateEvent` (`packages/library/src/event-envelope.ts`, `rule: "W-6"`). |
| `attemptMismatchedSnapshotWrite` | `persistEventAndSnapshot` with `snapshot.seqNr !== event.seqNr` | Rejected before DynamoDB call by `validateEventAndSnapshot` (`packages/library/src/internal/validated-event-store.ts`, `rule: "W-9"`). |

## Criterion 2: Assumptions, Bounds, and Out-of-Scope Boundaries

- **Model bounds**:
  - `dynamodbOcc`: `AGGREGATES = 1.to(2)`, `WRITERS = 1.to(3)`, `MAX_SEQ = 4`.
  - `dynamodbOccHighContention`: `AGGREGATES = Set(1)`, `WRITERS = 1.to(3)`, `MAX_SEQ = 5`.
  - `dynamodbOccVerify`: `AGGREGATES = Set(1)`, `WRITERS = 1.to(2)`, `MAX_SEQ = 3`, using `init` + `stepCore` (protocol read/write/retry transitions without store-no-op invalid-input rejections, registered in `quint-verify.json` for Apalache `quint verify --max-steps=5 --invariant=safety` to cover initialization and first writes).
  - `dynamodbOccContentionVerify`: Same constants, using reachable `initSeeded` (after `e1+s1` committed and both writers loaded `seq=1`) + `stepCore`, registered in `quint-verify.json` (`--max-steps=4 --invariant=safety`) to reach concurrent stale-writer conflicts (2 steps) and non-empty replay after a committed event (4 steps).
  - `dynamodbOccRetryVerify`: Same constants, using reachable `initAfterConflict` (after `w1` committed `e2` and `w2` hit `OptimisticLock` into `Conflict`) + `stepCore`, registered in `quint-verify.json` (`--max-steps=4 --invariant=safety`) to reach non-empty replay (3 steps) and post-conflict retry commit success (`wConflictThenRetrySucceeded`, 4 steps).
  - Random exploration: `STEPS = 30`, `SEED = 7`, `500` samples in `run-quint.sh ci`, `3000` samples in `run-quint.sh full`.
- **Assumptions**:
  - Single-item reads (`head`, `snapshot(skey=0)`) and `journal` queries use `ConsistentRead: true` (matches `DY-9`, `DY-10`, `DY-11`).
  - `TransactWriteItemsCommand` provides serializable all-or-nothing atomicity across `journal`, `head`, and `snapshot(skey=0)` in the positive instances.
  - Event payloads are abstracted as unique monotonic integer IDs in `journal` / `commitLog`; snapshot and restored writer coverage is tracked as exact `SeqBits` bitvectors over `1..MAX_SEQ` (`MAX_SEQ <= 5`) with `overlapsBits` duplicate detection so any missing, skipped, or replayed-twice sequence is immediately observable.
- **Intentionally unmodeled (out of scope)**:
  - **Snapshot retention and TTL** (`retainDynamoDBSnapshots` in `packages/library/src/internal/dynamodb-snapshot-retention.ts`, `SnapshotRetention` in `packages/library/src/snapshot-retention.ts`, history items `skey = seq_nr`, `active_history_seq_nr` GSI, `ttl`, `notifyRetentionFailure`): Runs best-effort after transaction commit and cannot alter commit outcome or `skey = 0` current snapshot state (`conformance/dynamodb/retention.json`).
  - **Network partitions / indeterminate commit outcomes** (timeout after server commit, SDK transport retries): `classifyDynamoDBPersistEventError` maps non-cancellation transport failures directly to `EventStoreError { type: "storage-error" }` without client-side idempotency tokens.
  - **Item size limits (`dynamoDBItemSize` / `rule: "D-7"` 409600 bytes in `packages/library/src/internal/dynamodb-item-size.ts`), `Query` pagination (`LastEvaluatedKey`), `BatchGetItem` retry backoff (`UnprocessedKeys`), `__config__` initialization (`packages/library/src/internal/dynamodb-store-configuration.ts`), `occurredAt` wall-clock timestamps, and serializer failures**: Orthogonally covered by `conformance/dynamodb/{configuration,item-shapes,read,write-errors}.json`.

## Criterion 3: Positive Invariants, Negative Mutations, and Witness Reachability

### Positive Invariants (`safety`)

1. `seqNrMonotonicAndContiguous` (I1): `headStepBroken == false`; when `headSeq[a] > 0`, `headSeq[a] <= MAX_SEQ` and `journal` keys for `a` equal `1..headSeq[a]` (no gaps, no orphans). When `headSeq[a] == 0`, `journal` and `snapshot` for `a` are empty.
2. `noDuplicateOrOverwrite` (I2): `journalOverwritten == false`, and every stored `journal[eventKey(a, k)]` matches the immutable `commitLog[eventKey(a, k)]`.
3. `snapshotConsistentWithJournal` (I3): `snapMonoBroken == false`; when `snapSeq[a] > 0`, `headSeq[a] > 0`, `snapSeq[a] <= headSeq[a]`, and `snapBits[a]` equals `prefixBits(snapSeq[a])` and is a subset of `journal` for `a`.
4. `headMatchesLatestJournal` (I4): `headSeq[a] == maxJournalSeqOf(journal, a)` and `journal[eventKey(a, headSeq[a])] == headLastEventId[a]`.
5. `replayConsistency` (I5): Every writer in `ReadyToWrite` holds `not(loadedHasDuplicate)` and `loadedBits == prefixBits(loadedSeqNr)` with `0 <= loadedSeqNr <= commitCount[a]` (even after non-atomic `R-8` reads where `observedSnapSeq > observedHeadSeq`), and combining current `snapBits[a]` with `journal` from `snapSeq[a] + 1` has no overlap (`not(overlapsBits(baseBits, tailBits))`) and equals `prefixBits(commitCount[a])`.
6. `occLinearizable` (I6): `commitCount[a] == headSeq[a]` (no lost updates under concurrent writers).

### Negative Mutation Instances (Non-Vacuity Proofs)

| Negative Instance | Disabled Safeguard | Expected Violated Invariant |
|---|---|---|
| `noHeadOccCheck` | `CHECK_HEAD_OCC = false` (drops `head` `ConditionExpression`) | `seqNrMonotonicAndContiguous` |
| `noJournalNotExists` | `CHECK_HEAD_OCC = false`, `CHECK_JOURNAL_NOT_EXISTS = false` (drops `journal` `attribute_not_exists(aid)`) | `noDuplicateOrOverwrite` |
| `noSnapshotSeqCheck` | `CHECK_SNAPSHOT_SEQ_MATCH = false` (drops `W-9` check) | `snapshotConsistentWithJournal` |
| `nonAtomicWrite` | `ATOMIC_TX = false` (allows partial `journal` write when `head` fails) | `seqNrMonotonicAndContiguous` |
| `replayFromHeadBug` | `REPLAY_FROM_SNAP_PLUS_ONE = false` (replays from `headSeqNr + 1` instead of `snapshot.seqNr + 1`) | `replayConsistency` |

### Witnesses and Path Tests (`dynamodb_occ_test.qnt`)

- `dynamodbOccPathsTest` exercises all actions and reaches all 8 witnesses (`wEventOnlyCommitted`, `wEventAndSnapCommitted`, `wConflictObserved`, `wConflictThenRetrySucceeded`, `wSnapAheadOfHeadObserved`, `wGapRejected`, `wInvalidInputRejected`, `wReplayCompleted`), including conformance scenarios `R-1`, `R-8` (`dynamodb-snapshot-ahead-of-head`), `W-6`, `W-8`, `W-9`, and `DY-19`.
- `dynamodbOccVerifyPathsTest` proves that `initSeeded` and `initAfterConflict` are exact reachable states from `init`, and verifies that concurrent conflict (2 steps), non-empty replay (4 steps), and post-conflict retry commit success (4 steps) are reachable within the `max_steps` bounds configured in `quint-verify.json`.
- `replayFromHeadBugTest` is a deterministic negative control proving that `REPLAY_FROM_SNAP_PLUS_ONE = false` triggers duplicate replay (`loadedHasDuplicate == true`) on the `R-8` (`headSeq=1`, `snapSeq=2`) path and violates `replayConsistency`.

## Criterion 4: CI Integration

- **Random simulation & path tests**: `.github/quint/run-quint.sh` executes `dynamodb_occ.qnt` and `dynamodb_occ_test.qnt` alongside `release_path.qnt` and `release_path_js.qnt` in both `ci` (500 samples, invoked by `.github/workflows/ci.yml`'s `release-model` job) and `full` (default 3000 samples).
- **Apalache symbolic verification**: `quint-verify.json` registers `dynamodbOccVerify` (`max_steps: 5`, `timeout_sec: 300`), `dynamodbOccContentionVerify` (`max_steps: 4`, `timeout_sec: 300`), and `dynamodbOccRetryVerify` (`max_steps: 4`, `timeout_sec: 300`), executed by `.github/workflows/quint-verify.yml`.
- **ITF Model-Based Testing (`dynamodb_occ_mbt.qnt`)**: `dynamodb_occ_mbt.qnt` imports `dynamodb_occ.qnt` as `occ` without modifying it and defines `dynamodbOccMbt` and `dynamodbOccHighContentionMbt` with single-step atomic snapshot reads (`readLatestSnapshot` / `retryReadLatestSnapshot`). `run-quint.sh` checks both modules via `OCC_MBT_POSITIVE` (`--step=stepMbt --invariant=safety`), and `.github/workflows/ci.yml`'s `quint-mbt` job runs `pnpm run test:quint-mbt` to replay generated ITF traces against the real Memory and SQLite `EventStore` implementations (including negative controls).
