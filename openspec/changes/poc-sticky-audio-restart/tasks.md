## 1. Debug-only PoC shell — `feat/sticky-restart-poc`

- [x] 1.1 Add the debug manifest permissions, exported PoC Activity, and non-exported microphone foreground Service; verify release and billing merged manifests exclude all PoC components and permissions
- [x] 1.2 Implement the Android-only PoC Activity with runtime permission and notification-channel baseline checks, protocol display, Start / always-available Stop controls, current session state, and output-directory display without changing common navigation
- [x] 1.3 Implement idempotent Start, app-generated UUID sessions, `AtomicFile` protocol / boot / deadline / byte-limit persistence, active-session-gated null-intent recreation, framework-stop-first Stop, persistence-failure handling, and shared fail-closed cleanup for every foreground / evidence / recorder / capture-limit failure stage

## 2. Audio and device evidence — `feat/sticky-restart-poc`

- [x] 2.1 Implement no-backup session storage and the synchronized per-process append-only JSON Lines event writer with protocol hash, boot count, wall time, monotonic time, PID, event stage, and critical-event sync
- [x] 2.2 Implement fixed `MIC` source and buffer policy, `AudioRecord` capture, ten-second `.wav.part` rotation and finalized `.wav` promotion, partial-chunk handling, strict PCM-byte enforcement, next-execution-opportunity deadline Stop ordering, and `TIMEBASE_BOOTTIME` frame-position anchors without a manual wake lock
- [x] 2.3 Record matching `isClientSilenced` state on API 29+ and recent `ApplicationExitInfo` records on API 30+, using `UNSUPPORTED` where the platform cannot provide a value
- [x] 2.4 Add test-only `kotlin-test` and focused JVM tests for WAV header finalization, `.wav.part` exclusion, frame-range timestamp mapping, and partial PCM sample handling

## 3. Repeatable host protocol — `feat/sticky-restart-poc`

- [x] 3.1 Add a Bash + adb trial tool that creates a mode-0700 canonical host-temp directory outside git / backup paths, parses `protocol.env` as data with an exact allowlist and no shell evaluation, passes typed extras, verifies clean commit / built APK / installed APK identity, and records device build, package metadata, power / screen / adb state, command and exit status, pre / post PID, replacement PID, observer-reopen PID, service dumps, the 180-second Start-to-process-death budget, ten-minute restart deadline, and conditional fifteen-second evidence-finalization grace
- [x] 3.2 Support separate crash, `am kill` control, Task Manager Stop, force-stop, reboot, and explicitly available signal / memory-pressure procedures without translating command names into observed exit reasons
- [x] 3.3 Provide the fixed known-signal WAV asset and record independently timed emission events, audio timestamp anchors, host/device clock correspondence and uncertainty, and continuous adb/process/service poll results; invalidate trials with host-observation gaps
- [x] 3.4 Check no-backup free space before each trial, validate canonical session containment, extract artifacts with `adb exec-out run-as` only to the private host-temp directory, quiesce the session, verify the final file names / sizes / hashes, delete only the exact inactive device session, and delete tool-managed host raw audio immediately after direct `afplay` verdict / hash / result recording
- [x] 3.5 Add human signal review, positive preflight, negative-control, baseline-reset, three-attempt `UNVERIFIED` handling, artifact-pull, torn-final-JSON handling, host retention cleanup, and outcome-classification instructions under `tools/sticky-audio-poc/README.md`

## 4. Verification and reporting — `feat/sticky-restart-poc`

- [x] 4.1 Build and test the debug variant, diff release and billing merged components and permissions against the base revision, and confirm no new production/runtime dependency or production component was introduced
- [ ] 4.2 Use the connected AVD only for implementation smoke testing, then on one recorded physical Pixel-class device freeze the signal protocol and complete three valid trials for each executable termination path, retaining `UNVERIFIED` for paths whose process death or exit reason cannot be established
- [ ] 4.3 Produce the Issue #2 result table separating termination establishment, observed exit reason, Service restart, recorder restart, evidence finalization, client silencing, human signal confirmation, gap, and timeout; summarize the result in parent Issue #1
