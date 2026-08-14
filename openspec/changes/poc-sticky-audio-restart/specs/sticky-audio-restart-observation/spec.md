## ADDED Requirements

### Requirement: PoC is isolated from production variants
Trace: Issue #2 の production 実装ではないという目的、および AC1〜AC4 の debug PoC 境界。

The PoC components SHALL exist only in the Android debug variant and SHALL NOT be packaged in release or billing variants.

#### Scenario: Inspect a release manifest
- **WHEN** the merged manifest for a release or billing variant is inspected
- **THEN** it contains neither the PoC Activity nor the PoC Service

#### Scenario: Launch the debug PoC
- **WHEN** the exported PoC Activity in the debug application is explicitly opened
- **THEN** it displays recording Start and Stop controls without changing the KMP common navigation

### Requirement: Recording starts from an informed user action
Trace: Issue #2 AC1、AC3。

The PoC SHALL request the applicable microphone and notification permissions and SHALL start microphone capture only after the user presses Start while the Activity is visible.

#### Scenario: Start with microphone permission
- **WHEN** the user grants microphone permission and presses Start
- **THEN** the app starts the microphone foreground service and displays an ongoing recording notification with a Stop action

#### Scenario: Deny microphone permission
- **WHEN** microphone permission is denied
- **THEN** the app does not start recording and displays the denial as an observable state

#### Scenario: Deny applicable notification permission
- **WHEN** the runtime notification permission required for the baseline is denied
- **THEN** the app does not start the measured recording session and displays the denial as an observable state

#### Scenario: Notification channel is disabled
- **WHEN** app notifications are disabled or the PoC notification channel has importance `NONE`
- **THEN** the app does not start the measured recording session, explains the failed baseline, and keeps Activity Stop available for any already-running session

### Requirement: Sticky recreation does not depend on a delivered Intent
Trace: Issue #2 AC2。

The recording Service SHALL return `START_STICKY` during an active session and SHALL attempt foreground promotion and recorder initialization when the system recreates it with a null Intent, only while the persisted boot identity, capture deadline, and PCM-byte limit remain valid.

#### Scenario: Recreate with null Intent
- **WHEN** the recording process terminates after a successful Start and Android recreates the Service without a pending start command
- **THEN** the Service atomically reads the persisted active session and signal protocol, records that the Intent was null, and independently records the outcome of foreground promotion and recorder initialization

#### Scenario: Null Intent arrives after Stop
- **WHEN** the Service receives a null Intent but no persisted active session exists
- **THEN** it performs no microphone capture, stops itself, and returns `START_NOT_STICKY`

#### Scenario: Start is delivered twice
- **WHEN** the active Service receives a duplicate Start command
- **THEN** it records the duplicate without creating a second capture pipeline

#### Scenario: Active session cannot be persisted
- **WHEN** the initial session state and signal protocol cannot be committed with `AtomicFile`
- **THEN** the Service does not report Start success, does not start microphone capture, and stops the session

#### Scenario: User stops recording
- **WHEN** the user invokes Stop from the Activity or notification
- **THEN** the Service marks Stop in memory and drops the framework started state before fallible persistence or cleanup, attempts to persist active=false, releases capture resources and notification, and does not request sticky continuation

#### Scenario: Persisting Stop state fails
- **WHEN** active=false cannot be persisted during Stop
- **THEN** the Service still drops its framework started state and releases resources, the host verifies service absence, and no later Start is accepted by the stopping instance

#### Scenario: Host disappears while capture remains active
- **WHEN** the host process, adb transport, or network disappears and no Stop command reaches the app
- **THEN** the Service writes no PCM beyond the strict byte limit and, on its first execution opportunity after the elapsed-realtime deadline, writes no newly read PCM, drops framework and microphone state before fallible file finalization, and does not request another sticky restart

#### Scenario: Persisted state belongs to another boot
- **WHEN** null-intent recreation reads active state whose boot count differs from the current boot
- **THEN** the Service fails closed without opening the microphone and clears the stale active state best-effort

### Requirement: Audio evidence is stored as inspectable WAV chunks
Trace: Issue #2 AC4。

