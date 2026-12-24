# Android FSYNC lifecycle monitor: design gate

> **Status: design-only. No production monitor is implemented.**
>
> This note records the current candidate architecture and the conditions that must be
> satisfied before changing pinned Wine lifecycle code. Host probes and model tests are
> not evidence that the monitor is safe on Android or in Winlator.

## Context

The selective waiter registry uses process-shared futex waits. The existing pinned Wine
connection path can retry when a wineserver exits before accepting a new connection,
but that does not establish recovery for already-connected ntdll threads sleeping on
the old shared-memory inode. After abnormal server death, those mappings do not migrate
to the new inode. An infinite futex wait may therefore outlive the server unless some
other lifecycle event wakes or terminates the client process.

A monitor is being considered only to detect this failure and terminate or otherwise
recover the affected client process. It is not a transparent shared-memory remapping
mechanism.

## Candidate descriptor design

- Monitor one existing client-to-wineserver `fd_socket` using `poll()` with
  `events = 0`. Do not request `POLLIN`, consume socket data, or call
  `getsockopt(SO_ERROR)`; the latter can clear a pending socket error.
- Treat confirmed `POLLHUP` as the peer-death signal. `POLLERR` alone is ambiguous;
  `POLLNVAL` indicates a local descriptor-lifecycle bug. Unexpected poll errors
  need an explicit non-spinning policy.
- Use a dedicated `eventfd` as a local cancellation descriptor. Poll it for
  `POLLIN` alongside `fd_socket`. Local orderly shutdown writes to eventfd, so
  cancellation does not mutate the shared Wine socket.
- The eventfd readiness is level-triggered and persistent until drained. A write that
  happens before the monitor enters `poll()` is therefore not lost.
- Do not use periodic timeout polling. It adds wakeups without solving a new problem.

The host probe in CI #162 writes to eventfd **before creating the poll worker**, then
verifies that the worker observes the already-pending readiness. This deterministically
tests the pre-poll ordering and persistent eventfd readiness. It does **not** prove that
a thread already blocked inside `poll()` was awakened by the write. It also does not
prove Android Bionic or target-kernel behavior.

## Lifecycle arbitration candidate

A process-wide atomic state is required, with at least:

- `ACTIVE`: monitor may report peer death.
- `LOCAL_EXIT`: ordinary local shutdown has claimed lifecycle ownership.
- `SERVER_DEAD`: monitor has claimed abnormal peer death.

Candidate transitions:

1. Normal orderly exit attempts `ACTIVE -> LOCAL_EXIT` before local descriptor teardown,
   writes eventfd, joins the monitor, then closes descriptors.
2. The monitor attempts `ACTIVE -> SERVER_DEAD` only after observing `POLLHUP`.
3. Exactly one compare-and-swap winner owns the corresponding side effect.
4. If the monitor wins, the process must be terminated or recovered through a proven
   process-wide path. Merely waking one Wine thread is insufficient if other threads
   remain blocked on the old mapping.
5. If local exit wins, the monitor must leave through eventfd and must not interpret
   local descriptor teardown as server death.

This is a candidate state machine, not a production-ready protocol. The CI arbitration
test is a model of winner/side-effect exclusivity; it does not exercise Wine's actual
exit paths, signal delivery, descriptor reuse, monitor join, or Bionic behavior.

## Blocking issues before implementation

1. **Complete exit-path inventory.** Every path after monitor startup must be classified:
   `process_exit_wrapper()`, `abort_process()`, direct `exit()`, direct `_exit()`,
   fatal signals, thread cancellation, and any early startup failure. The known
   `abort_process()` path uses `_exit`, which is process-wide on Bionic and does not
   run atexit handlers. Other direct exit paths and their ordering still need a complete
   source-proven inventory.
2. **Exit ordering.** An atexit callback is too late to claim local exit at the instant an
   arbitrary caller enters `exit()`. It also runs in LIFO order, so callbacks registered
   later may run first. A reliable hook must cover the real exit entry points, not assume
   that a late cleanup callback is an early lifecycle notification.
