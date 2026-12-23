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

The host probe in CI #160 verifies that eventfd cancellation readiness is observed and
that the socket remains usable afterward. It does **not** prove that the poll thread was
already blocked when the eventfd write occurred. The existing `started` handshake is
before the `poll()` syscall and is not a deterministic kernel-entry barrier. The probe
must not be described as a deterministic blocked-poll wake test.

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

## Current evidence

- CI #160 passed registry/sequence tests, peer-death poll probe, eventfd cancellation
  probe, arbitration model, Android NDK r27d Bionic syntax checks, pinned Wine patch
  application, and complete source-integration checks:
  https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51265647181
- The peer-death probe is host-kernel evidence for `POLLHUP` after peer exit.
- The eventfd probe establishes persistent cancellation readiness and confirms that
  eventfd use does not mutate socket state. It is not a deterministic proof that a
  thread already blocked inside `poll()` was awakened.
- The arbitration model verifies one winner and one corresponding modeled side effect
  across concurrent races. It is not production Wine lifecycle coverage.
- NDK checks are syntax-only. They do not compile/link the complete Wine runtime or
  validate execution on Android.
- No production monitor, Wine/Bionic upstream change, full Proton/Wine runtime build,
  WCP package, APK, or device installation has been made for this work.

## Decision

Do not implement the monitor yet. First resolve the exit-path inventory, startup
fail-closed behavior, poll error policy, descriptor/join lifecycle, and process-wide
termination path using evidence from the current repository and already established
pinned-source findings. Preserve the existing FSYNC implementation unchanged until
those conditions have testable answers.