The PoC SHALL use `MediaRecorder.AudioSource.MIC` and store mono 16 kHz PCM 16-bit little-endian audio in bounded WAV chunks under a no-backup internal session directory retrievable from the debuggable app with `run-as`. The AudioRecord buffer SHALL be the larger of a valid `getMinBufferSize()` result and 100 ms of frame-aligned PCM.

#### Scenario: Capture an uninterrupted chunk
- **WHEN** recording continues for one chunk duration
- **THEN** the session directory contains a closed and synced `.wav` chunk whose sample count, frame range, and monotonic capture range are recorded

#### Scenario: Process terminates during a chunk
- **WHEN** the process terminates before the current chunk closes
- **THEN** earlier `.wav` chunks remain playable and the trailing `.wav.part` is not eligible for signal confirmation

#### Scenario: Audio buffer sizing is unsupported
- **WHEN** `AudioRecord.getMinBufferSize()` returns an error for the fixed format
- **THEN** recorder initialization fails explicitly and capture does not start with an inferred buffer size

### Requirement: Actual audio recovery is proven with a known signal
Trace: Issue #2 AC5、AC6。

The PoC SHALL classify actual audio as recovered only when a human reviewer confirms the fixed known-signal pattern in a finalized WAV whose capture-time range corresponds to the independently timed host emission.

The PoC SHALL NOT apply an automatic pass/fail threshold to the known signal. The reviewer SHALL record `CONFIRMED`, `NOT_CONFIRMED`, or `AMBIGUOUS` with signal ID, WAV name, and review time outside the repository.

#### Scenario: Detect the known signal after restart
- **WHEN** the Service restarts, captures PCM, and the fixed known signal is emitted during the observation window
- **THEN** the reviewer listens to the corresponding finalized WAV and records a verdict linked to the host emission event

#### Scenario: Saved chunk cannot be read back
- **WHEN** a chunk cannot be closed, synced, or read back for detection
- **THEN** that chunk cannot establish actual audio recovery and the failure stage is recorded

#### Scenario: Run a negative control
- **WHEN** no known signal is emitted during a negative-control interval
- **THEN** the reviewer records whether the fixed signal pattern is absent from the corresponding finalized WAV

#### Scenario: PCM callbacks resume without confirmed signal
- **WHEN** PCM samples arrive after restart but the human review does not confirm the timed known signal
- **THEN** the trial is not classified as actual audio recovery

#### Scenario: Human review is ambiguous
- **WHEN** the reviewer cannot confidently confirm or reject the fixed signal pattern
- **THEN** the verdict is `AMBIGUOUS` and the trial is not counted as a successful or failed repetition

### Requirement: Observations remain correlatable across process death
Trace: Issue #2 AC4、AC6。

The PoC SHALL append event records to a separate JSON Lines file per process, containing schema version, session ID, protocol hash, event type, wall time, boot count, monotonic time, and PID, and SHALL include event-specific recording and error data.

#### Scenario: Compare events across a process restart
- **WHEN** a new process continues an active session after the old process terminates
- **THEN** events from both processes share the session ID and boot count while retaining distinct PIDs and monotonic timestamps

#### Scenario: Wall clock changes
- **WHEN** wall clock or timezone changes during a session
- **THEN** event order and duration remain derivable from boot count and monotonic timestamps rather than wall time alone

#### Scenario: Final JSON line is torn
- **WHEN** process death leaves the final JSON Lines record incomplete
- **THEN** the replacement process writes a new JSON Lines file and analysis ignores only the incomplete final line of the old process file

### Requirement: Known-signal emissions have independent timing evidence
Trace: Issue #2 AC5、AC6。

The host protocol SHALL record each known-signal emission using a clock independent from the Android device and SHALL record host-device clock correspondence and uncertainty around the trial.

The device SHALL record `AudioRecord` frame-position to `TIMEBASE_BOOTTIME` timestamp anchors so each WAV frame range can be mapped to a capture-time range.

#### Scenario: Correlate a detected tone with an emission
- **WHEN** a reviewer confirms the known pattern in a finalized WAV
- **THEN** the confirmation counts only if the WAV capture-time range overlaps a matching host emission event within the recorded clock uncertainty

