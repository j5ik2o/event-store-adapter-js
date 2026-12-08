# Spanner ABORTED retry waits

Manual read-write transactions retain the existing `transactionRetryLimit`. The initial attempt does not count toward that limit. Each retry opens a fresh transaction and repeats the head check with the same envelope and sequence number.

After rollback and transaction release, a retry waits for the first valid binary `google.rpc.RetryInfo` duration in the error metadata. Durations round upward to integer milliseconds, with a 1ms minimum. A valid duration above 60000ms stops with a storage error that retains the ABORTED cause. It never retries earlier by shortening that hint.

Missing or invalid metadata uses equal jitter. Retry caps are 50, 100, 200, 400, 800, then 1000ms. Each selected delay is an integer between half its cap and the cap, inclusive. Exhaustion returns the existing storage error before inspecting metadata or scheduling another wait.

A monotonic clock checks elapsed time after each timer wake. An early wake schedules the positive remainder. Timers retain their references and can keep the process alive while the operation is pending. Dropping the Promise or racing it against a timeout does not cancel retries. This adds no AbortSignal, total deadline, or SDK runner.

When an ABORTED attempt has a non-empty `transaction.id` and `transaction.session.id`, the next fresh transaction sets `multiplexedSessionPreviousTransactionId` using a cloned ID only if its `session.id` matches. If the session rotates, the session or transaction ID is missing, or the transaction object rejects assignment, inheritance is abandoned safely without reading or writing private SDK flags or reusing released sessions. On `@google-cloud/spanner` 8.7.1 and 9.0.0 with regular sessions, the SDK ignores this field on the wire; on multiplexed sessions (default in 8.7.1 and 9.0.0, and always in 9.1.0), the SDK sends it on begin and inline-begin requests. Sending this ID does not guarantee Cloud Spanner lock priority, throughput, or starvation improvements, and it leaves the ADR 0009 wait-after-cleanup contract unchanged.

Transaction acquisition failures, domain rejections, non-ABORTED failures, and failures after commit retain their existing error behavior. After-commit effects run once on success. The policy follows [common ADR 0009](https://github.com/j5ik2o/event-store-adapter/blob/ea561f8d2a1d008a9196e8b189268741fbc0c9ff/docs/adr/0009-bound-manual-spanner-aborted-retry-waits.md). Production contention benefits and real Spanner behavior have not been measured for this change.

The peer verification script tests the minimum version of each branch of the declared `@google-cloud/spanner` peer range, plus 9.1.0 labelled as a representative version. It does not test every allowed version. It fails when a branch minimum is missing from its version list or when the range uses anything other than caret branches joined by `||`.

The script installs each version in its own temporary dependency tree and removes that tree on success or failure. It fails unless the adapter, SDK, gRPC transport, and protobufjs modules that the cases load come from that tree, and it checks that the workspace copies of those modules are rejected. Its JSON records the version role, the Node.js version, the loaded module paths and package versions, the descriptor hash, and the lockfile hash before cleanup; those paths are no longer available afterward.
