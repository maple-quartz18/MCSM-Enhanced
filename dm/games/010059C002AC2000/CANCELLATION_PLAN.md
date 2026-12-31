# MCSM task cancellation research plan

The independent goal is to characterize what happens when an outstanding texture read is interrupted in the verified Season One build `c030115577de4703e8bdcf85eccf440f`. Determine whether the guest lets the task finish, suppresses its callback, or records a cancelled result. Follow the same request through job completion, callback ownership, buffer release and the next texture initialization. Use the Episode 1 BC1 route with an isolated copy of the save.

## Task status

| Stage | Status | Verified result or remaining work |
| --- | --- | --- |
| 1. Establish controls | Complete | Tracked both textures across ordinary load and same-process menu reload. Verified 20 Metal mip readbacks and the game allocator's release return. |
| 2. Return to Main Menu | Normal validation passed | All 14 tracked parents signaled before the final confirmation in the direct-continue replay. The confirmation-dialog gate showed that worker completion precedes access to confirmation. |
| 3. Correlate results and ownership | Normal validation passed | Mapped the child, parent, transfer retain, NVN handoff and upload staging. Direct GPU on and off each passed all five chicken mip comparisons on both menu generations. Both runs continued Episode 1 again. |
| 4. Encode regression coverage | Normal-return regression passed | `return-check` passed on the recorded replay and distinguishes overlaps, nonzero results and incomplete evidence. Existing Metal tests cover host identity, fallback and cache retirement. |
| Episode 5 interaction controls | Normal validation passed | Two Look interactions and one visible scene change produced zero new scoped submissions or signals. First uploads stayed at 518 and the trace reported no drops. |
| Active cancellation | Unobserved in tested routes | The normal-return validation is complete. A cancellation-specific test requires an accepted return that overlaps a tracked in-flight request. |

## Baseline and pitfalls