#### Scenario: Frequency matches without a timed emission
- **WHEN** a WAV sounds similar to the known pattern but no matching host emission event exists
- **THEN** the trial does not classify that audio as the intended known signal

#### Scenario: Audio timestamp is unavailable or discontinuous
- **WHEN** the frame-position timestamp needed to map a WAV to capture time is unavailable, discontinuous, or outside the allowed interpolation range
- **THEN** human review does not establish timed known-signal recovery and the limitation is recorded

### Requirement: Recorder state and platform failures are explicit
Trace: Issue #2 AC6。

The PoC SHALL separately record Service lifecycle, notification state, recorder initialization, sample count, client-silenced state when supported, chunk lifecycle, and failures with their stage.

#### Scenario: Foreground promotion fails
- **WHEN** foreground promotion throws `ForegroundServiceStartNotAllowedException`, `SecurityException`, or another exception
- **THEN** the exact exception class and stage are recorded, framework started state and active session are cleared best-effort, resources are released, and the Service does not request an automatic retry

#### Scenario: Recorder setup fails
- **WHEN** `AudioRecord` initialization or recording start fails during initial Start or sticky recreation
- **THEN** the failure stage is recorded, the common fail-closed cleanup runs, and that Service instance does not remain active or request an automatic retry

#### Scenario: Client silencing is unavailable
- **WHEN** the device API cannot expose `isClientSilenced`
- **THEN** the field is recorded as `UNSUPPORTED` rather than inferred from PCM values

#### Scenario: Evidence storage cannot be created
- **WHEN** the session directory or event log cannot be opened
- **THEN** the Service does not start microphone capture, exposes the failure, and stops the session

### Requirement: Process termination is established independently from the requested command
Trace: Issue #2 AC6。

Each trial SHALL keep intended path, invoked mechanism, command exit status, pre-termination PID, post-command PID, replacement PID, and observed process exit reason as separate observations.

#### Scenario: am kill does not terminate the FGS process
- **WHEN** `adb shell am kill` returns while the original foreground-service PID remains alive
- **THEN** the trial result is `TERMINATION_NOT_ESTABLISHED` and is not counted as a sticky restart attempt

#### Scenario: Crash command terminates the process
- **WHEN** `adb shell am crash` terminates the original process and the exit reason indicates a crash
- **THEN** the trial is classified as a crash path and not as an LMK path

#### Scenario: LMK reason is ambiguous
- **WHEN** memory pressure terminates the process but available evidence cannot distinguish LMK from another signal kill
- **THEN** the trial records the evidence and remains unverified as LMK

#### Scenario: LMK cannot be established in three attempts
- **WHEN** the frozen memory-pressure procedure is attempted three times without evidence establishing LMK
- **THEN** the LMK path is completed as `UNVERIFIED`, the attempts remain in the result table, and no crash or signal kill is substituted as LMK evidence

### Requirement: Trials use a repeatable protocol
Trace: Issue #2 AC7。

The PoC protocol SHALL freeze the signal asset and playback parameters before measured trials, SHALL use screen-off and non-charging as the baseline, SHALL record adb and power state, and SHALL execute each termination mechanism three times with a ten-minute Service / recorder restart deadline. A path whose required termination reason cannot be established after three frozen attempts SHALL remain `UNVERIFIED` rather than block completion or borrow evidence from another mechanism.

When recorder start is observed before the deadline, the protocol SHALL allow at most fifteen additional seconds to finalize the first ten-second WAV chunk without extending the restart deadline.

#### Scenario: Prepare a measured trial
- **WHEN** a measured trial is about to start
- **THEN** the previous Service is absent, no pending restart is observed, a user starts a new session, and a human confirms the known signal in a finalized preflight WAV before termination is attempted

#### Scenario: Pre-termination preparation exceeds its budget
- **WHEN** the original PID's process death has not been established within 180 seconds after the user starts the session
- **THEN** that attempt is normally stopped and cleaned up as `TERMINATION_NOT_ESTABLISHED`; after the third frozen LMK attempt the path is completed as `UNVERIFIED`

