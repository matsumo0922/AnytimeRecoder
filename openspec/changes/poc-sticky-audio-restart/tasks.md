## 1. Standalone debug PoC

- [x] 1.1 Add debug-only microphone / FGS permissions, a launcher-enabled PoC Activity, and a non-exported microphone foreground Service
- [x] 1.2 Add runtime permission handling and user-operated Start, Stop, and Play latest controls
- [x] 1.3 Store 10-second PCM WAV chunks under `noBackupFilesDir` and finalize the current chunk on Stop
- [x] 1.4 Persist the active session with `AtomicFile` and restore it only for a valid `START_STICKY` null-intent recreation
- [x] 1.5 Keep release and billing manifests free of PoC components and permissions

## 2. Manual physical-device verification

- [ ] 2.1 Verify Start, ongoing notification, Stop, and Play latest on the physical Pixel device
- [ ] 2.2 Verify whether recording resumes after an OS sticky recreation on the physical Pixel device
- [ ] 2.3 Record the observed result in GitHub Issue #2
