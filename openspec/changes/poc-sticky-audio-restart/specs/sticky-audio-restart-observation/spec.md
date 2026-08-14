## ADDED Requirements

### Requirement: PoC is isolated from production variants

The PoC components and permissions SHALL exist only in the Android debug variant.

#### Scenario: Launch the standalone PoC
- **WHEN** the user opens `Sticky audio restart PoC` from the debug application's launcher
- **THEN** the Activity displays Start, Stop, Play latest, and the current session state

#### Scenario: Inspect a production manifest
- **WHEN** a release or billing merged manifest is inspected
- **THEN** it contains no PoC Activity, Service, or PoC-only permission

### Requirement: Recording starts from a visible user action

The PoC SHALL request applicable microphone and notification permissions and SHALL start microphone capture only after the user presses Start while the Activity is visible.

#### Scenario: Start recording
- **WHEN** the required permissions and notification channel are enabled and the user presses Start
- **THEN** the app starts a microphone foreground service and displays an ongoing notification with a Stop action

#### Scenario: Required access is unavailable
- **WHEN** microphone permission, notification permission, or the notification channel is unavailable
- **THEN** the app does not start recording and displays the failed state

### Requirement: Recording is stored as playable WAV chunks

The PoC SHALL store mono 16 kHz PCM16 audio as finalized WAV chunks under its no-backup internal storage.

#### Scenario: Complete a chunk
- **WHEN** ten seconds of PCM are recorded
- **THEN** the app finalizes a WAV file with the correct data size and starts the next chunk

#### Scenario: Stop a partial chunk
- **WHEN** the user presses Stop before the current ten-second chunk is full
- **THEN** the app finalizes the captured portion as a WAV and stops the foreground service

#### Scenario: Play the latest recording
- **WHEN** the user presses Play latest after a WAV is finalized
- **THEN** the app plays the latest finalized WAV on the device without a host script or external storage

### Requirement: Sticky recreation is gated by persisted active state

The PoC SHALL return `START_STICKY` while recording and SHALL persist the active session before capture begins.

#### Scenario: Android recreates the Service
- **WHEN** Android recreates the Service with a null Intent while the persisted session is active and within its boot, time, and byte limits
- **THEN** the Service restarts foreground microphone capture in the same session

#### Scenario: Persisted state is not valid
- **WHEN** a null-intent recreation has no valid active session
- **THEN** the Service does not capture audio and returns `START_NOT_STICKY`

### Requirement: Stop wins over recovery and file failures

The PoC SHALL stop the Service and release the recorder before best-effort state and file finalization.

#### Scenario: User stops recording
- **WHEN** the user invokes Stop from the Activity or notification
- **THEN** the Service drops its started state, releases the recorder, marks the session inactive, finalizes available audio, and removes the notification

#### Scenario: Recording initialization fails
- **WHEN** foreground promotion, storage creation, `AudioRecord` initialization, or recording start fails
- **THEN** the Service releases acquired resources, marks the session inactive, removes the notification, and does not request another sticky retry