#### Scenario: Baseline cannot be restored
- **WHEN** pending restart or another prior-trial state remains
- **THEN** the measured trial does not start until the device is rebooted and the baseline is established again

#### Scenario: Service is not observed within ten minutes
- **WHEN** no replacement Service is observed during the fixed observation window after established process death
- **THEN** the result is `SERVICE_NOT_OBSERVED_WITHIN_WINDOW` rather than a claim that restart is impossible

#### Scenario: Recorder starts just before the deadline
- **WHEN** recorder start is observed before the ten-minute deadline but its first WAV is still open at the deadline
- **THEN** host observation and signal logging continue for at most fifteen seconds so the first ten-second WAV can be finalized and reviewed

#### Scenario: WAV does not finalize during grace
- **WHEN** a recorder that started before the deadline does not produce a finalized WAV during the evidence-finalization grace
- **THEN** the result is `AUDIO_EVIDENCE_NOT_FINALIZED` rather than signal not confirmed

#### Scenario: Host observation is interrupted
- **WHEN** adb transport or required process / service polling fails or exceeds the allowed polling gap during the observation window
- **THEN** the trial is `HOST_OBSERVATION_LOST`, is not classified as no-restart, and is not counted among the three valid repetitions

### Requirement: PoC permissions are isolated from production variants
Trace: Issue #2 の production 実装ではないという目的、および AC1〜AC3 の permission 境界。

All permissions introduced solely for the PoC SHALL be declared only in the debug manifest and SHALL NOT appear in release or billing merged manifests as a result of this change.

#### Scenario: Inspect production-variant permissions
- **WHEN** release and billing merged manifests are compared with the base revision
- **THEN** `RECORD_AUDIO`, `FOREGROUND_SERVICE_MICROPHONE`, and every other PoC-only permission are absent from the change

### Requirement: Retrieved evidence remains outside the repository
Trace: Issue #2 AC4〜AC6 の録音・試行証拠を安全に保持する非退行 invariant。

The host tool SHALL write captured WAV, device identifiers, trial logs, and human review records only to a mode-0700 directory under the canonical host temporary root, outside every git worktree and outside paths reported as host-backup targets. Its raw-audio deletion guarantee SHALL cover only copies created under that managed root.

#### Scenario: Output root is inside a worktree
- **WHEN** the requested output root resolves inside a git worktree
- **THEN** the host tool refuses to start or retrieve a trial

#### Scenario: Create an external trial directory
- **WHEN** the host tool starts and its canonical temporary root is outside every git worktree and excluded from host backup
- **THEN** the tool creates private directories and writes no captured artifact into the source tree

#### Scenario: Raw audio review completes
- **WHEN** a human verdict, audio hash, signal ID, and result row have been durably recorded
- **THEN** every tool-managed copy of that trial's `.wav` and `.wav.part` files is immediately deleted and their absence under the managed root is verified

#### Scenario: Reviewer needs to hear raw audio
- **WHEN** a reviewer evaluates a WAV
- **THEN** the managed file is played directly without manual copying, relocation, media-library or editor import, or cloud synchronization

#### Scenario: Parent result is recorded
- **WHEN** the sanitized trial result has been transferred to the parent Issue report
- **THEN** the remaining private host trial directory is explicitly deleted

### Requirement: Protocol and session inputs remain data-only and path-contained
Trace: Issue #2 AC5〜AC7 の再現可能な試行入力、および証拠削除の非退行 invariant。

The host SHALL parse `protocol.env` without shell evaluation using the exact keys and grammars defined in the design, reject unknown, duplicate, empty, multiline, incorrectly typed, overlong, or out-of-range values, and pass only validated typed extras. The Activity SHALL repeat validation and recompute the key-sorted normalized protocol hash. Session IDs SHALL be app-generated UUIDs and every create, retrieve, and delete operation SHALL verify canonical containment directly below the fixed session root.

#### Scenario: Protocol contains executable shell syntax
- **WHEN** a protocol value contains command substitution, shell metacharacters outside its allowed value grammar, an unknown key, or a duplicate key
- **THEN** the host rejects the protocol without executing or passing it

