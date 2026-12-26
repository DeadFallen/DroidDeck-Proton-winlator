# Android FSYNC selective waiter registry

> **Status: experimental prototype.** This document describes the source patch series on
> `fsync-registry-owner-recovery`, not a released or Android-runtime-validated feature.
> A passing host-side test does not prove that the patch is correct on a device or faster
> than ESYNC.

## Scope and pinned source

The port targets the Android ARM64 Winlator runtime and the Wine source commit:

- Repository: [The412Banner/proton-wine](https://github.com/The412Banner/proton-wine)
- Branch: `banner-proton/11.19`
- Commit: `d234818bb65b8dd15b5225025cc4f38839543b07`

The implementation is applied by two ordered transformations:

1. `scripts/port-android-fsync-futex-waitv-emulation.sh`
2. `scripts/port-android-fsync-wait-registry.sh`

The first restores the pinned upstream Wine FSYNC implementation in the two FSYNC
translation units, removes the Android DRM-syncobj FD handoff, and provides an Android
compatibility path based on ordinary shared futex operations. The second replaces the
global wake-all behavior for keyed multi-object waits with a shared selective waiter
registry.

This is not a change to FEX. It does not replace the Android system GPU driver.

## Runtime architecture

### Shared memory and ownership

Wineserver creates the ordinary FSYNC shared-memory object and a companion object whose
name is the ordinary name with the `-waitv` suffix. The companion mapping contains
`struct wine_fsync_waitv_registry`, defined in
`android-fsync-waitv.h`.

The server initializes and maps the registry. If a stale companion object exists, the server removes it before creating the new object and treats unexpected unlink errors as fatal. Each ntdll process derives the same name
from the ordinary FSYNC shared-memory name, opens it read/write, checks that its size
matches the expected structure, and maps it with `MAP_SHARED`. The client validates the registry magic and version
immediately after mapping and exits with an explicit error on mismatch, rather than
allowing every wait-any operation to fail later. The client and server therefore operate
on the same registry rather than process-local copies.

On orderly wineserver exit, the registered `shm_cleanup()` handler unmaps and closes the
companion mapping and unlinks its name. This is an `atexit` cleanup path, not crash recovery:
`SIGKILL`, kernel termination, or a process crash can leave the shared-memory name behind.
A subsequent wineserver startup removes a stale companion name before creating a fresh
registry. Existing client mappings to the old object are not migrated to the new inode.
The pinned Wine 11.19 `server_connect()` path retries connection setup when a server exits
before accepting a new connection, but that is a fresh-connection path; it does not prove
that already-connected client threads blocked in a futex are terminated or reattached after
an abnormal server death. That surviving-client case remains an explicit runtime lifecycle
risk.

The integration harness checks that the server fully initializes the companion mapping
before registering normal-exit cleanup, and that cleanup unmaps, closes, then unlinks it.
These source-order checks do not prove abnormal-shutdown behavior.

The registry uses fixed-size slots and hash buckets. Each waiter publishes the FSYNC
shared-memory indices of the objects in its wait vector as stable keys. Each bucket has a
sticky bitmap-word summary, published with sequentially consistent ordering after its slot bit, so a notifier scans only words
that have ever contained a waiter rather than all 16 words. These per-bucket summaries add
8,192 bytes to the shared registry. Bucket collisions are allowed,
but a wake is accepted only after checking exact keys. A wake is followed by
a recheck of the actual futex/object state, so a bucket collision is not itself a
successful wait result.

### Slot lifecycle and recovery

The slot owner field is authoritative; the `used` bitmap is the published-slot index.
Allocation claims an owner, initializes the slot, then publishes the bitmap bit. Release
first claims a `RELEASING` owner state, removes bucket membership and clears slot state,
then clears the owner last.

A sweeper can reclaim slots whose owner is known to be dead. It also examines slots that
were claimed but not yet published. A reaper uses an owner-state claim so that cleanup can
be retried if a previous cleaner dies partway through. Wake paths ignore free and
`RELEASING` slots.

**Known limitation:** liveness uses PID/TID probing through `tgkill(pid, tid, 0)`.
Linux TID reuse can make a stale owner temporarily appear alive. The current design does
not prove immunity to PID/TID reuse; this remains an explicit open issue.

### Wait and wake paths

- Single-object waits retain the direct futex path.
- Multi-object keyed waits register in per-object hash buckets.
- Signalers wake slots matching the relevant FSYNC shared-memory index.
- Waiters rescan the vector and recheck object state after wakeups.
- Unknown/unkeyed entries and registry exhaustion use the shared sequence futex fallback. Each fallback waiter owns a recoverable PID/TID slot in a separate shared table. The notifier's hot path checks a sticky summary of bitmap words and then only the published
bitmap words; it performs no owner-liveness syscalls. Dead owners are reclaimed when
fallback-table allocation pressure triggers a sweep.
- APC entries are unkeyed. Multi-object APC waits therefore use the sequence fallback;
  notifier paths advance and wake that sequence while fallback waiters exist.
- Mixed FSYNC/server-object waits release acquired FSYNC references and fall back to the
  wineserver wait path.

The object-key lifetime audit was checked against pinned Wine 11.19 source:
`get_object_for_wait()` obtains the object through `get_object()`; cached lookups
increment the shared refcount, while uncached lookups receive a reference from the
server request. `put_objects()` releases those references only after the wait path
returns. Thus the FSYNC shared-memory index used as a registry key remains pinned
for the duration of both wait-any registration and wait-all sequential waits.
The integration harness checks this reference-acquisition and release chain.

The Android compatibility path probes `FUTEX_WAIT_BITSET`, the ordinary futex operation
used by this implementation. It does not require the Android `futex_waitv` syscall.

### Shared-memory footprint and scan-cost model

With the current ABI-v3 constants and the 64-bit Android target layout, the fixed registry
occupies approximately 688,408 bytes (672.3 KiB): primary waiter slots account for
540,672 bytes, hash buckets for 139,264 bytes, fallback owner slots for 8,192 bytes,
and the primary/fallback bitmaps plus header for the remainder. This is a fixed shared
mapping per wineserver registry, not a per-waiter allocation. It is bounded and does not
grow with session duration.

The notification hot path has bounded summary overhead but data-dependent candidate work:

- A keyed notifier reads at most 16 bitmap words from the selected bucket's sticky
  `words_seen` summary. It then visits only published slot bits in those words and
  compares each candidate's exact key list (up to 128 keys) before waking it.
  Hash collisions therefore affect scan cost, not correctness.
- The fallback-active check reads the sticky overflow flag first. Without overflow,
  it examines at most 16 fallback bitmap words ever published; after sticky overflow
  it returns immediately and broad sequence notification remains enabled.
- Primary allocation scans at most 1024 owner fields and, only when full, may perform
  up to 1024 PID/TID liveness probes during reclamation. Fallback allocation has the
  same table-scale pressure behavior before overflow; after overflow, new fallback
  registrations take the constant-time early return. These scans are deliberately
  outside the notifier hot path.

The worst-case keyed bucket can still contain many colliding waiters, so the design does
not claim constant-time notification. Reducing that candidate work would require a
different collision/index structure and matched measurements; changing the current
summary or owner-publication ordering without such evidence risks missed notifications.
No performance advantage over ESYNC is established.

### Wait-all rollback

Wait-all may speculatively acquire one or more objects and then discover that a later
object is unavailable. Rollback restores the earlier resources. Restoring a mutex,
semaphore, or auto-reset event must also wake threads sleeping on that resource; otherwise
a waiter can remain asleep until an unrelated wake or timeout.

The patch adds keyed wakes after those restorations. It tracks only mutexes acquired by
the current wait-all attempt, preserves recursively owned mutexes, and restores an
abandoned-mutex sentinel rather than converting it to an ordinary free mutex. An already
pending alertable APC is checked before resource acquisition.

## Apply and run source-level tests

From the repository root, with the exact pinned Wine checkout available at `wine/`:

```sh
bash scripts/port-android-fsync-futex-waitv-emulation.sh "$PWD/wine"
bash scripts/port-android-fsync-wait-registry.sh "$PWD/wine"

bash tests/test-android-fsync-wait-registry.sh
bash tests/test-android-fsync-futex-waitv.sh
bash tests/test-android-fsync-futex-waitv-integration.sh all "$PWD/wine"
```

The transformation scripts reject an unexpected Wine commit and use exact source anchors.
A successful transformation means the patch applied; it does not mean Wine compiled or
ran successfully.

Latest complete source-level validation: [CI run #168](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51288478752) passed registry and shared-sequence tests, the wineserver peer-death poll probe, deterministic pre-signaled eventfd cancellation probe, local-exit/server-death arbitration model, the new poll-observation policy matrix, Android NDK r27d Bionic syntax checks, both pinned-source transformations, and all source-integration checks. The eventfd probe verifies persistent cancellation readiness when the signal is written before the poll worker is created; it does not prove wakeup of a thread already blocked in poll(). The arbitration test and poll classifier are policy/models, not production lifecycle coverage. This remains source/host validation only; it is not Android device-runtime evidence.

The CI workflow is
[`.github/workflows/test-android-fsync-wait-registry.yml`](../.github/workflows/test-android-fsync-wait-registry.yml).
It runs registry/state-recovery tests, the shared-sequence baseline, applies both
transformations to the pinned Wine source, then runs source-integration checks including
an extracted helper compile/runtime harness.

## Validation status and evidence

Keep these validation levels separate:

| Level | What it establishes | Current status |
|---|---|---|
| Registry unit/stress tests | Slot allocation, wake matching, primary/fallback recovery, concurrent reapers, sparse summaries, and deterministic notifier races | CI run #160 passed |
| Wait-all rollback tests | Regression model and source wiring for rollback wakes | CI run #160 passed the complete source workflow; dedicated rollback coverage also passed in prior runs |
| Patch application | Both transformations match and modify the pinned Wine source | CI run #160 passed |
| Full integration checks | Client/server wiring, notifier paths, extracted helper harness, and shared-memory initialization/cleanup ordering | CI run #160 passed all integration checks |
| Android Bionic syntax check | FSYNC test translation units parsed by NDK r27d for `aarch64-linux-android35`, with warnings treated as errors | CI run #160 passed; syntax-only, no link |
| Full Android ARM64 Wine compile | Complete Wine/ntdll/wineserver compilation, ABI and link behavior in the target build | Not yet established |
| Winlator device runtime | Correctness under real wineserver/ntdll processes and real wait workloads | Not yet validated for this registry revision |
| Performance vs ESYNC | Repeatable A/B measurements on the same device and workload | Not measured; no speed claim is made |

A previous device log from a different FSYNC revision reported
`droiddeck-fsync: enabled (WINEFSYNC=1, FUTEX_WAIT_BITSET probe passed)` and
`fsync: up and running.`. Those lines prove capability probing and backend startup only;
they do not validate this selective registry revision, correctness under load, or
performance.



## Lifecycle monitor design gate

The candidate `fd_socket` plus dedicated eventfd cancellation design and its unresolved
requirements are documented separately in [ANDROID-FSYNC-MONITOR-DESIGN.md](ANDROID-FSYNC-MONITOR-DESIGN.md).
No production monitor has been implemented. CI #168 validates only host probes, lifecycle
models, Bionic syntax, pinned patch application, and source integration. The new
poll-observation classifier is test/policy code only and is not wired into Wine. Complete
exit-path coverage, fail-closed startup, poll-error handling, descriptor/join ordering, a
proven process-wide termination path, and device resource/runtime validation remain blockers.

## Device test plan (after source and Android build gates pass)

1. Use a disposable Winlator container and record the exact WCP/runtime revision.
2. Confirm wineserver startup and ntdll mapping of the same `-waitv` shared object.
3. Exercise single waits, wait-any, wait-all, APC-alertable waits, abandoned mutexes,
   timeout, interruption, object destruction, and concurrent process/thread exit.
4. Repeat create/wait/signal/close cycles and long sessions while collecting Winlator logs.
5. Check memory use and system responsiveness, especially under registry pressure and
   fallback activation.
6. Run matched FSYNC and ESYNC A/B tests with identical container, game/workload,
   settings, thermal state and measurement window. Report median and variance; do not
   infer speed from a successful launch.

No runtime build, WCP packaging, APK build, installation, or PR merge is implied by these
source-level steps. Those actions require a separate explicit go-ahead.

## Open risks

- PID/TID reuse can delay stale-slot reclamation.
- Registry exhaustion intentionally falls back to the shared sequence and can reintroduce
  broad wakeups under pressure.
- APC waits depend on the sequence fallback notifier being paired with every relevant
  notification path.
- Sequence-fallback waiters are tracked in a separate 1024-entry PID/TID owner table
  with a shared bitmap and sticky word summary. The wineserver notifier checks the published bitmap without probing each owner; fallback-table allocation pressure triggers dead-owner reclamation;
  registration and release use the same crash-recoverable owner/reaper protocol as the
  primary keyed registry. Stale crash entries may temporarily keep broad sequence
  notifications enabled until a fallback-table sweep reclaims them. This adds 8,320 bytes to the shared registry. Sticky word summaries reduce notifier scans
to bitmap words that have actually been used; stale summary bits only cause harmless extra
bitmap reads.
- If all fallback-owner slots are occupied, `fallback_overflow` is set permanently for
  that wineserver lifetime and notifications keep using broad sequence wakeups. This is a
  deliberate safe degradation: no waiter is missed, but selective-wake performance is
  reduced until the wineserver restarts.
- PID/TID reuse remains a limitation for both primary and fallback owner tables.
- Abnormal wineserver termination can leave the companion shared-memory name behind.
  Startup removes the stale name and creates a new object, but surviving ntdll mappings still
  refer to the old inode. Client teardown/reconnect behavior across this scenario has not
  been established on Android; it remains a runtime lifecycle risk.
- Host-side harnesses cannot reproduce all Android process-shared futex, Bionic, scheduler,
  wineserver shutdown, or device memory-pressure behavior.
- CI run 83 passed the original source-integration gate; CI run 87 additionally passed the NDK r27d Bionic syntax-only checks.
- CI run 94 passed the initial crash-recoverable fallback-owner implementation and its host/NDK tests.
- CI run 99 passed the follow-up notifier-side recovery, including both wineserver and ntdll fallback notification wiring, the pinned Wine 11.19 transformations, host tests, and NDK r27d syntax checks.
- CI run 104 passed the syscall-free fallback notifier hot path, deferred dead-owner recovery tests, host registry and wait-all tests, Android NDK r27d Bionic syntax checks, pinned Wine 11.19 transformations, and source-integration harness.
- CI run 109 passed the syscall-free fallback notifier, sticky sparse bitmap-word summaries with sequentially consistent publication ordering, sparse-word regression tests, host registry/wait-all tests, Android NDK r27d syntax checks, pinned Wine 11.19 transformations, and source-integration harness.
- CI run 110 passed fallback-owner crash-window recovery, fallback-table allocation-pressure reclamation, sticky bitmap summaries, host registry/wait-all tests, Android NDK r27d syntax checks, pinned Wine 11.19 transformations, and source-integration harness.
- CI run 111 passed primary waiter-table allocation-pressure recovery, fallback-owner crash-window and allocation-pressure recovery, sticky bitmap summaries, host registry/wait-all tests, Android NDK r27d syntax checks, pinned Wine 11.19 transformations, and source-integration harness.
- CI run 120 passed deterministic races where keyed and fallback notification arrives after the bitmap bit but before the sticky summary is published; the waiter-side object recheck closes both windows. The run also passed host registry/wait-all tests, Android NDK r27d syntax checks, pinned Wine 11.19 transformations, and source-integration harness.
- CI run 123 additionally passed the real sequence-fallback helper race scenarios described above: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51052749092.
- CI run 128 passed concurrent primary/fallback reaper tests (100 fallback-sweeper rounds), registry and sequence tests, NDK r27d Bionic syntax checks, pinned Wine transformations, and integration checks including shared-memory initialization/cleanup ordering: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51057356208.
- CI run 129 passed the strengthened shared-memory lifecycle integration assertions: server mapping initialization precedes `atexit` registration, and cleanup order is unmap, close, unlink. Registry/sequence tests, NDK r27d syntax, and pinned Wine transformations also passed: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51060961601.
- CI run #135 passed after correcting the integration assertion to accept both `obj.shm_idx` and `obj->shm_idx` expressions for stable-key object wakeups. Selective waiter registration/wake tests, shared-sequence baseline tests, Android NDK r27d Bionic syntax checks, pinned Wine 11.19 patch application, and the complete source-integration validation all passed: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51067218835.
- CI run #141 passed the notifier-snapshot versus waiter-slot-reuse regression: the stale notifier cannot wake a newly registered waiter with a different object key after the old slot is released and reused. The run also passed selective registry tests, shared-sequence baseline tests, Android NDK r27d Bionic syntax checks, pinned Wine 11.19 patch application, and complete source-integration validation: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51068444522.
- CI run #142 passed the strengthened notifier-snapshot/slot-reuse regression. The old and new object keys deliberately hash to the same bucket, so the stale bitmap snapshot still contains the reused slot bit; exact-key validation correctly rejects the new waiter. Selective registry tests, shared-sequence baseline tests, Android NDK r27d Bionic syntax checks, pinned Wine 11.19 patch application, and complete source-integration validation all passed: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51088660726.
- These checks do not replace a complete Android ARM64 Wine build or on-device runtime validation.

## Repository boundaries and cross-repository changes

Work on this task must remain inside the current repository,
`DeadFallen/DroidDeck-Proton-winlator`. Do not inspect, edit, configure, trigger
workflows in, or otherwise start work in neighboring repositories merely because they
are related, are dependencies, or are convenient reference points. A cross-repository
change requires a concrete technical reason established from evidence in the current
repository.

If an issue appears to require a change outside this repository, use this sequence:

1. **Establish necessity.** Identify the specific failure, missing interface, incompatible
   contract, or other technical blocker. Record evidence from the current repository
   (source locations, test results, CI output, runtime logs, or reproducible behavior).
   A suspicion, convenience, or speculative optimization is not sufficient.
2. **Describe the dependency.** Explain exactly how the current Proton/Winlator work
   depends on the external repository or component, and why the issue cannot reasonably
   be solved within this repository.
3. **Prepare the target-repository record.** Before changing code or configuration there,
   document the proposed task in the documentation of the repository that would need
   changes. That record must include:
   - technical evidence establishing why the change is necessary;
   - the dependency relationship to this repository and the active task;
   - the expected scope and files/components likely to change;
   - expected effect and possible regressions or other risks;
   - concrete acceptance and verification criteria.
4. **Stop for separate approval.** Present the evidence and proposed target-repository
   documentation to the user. Do not begin implementation, modify workflows, create
   commits, or open/update pull requests in that repository until the user separately
   approves that work.
5. **Keep the work separate.** Once approved, perform the external-repository task as a
   separately scoped activity. Do not treat approval to continue work here as blanket
   permission to modify other repositories.

This boundary applies equally to source code, submodules, build scripts, CI/CD workflows,
release configuration, documentation, and pull requests. Reading or modifying a
neighboring repository is not an automatic part of investigating this repository.
Any exception must be justified by the documented technical dependency and the user's
separate approval.


## Session handoff and continuation checkpoint (2026-12-22)

This section is the operational handoff for continuing the work after a chat/session
boundary. It supersedes older "latest CI" references above where they conflict.

### Active repository state

- Work only in `DeadFallen/DroidDeck-Proton-winlator`.
- Active implementation branch: `fsync-registry-owner-recovery`.
- PR #2: [Make Android FSYNC waiter slot recovery crash-consistent](https://github.com/DeadFallen/DroidDeck-Proton-winlator/pull/2),
  Draft, open, unmerged. Latest code/test head validated by CI #161:
  `94351235b7e4d9f09cb2ee94865307cc7ba2cf7d`.
- PR #1: [Add concurrent FSYNC waiter registry stress tests](https://github.com/DeadFallen/DroidDeck-Proton-winlator/pull/1),
  open and unmerged. Do not merge either PR without explicit user approval.
- Do not trigger a Proton runtime build, WCP packaging, APK build, or install an
  intermediate artifact without separate explicit approval. The user has no interest
  in consuming intermediate builds as a substitute for source validation.
- Do not modify FEX. No proven defect at the Wine FSYNC ↔ ARM64EC/FEX boundary has
  been established.
- Do not inspect or modify neighboring repositories. If evidence proves a cross-repo
  change necessary, first document the technical dependency, evidence, scope, expected
  effect, risks and acceptance criteria in that target repository, then stop for
  separate user approval.

### Current implementation facts to preserve

- The selective registry is experimental and not yet validated as a complete Android
  runtime feature.
- Primary registry: 1024 slots and 1024 hash buckets; exact object keys are checked
  before wake acceptance. Bucket collisions cannot alone produce a successful wake.
- Fallback registry: separate 1024 PID/TID owner slots, bitmap and sticky sparse-word
  summary. Fallback overflow is sticky for the wineserver lifetime and safely degrades
  to broad sequence wakeups.
- Both registries use owner-first publication and a recoverable RELEASING/reaper
  protocol. Do not casually alter shared structure layout; current
  `WINE_FSYNC_WAITV_VERSION` is 3. Bump ABI version if and only if the shared layout
  actually changes, and update all mapping/validation tests.
- Notifier hot paths deliberately avoid per-waiter `tgkill()` liveness syscalls.
  Preserve this property unless measurements and correctness analysis justify a
  change; performance and stability are co-equal requirements.
- Sticky bitmap-word summaries are monotonic. A stale summary bit may cause harmless
  extra reads; it must never be treated as proof that a live waiter exists.
- Wait-any registration publishes keys/count and bucket membership before object-state
  recheck. Waiter rechecks after wake and before sleeping again.
- Sequence fallback has deterministic tests for all three lost-wake windows around
  sequence sampling, state recheck and futex sleep.
- Wait-all rollback wakes restored mutex/semaphore/auto-reset-event resources, tracks
  only mutexes acquired by the current attempt, preserves recursive ownership and the
  abandoned-mutex sentinel, and checks a pending APC before consuming resources.
- Object keys are FSYNC shared-memory indices. Their lifetime was audited against
  pinned Wine 11.19 references: acquisition happens before waiting and release occurs
  after the wait returns.
- Notifier snapshot versus slot reuse is tested with old/new keys 777 and 1801 that
  intentionally hash to the same bucket. A stale snapshot must reject the new waiter
  by exact-key comparison.

### Latest confirmed validation

- CI #161 passed: [run 51281269082](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51281269082). It validates registry/sequence tests, peer-death and eventfd probes, arbitration model, Bionic syntax, pinned Wine patch application, and complete source integration. The poll probe's pre-poll flag is not a deterministic kernel-entry barrier.
- CI #160 passed: [run 51265647181](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51265647181). It validates the eventfd cancellation/socket-preservation probe, strengthened arbitration model, Bionic syntax, pinned Wine patch application, and complete source integration.
- CI #155 passed: [run 51141658690](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51141658690). It validates the exit-arbitration model, Bionic syntax checks, pinned Wine patch application, and source integration.
- CI #148 passed: [run 51097590173](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51097590173). It adds and validates the saturated fallback-table regression: registration exhaustion sets sticky overflow and the extracted Wine helper still receives a broad sequence wake.
- CI #147 passed: [run 51096449680](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51096449680).
  It includes selective registry and shared-sequence tests, Android NDK r27d Bionic
  syntax checks, both pinned Wine 11.19 transformations, and complete source-integration
  validation. Its integration harness includes fallback timeout and EINTR cleanup.
- CI #145 separately passed the fallback timeout regression:
  [run 51095326264](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51095326264).
- CI #142 remains the evidence for the strengthened same-bucket stale-notifier/slot-reuse
  regression: [run 51088660726](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51088660726).
- CI #160 is the latest confirmed complete source-level validation:
  [run 51265647181](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51265647181).
  It includes host registry/sequence tests, peer-death POLLHUP, eventfd cancellation and
  socket-preservation checks, the local-exit/server-death arbitration model, Android NDK r27d
  Bionic syntax checks, pinned Wine 11.19 patch application, and complete source integration.
  The eventfd probe does not prove the poll thread was already blocked; the arbitration test
  remains a model. This run does not establish full Wine compilation/linking, Android device
  runtime correctness, abnormal wineserver-death recovery, or performance versus ESYNC.
- Earlier successful runs remain useful historical evidence, especially #120 (bitmap
  publication races), #123 (actual extracted sequence-fallback helper lost-wake races),
  #126 (object-key reference lifetime), #128 (concurrent reapers), and #129
  (shared-memory normal-exit lifecycle ordering).
- Do not describe NDK syntax-only checks as a full Android build.

### Open technical questions: ordered continuation plan

1. **Thread exit and stale registrations.** Trace every path by which a waiter thread
   can terminate while registered: normal return, timeout, EINTR/error, cancellation,
   process teardown, signal/exception, and abrupt thread death. Determine which paths
   execute slot release and which rely on liveness sweeps. Check whether notifier-visible
   state can be stranded, and whether reclamation is bounded without adding syscalls to
   the notifier hot path. Add deterministic tests for any concrete uncovered window.
2. **Wineserver abnormal restart.** Continue from the known limitation: a new wineserver
   can unlink a stale name and create a new shared-memory inode, but existing ntdll
   mappings still refer to the old inode. Establish what happens to already-connected
   clients and threads blocked in process-shared futexes after wineserver SIGKILL/crash.
   Separate source-proven behavior from host simulation and Android runtime evidence.
3. **PID/TID reuse.** Reassess stale-owner identity without introducing expensive
   per-notifier probes. Do not claim a robust solution unless it distinguishes a reused
   TID from the original owner. Consider syscall cost and false-live duration explicitly.
4. **Fallback long-session degradation.** Quantify when dead fallback entries are swept,
   how stale entries affect broad sequence wakeups, and what happens after sticky
   overflow. Preserve safe wake semantics. Do not add a periodic/background sweeper
   without proving lifecycle ownership and cost.
5. **Memory ordering and shared ABI.** Recheck publication/consumption pairs for owner,
   count, keys, bitmap, sticky summaries, futex generation and release/reaper transitions.
   Any proposed ordering relaxation requires a deterministic race test and a written
   argument. Avoid layout changes unless needed.
6. **Performance cost model.** Review allocations, notifier bitmap scans, CAS contention,
   futex wake count, fallback scans and recovery sweeps. Do not claim faster than ESYNC
   without matched device A/B measurements. Performance changes must not weaken stability.
7. **Only after source-level gates:** request approval for a full Android runtime build
   and controlled device test. Capture runtime logs and test both short and long sessions;
   then run matched FSYNC/ESYNC comparisons. No such build is authorized by this handoff.

### Working rules for the next session

- Start by reading this handoff and checking the current branch head, PR #2 head, and
  latest workflow results in this repository only.
- Inspect the actual current source before editing; do not assume the previous chat's
  last viewed contents are still current.
- Make one logically bounded change at a time. Add a regression test before or alongside
  a fix, run the focused test, then the complete existing FSYNC validation workflow.
- Record exact CI run IDs/URLs and clearly label failures as production failures,
  test-harness failures, infrastructure failures, or superseded runs.
- Update this document and PR #2 description when a meaningful technical milestone
  changes. Keep the validation table and "latest confirmed" pointers synchronized.
- Runtime logs are required for runtime diagnosis. A successful capability probe or
  backend startup line is not proof of wait correctness.
- Never turn an isolated game's launch failure into a broad FSYNC diagnosis without
  evidence. Previous logs showed FSYNC startup, but one title failed both with and
  without FSYNC; that does not establish an FSYNC regression.


### Follow-up audit update (2026-12-22, after CI #143)

- CI #143 passed the new EINTR cleanup assertions: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51092195094.
  The test waits for the child's keyed slot publication before delivering SIGUSR1,
  verifies EINTR reaches the caller, and checks all primary used bits and bucket
  membership words are cleared after the error return.
- The timeout regression now also checks complete primary-registry cleanup after
  ETIMEDOUT: all primary used words and all bucket membership words must be zero.
  This is test-only coverage; no production wait behavior or shared ABI layout changed.
- CI #144 is running for the timeout cleanup assertions:
  https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51093564918.
  At the latest check, host registry and sequence tests and NDK r27d Bionic syntax
  checks passed; pinned Wine patch application and integration validation were still
  in progress. Do not mark #144 passed until GitHub reports a completed success.
- Current branch head at this checkpoint:
  `08af81d30e50d4be5b8388ebd71c91facf616473`.
- Thread-exit audit so far: normal return, timeout and EINTR in the primary keyed
  wait helper all execute `wine_fsync_waitv_release()`; abrupt process/thread death
  skips normal release and relies on allocation-pressure or explicit dead-owner sweeps.
  Existing SIGKILL dead-slot test covers primary owner reclamation. Fallback sequence
  wait cleanup is performed after the sequence helper returns, but the integration
  harness currently asserts successful APC fallback unregister only. A dedicated
  fallback timeout/EINTR unregister test remains a useful next test.


### Follow-up audit update (2026-12-22, after CI #145 and #147)

- CI #145 passed the extracted Wine sequence-fallback timeout regression. The test registers a two-entry unkeyed wait vector, waits for the absolute monotonic deadline to expire, verifies `ETIMEDOUT`, and confirms the fallback owner slot is unregistered after return: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51095326264.
- Added the matching fallback `EINTR` regression. It waits until the fallback waiter is registered, delivers `SIGUSR1` to the worker, verifies the extracted Wine helper returns `EINTR`, and confirms the fallback slot is cleared. Worker result publication uses release/acquire atomics so the test does not rely on an unsynchronized cross-thread read.
- CI #147 passed the complete source-level workflow for that change: primary selective waiter registry tests, shared-sequence baseline tests, Android NDK r27d Bionic syntax checks, both transformations against the pinned Wine 11.19 commit, and the complete source-integration harness: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51096449680.
- These are test-only additions. No production wait logic, shared-memory layout, or ABI version changed. No runtime build, WCP packaging, APK build, or installation was performed.
- The latest confirmed source-level validation is now CI #147. It still does not establish full Android ARM64 Wine compilation/linking, Android device runtime correctness, recovery of already-connected clients after abnormal wineserver death, or performance versus ESYNC.
- Thread-exit coverage now includes primary keyed cleanup on normal return, timeout and `EINTR`, plus fallback cleanup on APC success, timeout and `EINTR`. Abrupt owner death still relies on deferred dead-owner sweeps; bounded recovery under long-session pressure and PID/TID reuse remain open audit items.


### Fallback saturation regression (CI #148)

- The integration harness fills all 1024 fallback owner slots, publishes the corresponding bitmap and sticky summary, then starts the extracted Wine sequence-fallback waiter. Its registration must fail closed into broad sequence mode and set sticky `fallback_overflow`.
- The test changes the waited object state, invokes the real notifier path, and verifies the waiter returns successfully. It also verifies fallback-active remains set after the waiter exits, preserving broad notifications for any other untracked waiters after saturation.
- CI #148 passed the host tests, Android Bionic syntax checks, pinned Wine 11.19 patch application, and complete source-integration harness. This is source-level validation, not device runtime or performance evidence.


### CI #149: isolated sticky-overflow proof (2026-12-22)

- CI run #149 passed: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51098344562 (head commit `8f8f2111612b6e9fe7b4623c68772660f4a747ba`). The workflow completed successfully; its selective waiter registration/wake job passed.
- Strengthened the saturated fallback-table integration regression. After setting sticky overflow, the test now clears every synthetic fallback owner entry and every `fallback_used` bitmap word before asserting that `wine_fsync_waitv_fallback_active()` remains true. This isolates `fallback_overflow` as the sole reason broad sequence notifications remain enabled, rather than accidentally relying on still-published synthetic waiters.
- The extracted sequence-fallback waiter is then notified through the broad fallback path and completes successfully. The test confirms overflow remains sticky after waiter completion.
- This is test-only. No production wait logic or shared registry ABI changed. CI #149 includes the complete configured source-level workflow, but does not establish full Android Wine compilation/linking, device runtime behavior, abnormal wineserver crash recovery for existing clients, or FSYNC-vs-ESYNC performance.
- The next source audit remains focused on allocator/reaper scan cost and lifecycle behavior. Do not optimize the linear scans speculatively; retain the syscall-free notifier hot path and correctness-first fallback behavior.


- CI run #151 passed the production fast-path change for sticky fallback overflow: `wine_fsync_waitv_fallback_register()` now checks the sticky overflow flag before obtaining PID/TID or scanning/claiming fallback slots. Once overflow is set, new unkeyed waits immediately use the broad sequence fallback; this avoids repeated 1024-slot allocation scans and dead-owner `tgkill` probes in a state where selective fallback registration cannot improve notification coverage. A deterministic test fills the fallback table, sets overflow, then attempts another registration with a hook that would terminate the worker if a reclamation sweep were reached; it verifies immediate fallback, continued broad-notification activation, and no mutation of existing owner entries. CI #151 passed host registry/sequence tests, Android NDK r27d Bionic syntax checks, pinned Wine 11.19 patch application, and complete source-integration validation: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51099013903.
- The change is limited to the fallback registration fast path and a regression test. Shared registry layout/version remain unchanged (`WINE_FSYNC_WAITV_VERSION=3`). It does not eliminate the race where a registration that read overflow=0 just before another thread sets it may still complete; that is safe because broad sequence notifications are active once overflow is published.
- Primary-table reclamation remains allocation-pressure-only and scans owner fields across all 1024 slots because owner-first publication intentionally permits a claimed owner before the used bitmap is published. Do not replace this with a used-bitmap-only sweep: that would miss a thread dying in the owner-claimed/pre-publication window. Further optimization requires a separate correctness-preserving design and measured pressure evidence.

- Residual conservative-capacity race identified during source audit: while fallback registration performs its post-sweep full-table check, a concurrent waiter may release a slot after the scan has already examined that index. The registration can then set sticky overflow even though a slot became free during the scan. This cannot cause a missed wake: broad sequence notifications are enabled before the registering thread proceeds. It can cause unnecessary lifetime-long broad wakeups until wineserver restart. Do not clear overflow opportunistically: callers that observed overflow may already be waiting without owner-table registration, so disabling broad notifications would be unsafe. Eliminating this false-positive transition would require coordinated registration/release state, not an unsynchronized flag reset.


## Peer-death detection audit (2026-12-22, CI #152)

The pinned Wine 11.19 client uses `fd_socket` as an AF_UNIX `SOCK_STREAM`
connection for `SCM_RIGHTS` descriptor transfer. `wine_server_send_fd()` writes
with `sendmsg()`; `wine_server_receive_fd()` reads with `recvmsg()` and treats
EOF/EPIPE as a reason to terminate the calling Wine thread. That receive path does
not help a thread already sleeping directly in a process-shared FSYNC futex.

A host regression probe was added at
`tests/test-android-fsync-peer-death-poll.c`. It queues an `SCM_RIGHTS` message,
terminates the peer process, then calls `poll()` with `events=0` on the surviving
endpoint. CI #152 passed this probe, all existing registry and sequence tests,
Android NDK r27d Bionic syntax checks for the new probe and existing FSYNC test
translation units, both pinned Wine 11.19 source transformations, and the complete
source-integration harness:
https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51130527109.
The probe establishes host-kernel `POLLHUP` visibility even while ancillary data
is queued and without requesting or consuming `POLLIN`. It is not an Android
device-runtime result and does not prove a monitor implementation correct.

The lifecycle audit also found that the existing `process_exiting` global is not a
general process-exit arbitration mechanism. In the pinned source it is set in the
self-termination path of `NtTerminateProcess()` only for a null handle; normal
`process_exit_wrapper()` closes `fd_socket` and calls `exit()`, while
`abort_process()` calls `_exit()` and bypasses atexit handlers. If a poll monitor
is introduced, it needs a dedicated atomic lifecycle state published before the
local socket close, and its process-termination path must be arbitrated against
normal Wine exit paths. Treating `process_exiting` as that state would be unsafe.

A separate model test was added at
`tests/test-android-fsync-exit-arbitration.c`. It models two competing claims on
an initially ACTIVE lifecycle: normal local exit and remote wineserver death. Each
uses an atomic compare-exchange from ACTIVE to its terminal state. The test checks
both ordered cases and 1,000 concurrent races, requiring exactly one winner. CI
runs it on the host and performs an Android NDK r27d Bionic syntax-only check.

This is deliberately a state-machine model, not production Wine code. It establishes
the basic arbitration invariant for a two-way race, but does not yet cover the full
Wine termination graph, monitor cancellation/join, signal delivery, or process-wide
exit semantics. In particular, a production implementation must route every relevant
process-wide exit path through the same arbitration policy; adding a monitor that
only races `process_exit_wrapper()` would leave `abort_process()` and other exit
paths able to bypass it.

The current evidence supports continuing the monitor design audit, not landing a
production monitor yet. Remaining gates are: verify Bionic/Android 16 poll behavior
on the target kernel, settle a race-safe process-exit arbitration design, quantify
the native-thread/stack cost per Wine process, and add deterministic tests for
normal local shutdown versus remote peer death. No Proton runtime build, WCP,
APK, or device install was performed.


## Exit-arbitration model validation (CI #155, 2026-12-22)

- CI #155 passed on head `81ae4cc2a0a017dabfd621939944dd21dad38e7d`: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51141658690.
- The run completed the selective waiter registry tests, shared-sequence baseline tests, wineserver peer-death poll probe, and local-exit/server-death arbitration model.
- Android NDK r27d installation and Bionic syntax checks completed successfully for the registry header, owner-recovery, wait-all rollback, peer-death poll, and exit-arbitration test translation units.
- The pinned Wine 11.19 transformations applied cleanly and the full source-integration harness passed.
- This validates the current source/test workflow only. It does not validate a production monitor, full Wine runtime compilation/linking, Android device behavior, wineserver crash recovery for already-connected clients, or performance.
- No Proton runtime build, WCP packaging, APK build, or device installation was performed.
- The two-way arbitration test remains a model. The next work is still a source-level audit of every process-wide termination path and a cancellation design for any future monitor; no production monitor should be added until those lifecycle interactions are proven.


## Local monitor cancellation and process-exit graph audit (CI #156, 2026-12-23)

- Extended `tests/test-android-fsync-peer-death-poll.c` with a second host case: one thread blocks in `poll(events=0)` while another calls `shutdown(SHUT_RDWR)` on the same AF_UNIX stream endpoint. The test requires the blocked poll to return with `POLLHUP`. The peer-death case with queued `SCM_RIGHTS` remains intact.
- CI run #156 passed both host poll cases, the existing registry/sequence and arbitration tests, Android NDK r27d Bionic syntax checks, pinned Wine 11.19 patch application, and complete source-integration validation: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51257736246.
- The pinned Wine source audit confirms the principal Wine-thread process-exit funnels: `abort_thread()` reaches `abort_process()` when the Wine thread count reaches zero; `exit_thread()` reaches `exit_process()`, which calls `process_exit_wrapper()`; and self-termination through `NtTerminateProcess()` selects `abort_process()` or `exit_process()` depending on `process_exiting`.
- `abort_process()` uses `_exit()` and bypasses atexit handlers. `process_exit_wrapper()` closes `fd_socket` before calling `exit()`. The broader runtime also contains direct libc `exit()` error paths, so a monitor design cannot rely only on modifying `process_exit_wrapper()`. A registered atexit hook could arbitrate ordinary `exit()` paths, but this remains a design proposal and must be checked against exact Bionic ordering and all post-startup termination paths.
- A candidate local-shutdown sequence is: atomically claim LOCAL_EXIT, call `shutdown(fd_socket, SHUT_RDWR)` to wake the poll monitor, then close the socket. The monitor may claim SERVER_DEAD only from ACTIVE. If the monitor wins, its termination path must not be re-entered through the local `abort_process()` path. The current two-state host model does not yet test these complete Wine paths.
- The local-shutdown probe establishes host-kernel behavior only. Bionic syntax checks do not execute the probe on Android. No production monitor or Wine source patch was added; no Proton runtime build, WCP, APK, or device install was performed.
- Remaining blockers before a production monitor: enumerate/validate every process-wide `_exit` and direct-exit path after monitor startup; prove the atomic arbitration and atexit ordering on Bionic; define monitor startup failure behavior while FSYNC is active; handle `POLLERR`/unexpected poll failures without spinning or misclassifying peer death; and quantify the native-thread stack/resource cost. Do not implement the monitor until these are resolved.


### Android Bionic exit-handler ordering (read-only source audit, 2026-12-23)

The Android 16 AOSP Bionic source was checked read-only at `aosp-mirror/platform_bionic`, ref `android16-release`:

- `libc/bionic/exit.cpp`: `exit(status)` takes the recursive exit mutex, runs `__cxa_thread_finalize()`, then `__cxa_finalize(nullptr)`, and finally calls `_exit(status)`.
- `libc/bionic/atexit.cpp`: `__cxa_finalize(nullptr)` walks registered handlers in reverse registration order (LIFO), releases its internal lock around each callback, and flushes stdio after callbacks.
- Therefore an atexit-registered monitor-cancellation callback would run before handlers registered earlier, including the existing EAC PID cleanup handler if monitor registration occurs later. It would still run only after C++ thread finalizers have started, so it is not an immediate marker at the instant an arbitrary caller enters `exit()`.
- `pthread_create()` in the same Bionic source allocates the requested stack mapping, blocks the new thread on a startup handshake, and returns an error if thread initialization fails after clone by replacing the start routine with a no-op before releasing the handshake. A monitor must treat any nonzero return as startup failure and must not assume its callback is running.
- The Bionic public header sets `PTHREAD_STACK_MIN` to 16 KiB for LP64. A poll-only monitor could request a larger bounded stack (for example 64 KiB) rather than accepting the default stack reservation, but this needs a target-device resource check.

These findings make an atexit hook plausible for ordinary libc `exit()`, but do not by themselves establish complete local-exit arbitration. The production design still needs explicit early state publication in Wine's `process_exit_wrapper()` and `abort_process()`, plus a documented policy for direct `exit()` calls and unexpected poll errors. No Bionic or Wine upstream files were modified.

### FSYNC monitor fail-closed policy model (2026-12-24)

Added `android-fsync-monitor-startup.h` and
`tests/test-android-fsync-monitor-startup.c` to model startup and cancellation
failures without changing Wine runtime code:

- FSYNC activation is permitted only after eventfd creation, pthread creation, and
  worker-entry acknowledgement all succeed.
- eventfd creation failure disables FSYNC before monitor-dependent waits are exposed.
- pthread creation failure disables FSYNC and permits closing the eventfd after the
  failed Bionic creation path has returned.
- A created worker without readiness acknowledgement is treated as fail-stop; do not
  close descriptors or expose FSYNC while its lifetime is uncertain.
- eventfd write `EINTR` is retryable; `EAGAIN` means cancellation is already pending;
  other errors leave cancellation unproven and must not be followed by an unbounded join. Only a full 8-byte eventfd write counts as success; a short write is a protocol failure.

This is a pure host policy model, not an implementation. The workflow now includes host
execution and Android NDK r27d Bionic syntax coverage for the new test. CI #174 passed the host policy test, Android NDK r27d Bionic syntax check, all existing registry/sequence and lifecycle tests, pinned Wine patch application, and complete source-integration checks: https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51514041340. This remains source/host validation only. The exit-path inventory remains
incomplete; see [the monitor design gate](ANDROID-FSYNC-MONITOR-DESIGN.md). No
production monitor, Wine runtime patch, Proton build, WCP/APK, or device test was made.


### Exit-path timing audit update (2026-12-26)

Expanded `docs/ANDROID-FSYNC-MONITOR-DESIGN.md` with an evidence matrix for
`RtlExitUserProcess`, self-target `NtTerminateProcess`, `abort_process`,
`process_exit_wrapper`, direct libc exits, fatal signals, thread exits, DLL detach,
and wineserver last-user-thread teardown.

Important finding: the existing `process_exiting` assignment shown by the repository's
Wine hotfix artifact occurs after `NtTerminateProcess(NULL, status)` has already
terminated other threads. It is not an adequate early LOCAL_EXIT notification for the
monitor. Candidate local-exit claims must happen before socket teardown/server self-exit
requests and before loader/PEB lock acquisition; remote-process termination and ordinary
thread exit must not claim process-wide exit.

This is still a partial inventory. The current repository does not contain the pinned
Wine source tree, and patch artifacts do not prove complete call-site coverage. No
production monitor, Wine runtime patch, Proton build, WCP/APK, or device test was made.


### Process-wide peer-death termination candidate (2026-12-26)

Documented a candidate for the monitor's SERVER_DEAD winner: direct Bionic
`_exit()` from the native monitor thread. Prior pinned-source inspection found Wine's
`abort_process()` already ends in `_exit(get_unix_exit_code(status))`; Android 16
Bionic source maps LP64 `_exit()` to process-wide `exit_group`. This would terminate
all threads blocked on the dead server's old shared-memory futexes without acquiring
Wine locks or relying on atexit.

Not implemented. Exit-status semantics, direct `_exit()` versus Wine
`abort_process()`, monitor-thread context, and cancellation-write failure behavior
remain open. This candidate applies only after the monitor wins the confirmed
SERVER_DEAD arbitration; it must not be used for ambiguous poll errors or local exit.
See the monitor design gate for constraints.
