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

Latest complete source-level validation: [CI run 123](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51052749092) passed registry tests, shared-sequence baseline tests, Android NDK r27d Bionic syntax checks, both pinned-source transformations, and all integration checks. The integration harness now executes the actual extracted Wine sequence-fallback helper and deterministically covers notification after fallback registration but before sequence snapshot, after snapshot but before object-state recheck, and after the recheck but before `FUTEX_WAIT_BITSET`. The last case verifies that the stale expected sequence prevents sleeping after the notifier has already run. Test hooks compile to no-ops in production. This remains source/host validation only.

The CI workflow is
[`.github/workflows/test-android-fsync-wait-registry.yml`](../.github/workflows/test-android-fsync-wait-registry.yml).
It runs registry/state-recovery tests, the shared-sequence baseline, applies both
transformations to the pinned Wine source, then runs source-integration checks including
an extracted helper compile/runtime harness.

## Validation status and evidence

Keep these validation levels separate:

| Level | What it establishes | Current status |
|---|---|---|
| Registry unit/stress tests | Slot allocation, wake matching, primary/fallback recovery, concurrent reapers, sparse summaries, and deterministic notifier races | CI run 128 passed |
| Wait-all rollback tests | Regression model and source wiring for rollback wakes | CI has passed these on recent runs |
| Patch application | Both transformations match and modify the pinned Wine source | CI run 129 passed |
| Full integration checks | Client/server wiring, notifier paths, extracted helper harness, and shared-memory initialization/cleanup ordering | CI run 129 passed all integration checks |
| Android Bionic syntax check | FSYNC test translation units parsed by NDK r27d for `aarch64-linux-android35`, with warnings treated as errors | CI run 129 passed; syntax-only, no link |
| Full Android ARM64 Wine compile | Complete Wine/ntdll/wineserver compilation, ABI and link behavior in the target build | Not yet established |
| Winlator device runtime | Correctness under real wineserver/ntdll processes and real wait workloads | Not yet validated for this registry revision |
| Performance vs ESYNC | Repeatable A/B measurements on the same device and workload | Not measured; no speed claim is made |

A previous device log from a different FSYNC revision reported
`droiddeck-fsync: enabled (WINEFSYNC=1, FUTEX_WAIT_BITSET probe passed)` and
`fsync: up and running.`. Those lines prove capability probing and backend startup only;
they do not validate this selective registry revision, correctness under load, or
performance.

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