- Virtual controller input through `DM_CTL` is the test input path. OS keyboard event injection previously failed. Use a fresh control file and confirm the game accepted each action.
- Fixed A-to-B delays of 0.35, 0.65 and 1.00 seconds did not establish a cancellation. The signal probe saturated before the action, and the submit and result probes saturated mid-route. Archive deactivation alone does not identify an interrupted job.
- The 32-slot probe table omitted a destructor probe. Check installed signatures and capacity before each run, even with the later 40-slot table. Reserve event budget for completion and release, and arm the trace shortly before the selected request.
- The verified `_AsyncCancel(JobHandleBase const&)` conditionally locks and unlocks a mutex. The `Job*` overload returns immediately. `JobCallbacks::Cancel` waits for a non-null handle. Texture streaming cancellation removes an update-list entry and decrements its reference. Treat these as distinct observations. A forced page failure and result 2 describe an error experiment, with the subsequent trap unexplained.
- Use a request generation or a same-run submission sequence together with job handle and texture serial. Allocator addresses and shared scratch pointers are reused. A destructor entry and a completed free are different events. See the [original findings](RESOURCE_MANAGER.md#cache-replacement-and-cancellation-research).

## Experiments and exit criteria

1. **Establish the controls.** Pin the host build and save copy. Run ordinary successful load and load → main menu → reload. Record the selected painting or chicken texture's submission, child and parent results, signal, callback, release or transfer, and live mip readback. Verify the trace can correlate the new texture serial on reload and reports whether any points or events were dropped.
2. **Exercise an outstanding request.** Use a bounded, request-scoped trace window. Drive the return action through `DM_CTL` after the selected submit, then prove from the trace whether the action arrived before the task finished. If the task always finishes first, use a diagnostic-only, one-shot gate around the selected work item with a watchdog and an unconditional release. Avoid suspending while holding a scheduler lock or blocking the thread that must process the return action. Compare an ungated run and distinguish results under induced timing. Cover interruption before work starts, during work, and after the result is ready but before callback delivery where the route permits.
3. **Correlate ownership and decide what to change.** Record whether the return action was consumed, the task's terminal result, whether the callback ran, what released each allocation, and whether old data reached NVN. Repeat each observed outcome and re-enter Episode 1 in the same process. Require a new serial, all five readbacks to match, and no stale upload or unexpected failure. Include the direct-GPU-disabled control. Treat a missed, saturated, or ambiguous run as inconclusive. If the guest drains work instead of cancelling it, record that as a verified outcome for the measured route.
4. **Turn evidence into regression coverage.** Keep compact timelines and a repeatable input route. Add host tests for any ownership difference the trace exposes. Reproduce a failing invariant before changing production scheduling or cleanup. Record unobserved scenarios separately from verified outcomes.

The deliverable is a request-level timeline and an explicit classification of which interruption behaviors were observed. An uncontested scene transition or a matching function name alone does not meet this criterion.

## Stage 1 request-scoped control

The earlier captures were deleted. The new control used the verified Season One
build, a fresh save copy and controller file, and the 64-slot host. The
`DM_MCSM_LIFECYCLE_TRACE=1` mode registers the selected chapter parent and
original destination before submitting the file child. It associates the child
at the handle-store instruction and logs only signals for those registered
identities. The serial ties each event to its texture initialization.

| Texture | Initial serial | Reload serial | Child and parent signals | Live Metal readback |
| --- | --- | --- | --- | --- |
| Order of the Stone painting | 181 | 1111 | Both results 0 on both loads | 5 matching mips per serial |
| Chicken | 594 | 1442 | Both results 0 on both loads | 5 matching mips per serial |

Child results were also read by the parent ahead of GPU decode. All four
parent callbacks returned a successful aggregate. The 20 live mip readbacks
matched freshly decoded bytes from the two local archive pages. The original
chicken destination address was reused by both requests. Their distinct
serials and child/parent addresses distinguish the two lifetimes. The scoped
signal probe counted eight events total. The broad signal cap did not fire.

For the control, use the staged host with `DM_MCSM_LIFECYCLE_TRACE=1`,
`DM_MCSM_TEXTURE_TRACE=1`, and `DM_PROBE_LIMIT=1000`. On the isolated save,
select Play and Episode 1, enter it, then use Plus → Main Menu → confirm.
Capture each serial after its Metal upload log. Compare its five `DM_CTL
texraw` levels against the local archive page. Use the lifecycle submission,
the two signals, and the callback records for the serial; match pointer
reuse only within that submission. Pair `main+0xb7c` and `main+0xb84`
on the same thread and destination if the platform heap path is observed.

An additional control with the original-cleanup return log observed four
completed cleanups, for painting serials 178 → 1105 and chicken serials
594 → 1442. Each cleanup had a non-null allocator and the original
destination from the same serial. The inspected guest container destruction
paths (`main+0x13e014` and `main+0x13e064`) call the allocator's release
slot with that destination before returning. This verifies the return from the
game allocator's release interface. The lower-level PlatformHeap call pair had
no hits for those destinations. The proof is scoped to the allocator interface
and does not identify whether it returns storage to a heap or to an arena.
Child and parent signal results were zero for all four requests in this
additional control as well. Stage 1 establishes a successful load and reload
baseline at this interface. Interruption behavior remains for Stage 2.

## Stage 2 startup route results

Five isolated-save runs selected the first `skM0_chicken` chapter request
(archive block 5362, serial 594 in each run). One run observed natural
timing. Each of the two gate positions was tested twice, once with an
additional controller-state trace. The gate checks the dedicated worker
return address, runs once per process outside the transfer mutex, and
expires after two seconds. Both gate positions follow the successful file
child. `before` pauses before parent decode. `after` pauses with the decoded
result ready but before the parent completion signal and callback.

| Measured run | Selected | File child signal | Gate start → end | B publication | Parent signal | B first Npad sample |
| --- | ---: | ---: | --- | ---: | ---: | ---: |
| Observe | 34.2682 s | 34.2685 s | — | 34.2916 s | 34.2905 s | — |
| Before decode, with Npad trace | 34.2128 s | 34.2131 s | 34.2147 s → 36.2188 s | 34.2732 s | 36.2420 s | 36.5705 s |
| After decode, with Npad trace | 34.2358 s | 34.2361 s | 34.2470 s → 36.2531 s | 34.3174 s | 36.2533 s | 36.5337 s |

Frame captures showed the loading indicator during both holds. Both Npad
samples followed the successful parent callback and the return from the
original allocator cleanup. As a positive control in the after-decode run,
A opened the Episode 5 selector. The frame just before the next B showed
`B Previous Menu`, and the following frame showed the main menu. That B
was sampled 2.7 ms after publication, over seven seconds after the target
parent had signaled. Neither scoped texture submitted again on that
selector round trip.
The natural window was 22.3 ms from selection to the parent signal. The
gates moved the B publication inside the outstanding parent window but
did not move the game's first controller sample inside it.

This rules out the initial menu preload as a route for observing a return
action while these requests are outstanding. The workload completed in all
five runs, with result 0, a callback, and an allocator cleanup return for
the selected task. No accepted return action overlapped the target. A true
guest-triggered cancellation or drain remains unclassified. A file-child
interruption and an interruption during GPU execution were also unobserved.
The remaining Stage 2 criterion needs a verified texture submitted while
the guest's return action is available after startup.

To repeat the startup experiment, use fresh save and control files, the
Stage 1 trace flags, `DM_KEYS=8:A,11:A,15:A,20:A` and
`DM_MCSM_INTERRUPT_PHASE=observe`, `before` or `after`. Append `B` to
`DM_CTL` on the selected-request marker for observe, or on the
`gate=...` begin marker for a gated run. Compare the child and parent
identities, the B publication and Npad sample, and the loading/menu frames
at the same request generation.

### Selector and Episode 1 return follow-up

A fresh isolated-save discovery run paired the texture submission and
callback entries by texture object in the same process. Opening Play
submitted eight matched requests. The longest submission-to-callback
interval was 97.1 ms. Four subsequent Left presses changed the selected
chapter without a new hit at this submission site. B at 55.5278 s was
sampled and the following capture showed the main menu. The last paired
callback had returned at 43.1983 s.

Opening the Episode 1 pause menu produced six paired requests, all
complete by 94.0367 s. Selecting Main Menu produced another two while the
confirmation dialog opened. Their callbacks ran at 101.5969 s and
101.5991 s. The confirmation A was sampled at 103.4766 s, and the next
paired submission started at 104.2509 s during the return transition.
No pair straddled the accepted confirmation.

On a second fresh save copy, a script issued B on the seventh texture
submission after Play. The target object submitted at 41.6292 s and
entered its callback at 41.6420 s. B was published at 41.7006 s and was
first sampled at 41.7701 s. Both subsequent captures still showed the
selector, so B did not return to the menu in this trial. The seventh
submission did not have a matching entry at the inspected container-parent
submission site, so no scheduler result was attributed to it.

The ordinary selector and pause routes establish real return actions and
request timing. They do not establish an accepted return during an
outstanding request. A future gate must validate the selected parent
identity and suspend a worker without gating the UI or holding the
scheduler lock. The existing chicken gate does not cover these selector or
pause requests.

### Main Menu confirmation worker hold

The isolated repeat selected Main Menu from the Episode 1 pause menu.
With `DM_MCSM_INTERRUPT_PHASE=menu`, sending `mcsm-menu-arm` before
selecting Main Menu captured the first 1 MiB texture read and its container
parent, associated by the verified synchronous submission call site. The
dedicated worker returned from the parent operation at 92.3884 s. The
diagnostic gate held it before the call that signals completion and
released it at 94.3928 s. No production scheduler policy was changed.

The two confirm presses were published at 92.4917 s and 93.4073 s.
The capture during the gate showed the pause screen with Main Menu
selected and no confirmation dialog. The first A sample came at
94.4038 s, 11.0 ms after worker release. After release the confirmation
dialog appeared. An A sampled at 110.1468 s started the main-menu loading
transition, confirmed by the loading indicator capture.

For this selected request, delaying the parent completion delayed access
to confirmation itself. This is evidence about the dialog's loading
dependency. It does not settle cancellation behavior for an independent
request already running in the departing scene.

### Direct-continue gameplay control

Two isolated runs continued the selected save without switching episodes.
Both accepted Main Menu from the pause menu and displayed the main menu.
The installed host could verify the UI route. The temporary diagnostic
host also paired 13 observed texture submissions and callbacks before
pause, six between pause and opening the confirmation, and two while the
confirmation opened. The last two observed callbacks entered at
85.1792 s and 85.1817 s. The game sampled the final A at 93.5505 s.

The broad scheduler signal probe exhausted its 12,000-event budget at
40.1537 s, before entering gameplay. The continued texture probes show
callback timing, but the final return has no usable scheduler signal
coverage. This control establishes that the game accepted the return from
a live scene. It remains inconclusive for cancellation. The next capture
requires request-scoped signal collection or arming it after scene entry.

### Scoped direct-continue replay

The replay used `DM_MCSM_INTERRUPT_PHASE=scene-observe` and armed it
after Continue with `mcsm-menu-arm`. Only container parents associated
with the verified texture read call site entered the tracking table.
Unrelated scheduler signals did not use its capacity. This mode traces
the signal entry and result field and does not delay the worker.

All 14 parents registered before final confirmation had a matching
completion signal. The last signaled at 85.2559 s. The final A was
sampled at 98.6618 s and the first subsequent tracked parent submitted at
99.9201 s, during the return transition. No table overflow was observed.
This settles the ordering for the tracked parents on this route and does
not establish what the scheduler would do if an independent request
overlapped the return.

**Recorded outcome: normal validation passed for the Main Menu return
route.** Normal completion, ownership and cleanup are covered by the
observations above. Active cancellation remains unobserved on this route.
There is no evidence here for changing production completion, callback or
release ordering.

## Stage 3 ownership map

| Allocation or reference | Owner and release boundary | What the startup trace establishes |
| --- | --- | --- |
| Compressed read destination | The guest file child owns its allocation. The parent retains the child handle in its vector until the original container destructor releases that vector. | The traced child completes with result 0 before the parent decodes. The exact lower-level deallocation of the child buffer was not observed. |
| Original decoded destination | The parent keeps the original destination and allocator. The game allocator's release slot runs during the original parent cleanup. | The same destination registered at submit is reported when the original cleanup returns. For the successful direct GPU path the callback borrows the decoded GPU bytes and the original aggregate is unchanged. |
| Decoded Metal buffer | The host transfer slot retains the buffer. The parent callback's descriptor lends its address. Parent cleanup clears the slot and drops its retain. The decoded-page cache and each matching mip offer can hold separate retains. | The traced batch verifies the payload and the callback completes. Dropping the transfer retain does not establish final Metal buffer destruction. |
| NVN write and Metal upload | A mip offer is consumed only for the matching texture, serial, level and source lock. WriteTexels drops that offer's retain when it returns. The first upload gathers into its own staging buffer. The upload feedback handler retires staging after GPU completion. | Successful mip handoffs and matching Metal readbacks establish content delivery. The separate cache-retirement harness exercises missing and stale pages and concurrent cache clear with an upload in flight. |

The transfer publish path checks both job pointer and generation before
using the original destination or publishing a Metal payload. The NVN
handoff has its own texture identity checks. Those are existing host
invariants. The Stage 2 B presses never reached the game while the target
parent was still outstanding. The verified normal cleanup therefore does
not classify a guest-triggered cancellation, a suppressed callback, or a
borrowed-output lifetime under cancellation.

### Same-process return and direct-GPU-disabled control

Both isolated-save runs entered Episode 1 and used the in-game pause menu
to return to the main menu. With `DM_MCSM_DIRECT_GPU=1` and `=0`, the
chicken had serial 594 before starting the episode and serial 1442 after
returning to the menu. All five live Metal mip readbacks matched the
independently decoded archive on each serial and path (20 comparisons).
An explicit readback request for old serial 594 returned `no host texture`
after the return in both runs.
Both processes then continued Episode 1 again, as shown by the selector
and opening scene. The five-mip comparisons apply to the main-menu
reload. Neither captured opening scene materialized a new live Metal
instance of the tracked chicken or painting.

With the direct adapter enabled, the two chicken reads had distinct parent
and child jobs and reused the original destination address. Each child and
parent signaled success. Each callback returned result 0 and each original
allocator cleanup returned for that destination. The new serial also reached
the first-upload path. Hash equality measures the resulting content.
Separate job identities and the new upload show that it was delivered to a
new texture. Reusing a valid decoded cache page is allowed.

With the adapter disabled, the general GPU page wrapper was still enabled.
The original container and NVN staging path wrote all five exact
subresources for both named textures before and after the return. The
chicken was available for live readback in both main-menu snapshots.
The painting was registered and its NVN writes matched, but neither menu
snapshot exposed its own Metal texture. The two standalone Metal BC1
readback cases passed. The auxiliary container and cache harness passed
its identity, retirement, fallback and concurrent cache-clear cases.

## Stage 4 normal-return regression

1. Start the verified build with a fresh save copy, a fresh control file,
   and `DM_MCSM_INTERRUPT_PHASE=scene-observe`. Continue the current save.
2. Send `mcsm-menu-arm` through `DM_CTL` after selecting Continue so it
   captures the first in-world requests. Enter the pause menu and choose
   Main Menu. Confirm only when the dialog is visible and record the
   timestamp of the final A Npad sample.
3. Observe the main menu after loading and keep the run's scoped events
   through at least the first subsequent tracked submission. Pass the
   visually verified confirmation timestamp to the checker.

```sh
python3 scripts/mcsm_resource_catalog.py return-check \
    --log /path/to/scene-observe.log --confirm-at 98.6618 --menu-verified
```

Use the timestamp from the current run. The example timestamp is from
the recorded normal replay. Use `--menu-verified` after observing the
main menu. The checker pairs each submission with its signal by parent
and texture and permits identity reuse after a signal. It returns success
only for a complete trace matching the normal-return baseline.
An overlap, a nonzero result, or an inconclusive capture exits nonzero.
An overlap alone cannot establish the game's cancellation outcome.

## Episode 5 interaction controls

Normal validation passed. On an isolated save, the player performed two
Look interactions and a third interaction that changed the visible scene.
All three controls recorded zero new scoped texture submissions and
completion signals. The packaged-texture first-upload counter stayed
at 518, and the tracking table reported no drops. These observations
cover the three tested interactions. Active cancellation remains
unobserved.
