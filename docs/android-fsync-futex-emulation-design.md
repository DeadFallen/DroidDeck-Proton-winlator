# Android FSYNC waitv emulation: integration design

## Goal

Keep Wine's upstream FSYNC object model and wait/acquire logic, but replace the
Linux `futex_waitv` syscall that Android app seccomp may block. This path must
not require DRM syncobj or a render node.

## Shared notification word

Use the first 32-bit word of FSYNC shared-memory entry 0 as a process-shared
sequence counter. Wine's allocator explicitly reserves shared-memory index 0,
so no event, semaphore, or mutex owns this slot. The normal object entries
remain unchanged.

Both `wineserver/server/fsync.c` and `ntdll/unix/fsync.c` map the same FSYNC
shared-memory file. Their existing `futex_wake()` wrappers are the narrow
notification points: increment the shared sequence with release ordering,
then issue a process-shared `FUTEX_WAKE(INT_MAX)` on the sequence word.

## Wait algorithm

For a one-entry vector, keep the direct object-futex wait using ordinary
`FUTEX_WAIT_BITSET`; this preserves the low-overhead path and avoids global
broadcasts for the common single-object case.

For vectors with multiple entries:

1. Acquire-load the shared sequence.
2. Scan the original vector in order. If a futex word differs from its expected
   value, return that vector index, matching `futex_waitv` semantics.
3. Call ordinary `FUTEX_WAIT_BITSET` on the shared sequence with the snapshot
   value and the original absolute deadline.
4. On wake, `EAGAIN`, or `EINTR`, rescan the original vector. Preserve
   `ETIMEDOUT` and other fatal errno values.

The sequence snapshot before the scan closes the lost-wakeup window: a signal
between the snapshot and the futex syscall changes the sequence, causing the
kernel to return `EAGAIN` rather than sleeping past the signal.

The emulation is intentionally limited to Wine FSYNC's shared futex words.
It is not a general replacement for arbitrary process-private `futex_waitv`
vectors.

## Notification coverage

The upstream Wine FSYNC implementation has a small number of futex wake sites:
server-side event signaling and abandoned-mutex handling, plus ntdll-side
semaphore release, event set/pulse, and mutex release. Notifying in the two
existing `futex_wake()` wrappers covers those state transitions without
duplicating notification calls at each object operation. APC waits use an
FSYNC event in the same shared-memory area and therefore use the same path.

## Performance trade-off

A single sequence word is correct but broadcasts every notification to all
FSYNC waiters. Waiters whose own object did not change rescan and sleep again.
This creates a thundering-herd cost under high contention and may be slower than
ESYNC for workloads with many unrelated wait sets.

Before integrating into Wine, test correctness under cross-process races and
measure wake amplification with many waiters. If broadcast overhead is too
high, investigate a shared waiter registry that maps each object to the
specific wait groups interested in it. That design is more selective but has
substantially harder registration, teardown, and race semantics.

## Current status

The standalone prototype and CI test validate sequence-based wait-any,
absolute timeout, early-notification safety, and cross-process spurious-wake
handling. They do not yet modify Wine sources or prove FSYNC object semantics,
APC behavior, wait-all, abandoned mutex handling, or performance on Android.