#### Scenario: Exported Activity receives invalid extras
- **WHEN** another caller opens the exported debug Activity with a missing, malformed, or out-of-range protocol extra
- **THEN** the Activity does not enable Start and reports protocol validation failure

#### Scenario: External value attempts to select a session path
- **WHEN** a host argument or Activity extra contains a session name, path separator, traversal component, symlink escape, or non-UUID identifier
- **THEN** it is not used to create, retrieve, or delete a session and no path outside the fixed root is touched

### Requirement: Trial storage remains bounded by explicit cleanup
Trace: Issue #2 AC4、AC7 の反復試行を容量枯渇で破綻させない非退行 invariant。

The host protocol SHALL verify sufficient no-backup storage before each trial. Device cleanup SHALL be permitted only after normal Stop, Service and pending-restart absence, persisted inactive state, a stable file snapshot, and a final pull verified by name, size, and hash.

#### Scenario: Available storage is insufficient
- **WHEN** available bytes are below twice the maximum protocol capture size plus 16 MiB
- **THEN** the measured trial does not start and the required and available byte counts are recorded

#### Scenario: Retrieved session is verified
- **WHEN** the session is inactive and quiescent and the final host snapshot matches the device file list, sizes, and hashes
- **THEN** an explicit argument-safe cleanup command may delete only the canonically contained app-generated UUID session from the device

#### Scenario: Retrieved session is not verified
- **WHEN** recording or pending restart remains, files are still changing, retrieval is incomplete, or verification fails
- **THEN** the device session is retained and the tool does not delete it automatically

### Requirement: Trial output supports the parent product decision
Trace: Issue #2 AC8、AC9。

The PoC SHALL classify each trial without conflating process death, Service restart, recorder restart, and known-signal recovery.

#### Scenario: Service and actual audio recover
- **WHEN** a replacement process recreates the Service and a human confirms the timed known signal in a post-restart finalized WAV
- **THEN** the result is `SERVICE_RESTARTED_SIGNAL_CONFIRMED`

#### Scenario: Service returns without usable audio
- **WHEN** the Service restarts but recorder initialization fails, the client is silenced, or a reviewer does not confirm the known signal
- **THEN** the result separately identifies recorder failure, client silencing, or signal not confirmed and is not classified as successful recovery

### Requirement: Trial evidence identifies the installed app artifact
Trace: Issue #2 AC6〜AC9 の観測結果を対象実装へ結び付ける非退行 invariant。

Before a measured trial, the host SHALL require a clean source commit and SHALL record the commit SHA, built debug APK SHA-256, installed base APK SHA-256, package name, versionCode, and versionName. The built and installed APK hashes and expected package metadata SHALL match.

#### Scenario: Installed APK differs from the built artifact
- **WHEN** the installed base APK hash or package metadata differs from the just-built debug artifact
- **THEN** the measured trial is refused and produces no product result

#### Scenario: Source worktree is dirty
- **WHEN** tracked or untracked source changes exist after the artifact build
- **THEN** the measured trial is refused until a clean commit is built and installed

### Requirement: Product evidence requires a physical Pixel-class device
Trace: Issue #2 AC7〜AC9、および対象環境の AOSP / Pixel 系実機条件。

AVD results SHALL be used only for build and lifecycle smoke testing, and the PoC SHALL NOT be considered complete without measured trials on a physical Pixel-class device.

#### Scenario: Only AVD results exist
- **WHEN** implementation and trial tooling pass on the connected AOSP emulator but no physical-device measured trial exists
- **THEN** implementation smoke testing may be complete but the PoC product decision remains incomplete

#### Scenario: Physical-device evidence exists
- **WHEN** the frozen protocol is executed on a recorded physical Pixel-class device
- **THEN** its model, build fingerprint, API level, and valid trial results are used for the parent decision

#### Scenario: Evidence has an unexplained gap
- **WHEN** neither device nor host evidence explains an interval without audio
- **THEN** the interval is labeled `UNKNOWN_GAP` without assigning a guessed cause