3. **Monitor startup failure.** If thread or eventfd creation fails, FSYNC must not be
   exposed as active without the promised peer-death handling. Define and prove a
   fail-closed fallback before enabling wait paths.
4. **Poll error policy.** Specify behavior for `EINTR`, `POLLERR`, `POLLNVAL`, and
   unexpected poll failures. Do not spin, misclassify ambiguous errors as peer death,
   or silently leave infinite waiters stranded.
5. **Cancellation and descriptor lifetime.** Define eventfd write failure handling,
   monitor termination, join ordering, and when either descriptor may be closed or
   reused. Closing a descriptor from another thread is not a reliable poll cancellation
   mechanism.
6. **Process-wide termination.** Identify an existing, correct Wine/Bionic path for
   monitor-detected server death. It must not deadlock with Wine locks or race normal
   cleanup. Do not invent a termination call based only on host behavior.
7. **Resource budget.** Quantify the extra native thread, stack mapping, eventfd, and
   per-process bookkeeping cost on the target device. A default pthread stack is not
   automatically resident RAM, but its virtual/resource cost still matters.
8. **Android validation.** Host Linux results do not prove Redmi 14C / HyperOS Bionic
   behavior. Any device experiment requires explicit approval for a runtime build and
   controlled test.

## Poll observation policy model

A small pure classifier has been added in `android-fsync-poll-policy.h`, with a
table-driven test in `tests/test-android-fsync-poll-policy.c`. It records the
candidate interpretation without introducing a Wine monitor:

| Observation | Classification | Required handling |
|---|---|---|
| `poll()` returns `-1/EINTR` | Retry | Re-check lifecycle/cancellation before polling again |
| `poll()` returns another error | Syscall failure | Do not spin or claim server death |
| `poll()` returns zero | Unexpected timeout | The proposed monitor uses no periodic timeout |
| Cancellation eventfd has `POLLIN` | Local cancellation readiness | Consult lifecycle arbitration; do not infer winner from readiness alone |
| Socket has `POLLHUP` | Peer-HUP evidence | Attempt ACTIVE-to-SERVER_DEAD arbitration |
| Socket has `POLLERR` | Ambiguous socket error | Never treat as confirmed peer death |
| Socket has `POLLNVAL` | Invalid local descriptor | Treat as local lifecycle/FD bug, not server death; suppress coincident HUP/ERR bits |
| Cancellation fd has `POLLERR`, `POLLHUP`, or `POLLNVAL` | Cancellation channel failure | Fail the monitor protocol explicitly; suppress coincident `POLLIN` |
| Cancellation and socket HUP are both ready | Both observations | Preserve both; atomic lifecycle state decides the winner |

The classifier intentionally reports simultaneous healthy cancellation readiness and
socket HUP as two observations. Readiness ordering is not lifecycle ownership. Invalid
socket or cancellation descriptors suppress coincident readiness bits so a broken local
FD cannot be mistaken for peer death or orderly cancellation. It also treats socket
readability as unexpected because the proposed socket poll requests no ordinary
data events.

This is a policy model, not production behavior. It does not call `poll()`, retry
syscalls, perform a compare-and-swap, wake waiters, or terminate a process. The
table-driven host test and Bionic syntax check are being added to CI; a passing test
will validate only this classification matrix.


## Fail-closed startup and cancellation policy model

Added `android-fsync-monitor-startup.h` and
`tests/test-android-fsync-monitor-startup.c`. This is a pure policy model; it
does not create descriptors or threads and is not connected to Wine.

The startup decision matrix is deliberately conservative:

| eventfd creation | pthread creation | worker readiness acknowledgement | Model decision |
|---|---|---|---|
| failed | not attempted | no | Disable FSYNC before exposing the monitor-dependent path |
| succeeded | failed | no | Disable FSYNC and close the eventfd; no monitor worker is considered live |
| succeeded | succeeded | absent/failed | Fail-stop; do not close descriptors or enable FSYNC while worker lifetime is uncertain |
| succeeded | succeeded | succeeded | Permit FSYNC activation |

