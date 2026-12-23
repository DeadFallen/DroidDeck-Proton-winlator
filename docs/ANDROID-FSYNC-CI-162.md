# Android FSYNC CI #162

- Repository: `DeadFallen/DroidDeck-Proton-winlator`
- Branch: `fsync-registry-owner-recovery`
- Commit: `4034cae20715f13639b03ea87b45bb0153b03bf2`
- Workflow run: [CI #162](https://github.com/DeadFallen/DroidDeck-Proton-winlator/actions/runs/51281702892)
- Result: **success**; all 10 workflow steps completed successfully.

## What changed

The eventfd cancellation probe in `tests/test-android-fsync-peer-death-poll.c` now writes the cancellation signal before creating the poll worker. The worker then observes the already-pending eventfd readiness.

This makes the tested ordering deterministic: cancellation is signaled before the worker begins polling. It verifies the level-triggered readiness is persistent and is not lost when the signal precedes entry into `poll()`.

## What this proves

The run passed:

- selective waiter registry tests;
- shared-sequence baseline tests;
- wineserver peer-death poll probe;
- local-exit versus server-death arbitration model;
- Android NDK r27d Bionic syntax checks;
- both pinned Wine 11.19 source transformations;
- complete source-integration validation.

## What this does not prove

- It does not prove that a thread already blocked inside `poll()` is awakened by eventfd.
- It does not validate a production lifecycle monitor.
- It does not establish full Android ARM64 Wine compilation/linking, Redmi 14C runtime behavior, abnormal wineserver-death recovery, or performance versus ESYNC.

No production monitor or upstream Wine/Bionic/FEX changes were made. No full Wine/Proton runtime build, WCP packaging, APK build, or device installation was performed.

PR #2 remains Draft and unmerged.