The model assumes the Bionic `pthread_create()` failure contract established in the
read-only Android 16 source audit: a nonzero return is reported only after failed
thread initialization has replaced the start routine with a no-op and released the
startup handshake. This is source-level AOSP evidence, not a Redmi 14C runtime proof.
A successful return still needs an explicit worker-entry acknowledgement before FSYNC
is exposed. No timeout or periodic poll is proposed for that handshake.

Cancellation write policy for a nonblocking eventfd carrying one 64-bit increment:

- exactly an 8-byte write: cancellation has been queued; a short nonnegative write is
  treated as a protocol failure;
- `EINTR`: retry the write;
- `EAGAIN`: treat cancellation as already pending because the eventfd counter is
  saturated and remains readable;
- any other error: cancellation is unproven; do not perform an unbounded join or close
  descriptors on the assumption that the monitor exited.

A failure after the monitor is live cannot safely be downgraded to ESYNC: FSYNC waiters
may already be blocked. The model therefore marks it fail-stop. It does **not** choose
or implement the process-termination primitive; that remains a blocker until a
Wine/Bionic path is source-proven and tested. The same applies if the monitor's
`poll()` fails unexpectedly after activation.

### Exit-path inventory status from this repository

The repository contains multiple Wine shutdown-related patch artifacts, which reinforce
that there is no single atexit-only hook to assume:

- `patches/wine-hotfixes/pending/ntdll-block-apcs-until-process-exit-state-is-set.patch`
  documents the `NtTerminateProcess()` window where other threads have been stopped
  before the process-exit state is published.
- `patches/wine-hotfixes/em-fixups/0041-ntdll-terminate-on-contended-srw-locks-during-process-exit.patch`
  documents `RtlExitUserProcess()`, `NtTerminateProcess()`, and process-detach
  callbacks as distinct points in shutdown ordering.
- `patches/wine-hotfixes/pending/ntdll-connect-again-when-an-exiting-server-resets-the-connection.patch`
  concerns a new connection queued against an exiting wineserver. It does not cover
  already-connected client threads blocked on the old shared mapping.

These files are patch artifacts in this repository, not a complete inventory of every
call to `exit()`, `_exit()`, fatal signal, or thread teardown in the pinned Wine tree.
They cannot be used as proof that a monitor hook covers every exit path. The inventory
therefore remains **incomplete**, and production monitor work remains blocked.

The new host test covers only the policy table above. It does not validate Bionic thread
creation, eventfd syscalls, monitor readiness, join behavior, or process termination.

## Current evidence

- CI #162 passed registry/sequence tests, peer-death poll probe, eventfd pre-signal
  cancellation probe, arbitration model, Android NDK r27d Bionic syntax checks, pinned
  Wine patch application, and complete source-integration checks:
  https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51281702892
- The peer-death probe is host-kernel evidence for `POLLHUP` after peer exit.
- The eventfd probe establishes persistent cancellation readiness when the signal is
  written before the poll worker is created. It does not prove wakeup of an already
  blocked poll thread or target Android behavior.
- The arbitration model verifies one winner and one corresponding modeled side effect
  across concurrent races. It is not production Wine lifecycle coverage.
- NDK checks are syntax-only. They do not compile/link the complete Wine runtime or
  validate execution on Android.
- CI #168 passed the poll observation policy matrix, Android NDK r27d Bionic syntax check, all registry/sequence and lifecycle-model tests, pinned Wine patch application, and complete source-integration validation. This is host/source validation only.
- CI #174 passed the fail-closed startup/cancellation policy test, all registry and sequence tests, peer-death probe, exit-arbitration model, poll-policy matrix, Android NDK r27d Bionic syntax checks (including the new startup policy test), both pinned Wine transformations, and complete source-integration validation: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51514041340. This is host/source evidence only; it does not execute the monitor on Android or prove any runtime termination path.
- No production monitor, Wine/Bionic upstream change, full Proton/Wine runtime build,
  WCP package, APK, or device installation has been made for this work.

## Decision

Do not implement the monitor yet. First resolve the exit-path inventory, startup
fail-closed behavior, poll error policy, descriptor/join lifecycle, and process-wide
termination path using evidence from the current repository and already established
pinned-source findings. Preserve the existing FSYNC implementation unchanged until
those conditions have testable answers.
