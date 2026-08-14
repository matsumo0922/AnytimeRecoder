## Context

GitHub Issue #2 は、ユーザー操作で開始した microphone foreground service が process 終了後に OS から sticky 再生成されたとき、実音声取得まで復帰するかを検証する。現在のアプリは KMP の共通 UI を `MainActivity` から表示しており、録音 service や Android 固有の録音画面は存在しない。

この change は製品機能ではなく、Android framework、audio stack、端末実装の組み合わせに関する証拠を得る実験器具である。service の生存ではなく、外部から再生した既知信号を保存済み WAV で人間が確認できることを成功条件にする。（ユーザー確認済み）

```text
debug PoC Activity ──user start──> sticky microphone FGS ──> AudioRecord
       │                                  │                      │
       │                                  ├─> JSONL events       └─> finalized WAV chunks
       │                                  └─> ongoing notification / Stop
       │
host trial script ──termination command / PID / device state──> trial artifacts
```

## Goals / Non-Goals

**Goals:**

- OS による sticky service 再生成、recorder 再初期化、PCM 供給、保存 WAV での既知信号確認を別々に観測する。
- 意図した終了経路、実行した終了手段、実際に観測した終了理由を混同しない。
- process をまたいで比較できる時刻、PID、session、audio chunk、error を保存する。
- 固定条件、固定 window、反復試行で、親 Issue #1 の product 判断に使える結果を作る。

**Non-Goals:**

- production の録音 backend、codec、segment、database、quota、期間ロックを決めない。
- PoC コードを KMP common code または既存 feature module に一般化しない。
- iOS、全 API level、全 OEM、24時間稼働、Doze 耐性を検証しない。
- LMK を再現できない端末で、signal kill や `am crash` を LMK の証拠として代用しない。
- PoC の成功を Android 全体の保証または store policy 適合の証明にしない。

## Decisions

### 1. PoC は `androidApp/src/debug` に隔離する（agent 仮決め）

debug manifest に exported な `StickyAudioPocActivity` と、exported ではない `StickyAudioPocService` を宣言する。Activity は adb から明示起動できるが、録音開始は画面上のユーザー操作だけで行う。release / billing artifact と共通 Home UI には PoC を含めない。

既存 Home へ導線を追加する案は、共通 UI と iOS に不要な変更を波及させるため採用しない。新 module も、PoC の数ファイルを隔離するだけでは費用が勝るため作らない。

### 2. service の command は Start と Stop だけにする（agent 仮決め）

Activity は permission grant 後に notification channel を作成し、`NotificationManager.areNotificationsEnabled()` と channel importance が measured trial の baseline を満たすことを確認してから `startForegroundService()` で Start を送る。service は直ちに microphone type の foreground notification を表示してから recorder を初期化し、通常経路では `START_STICKY` を返す。channel が録音中に無効化されても Activity の Stop は常に利用可能にする。

host の `protocol.env` は `KEY=VALUE` だけを読む data-only parser で解析し、`source`、`eval`、command substitution を使わない。固定 key allowlist と grammar は `PROTOCOL_VERSION=1`、`SIGNAL_ID=[A-Za-z0-9_-]{1,64}`、`SIGNAL_ASSET_SHA256=[0-9a-f]{64}`、`PLAYBACK_VOLUME_PERCENT=1..100`、`DISTANCE_CM=1..500`、`EMISSION_INTERVAL_MS=1000..60000` とし、未知 key、重複 key、空値、改行、grammar 違反を host が拒否する。検証済みの typed extras を受け取った Activity も同じ allowlist と範囲を再検証し、key 名順の `KEY=VALUE\n` から protocol hash を再計算して Start 前に表示する。

session ID は外部入力から受け取らず、Start 時に app が UUID として生成する。最大 capture は compile-time 定数の900秒とし、service は session ID、開始時 `BOOT_COUNT`、active flag、凍結済み signal protocol、`captureDeadlineElapsedRealtimeNanos`、固定 format と900秒から導出した `maxPcmBytes` を Android native の `AtomicFile` で `noBackupFilesDir/sticky-audio-poc/session-state.json` に同期保存する。この保存が成功した後だけ recorder を開始し、Activity / host が baseline Start 成功として扱える event を出す。

OS 再生成で `intent == null` の場合は、`AtomicFile` から active session と凍結済み parameters を読めて、保存済み `BOOT_COUNT` が現在と一致し、deadline と byte limit を超えていないときだけ Start と同じ初期化へ進む。条件を満たさない場合は録音せず fail-closed Stop して `START_NOT_STICKY` を返す。

録音 loop は blocking read から戻るたび、PCM を file へ渡す前に deadline と残り byte budget を確認する。deadline 到達後の sample は保存せず、byte budget 最終 read は残量までしか書かない。上限到達時は通常 Stop と同じく `stopRequested`、`stopSelf()`、`AudioRecord.stop()` / release を fallible file finalization より先に実行し、その後だけ現在 chunk の確定と event 保存を best-effort で行う。wake lock / wakeup alarm を追加しないため wall-time deadline ちょうどの callback は保証せず、「次に process が実行され、追加 PCM を保存し得る最初の機会で停止」を保証する。host process、adb、network の生存を録音上限の正本にしない。

同一 process 内で重複した Start を受けても capture pipeline は1つだけ維持し、重複 Start を event として記録する。notification と Activity の Stop は同じ service action に集約する。Stop は in-memory の `stopRequested` を先に立て、`stopSelf()` で framework の started state を落としてから、active=false の `AtomicFile` 保存、recorder、notification の解放を best-effort で行う。active=false の保存が失敗しても resource 解放を塞がず、framework started state を先に落とした事実と host 側の service 不在確認を安全上の正本にする。`stopRequested` 後の Start は新しい service instance まで拒否し、Stop 処理は `START_NOT_STICKY` を返す。

foreground promotion、session evidence、`AudioRecord` 初期化、録音開始のいずれかが失敗した場合も同じ fail-closed cleanup を使う。失敗 stage を event と logcat に残し、framework started state を落とし、active=false を best-effort で保存して全 resource を解放する。その service instance は sticky retry を要求しない。一時的失敗の自動再試行は、この PoC の1回の再生成結果と framework backoff を汚染するため行わない。

### 3. `AudioRecord` の PCM を finalized WAV chunk にする（agent 仮決め）

形式は `MediaRecorder.AudioSource.MIC` / mono / 16 kHz / PCM 16-bit little-endian、chunk は10秒を既定とする。`AudioRecord.getMinBufferSize()` が error を返したら開始せず、constructor / read buffer はその値と100ms分のframe-aligned PCM bytesの大きい方に固定する。書き込み中は provisional header を持つ `.wav.part` とし、chunk close 時に data size を確定して sync した後だけ `.wav` へ rename する。人間の成功判定には finalized `.wav` だけを使い、process 終了で残った `.wav.part` は partial evidence として sample 数だけを記録する。

chunk 名には session ID、`BOOT_COUNT`、chunk 開始時の `elapsedRealtimeNanos`、PID、sequence を含める。encoder と muxer は使わず、標準 PCM WAV header だけを自前で確定する。

各 process は `AudioRecord.getTimestamp(..., TIMEBASE_BOOTTIME)` を定期取得し、audio frame position と `elapsedRealtimeNanos` に対応する anchor を event log に残す。chunk の first / last frame position は、この anchor で capture-time range へ写像する。timestamp を取得できない、frame position が不連続、または chunk range を対応付けられない trial は、既知信号の時間相関を成功判定に使わない。

手動 partial wake lock は LMK、battery、CPU suspend の条件を変えるため、この PoC では取得しない。screen off 条件で capture が欠測した場合はその事実を記録し、wake lock 有無の比較は別の仮説として扱う。

`MediaRecorder`、AAC、`MediaCodec`、`MediaMuxer` はこの仮説の観測に不要なため追加しない。

### 4. 端末内の正本は WAV と append-only JSON Lines にする（agent 仮決め）

保存先は backup / device transfer 対象外の `noBackupFilesDir/sticky-audio-poc/<appGeneratedUuid>/` とする。作成、回収、削除では UUID 形式と canonical path が固定 root の直下であることを毎回検証し、外部入力を path segment として採用しない。session directory には WAV chunk と process ごとの `events-<pid>-<processStartElapsed>.jsonl` を置く。debuggable application からの回収は host script が `adb exec-out run-as <package>` を使って行い、外部 storage permission は追加しない。

各 event は次の共通 envelope を持つ。

- schema version
- session ID
- event type
- wall clock epoch milliseconds
- `BOOT_COUNT`
- `elapsedRealtimeNanos`
- PID
- event 固有 fields

JSON は Android 標準の `JSONObject` で生成し、外部 serialization dependency は追加しない。複数 callback からの append は process 内の1つの logger で直列化する。service lifecycle、recorder lifecycle、chunk close、error の event は flush と `FileDescriptor.sync()` を行う。process ごとに新しい JSONL file を使うため、旧 process の torn tail へ新 process の JSON が連結されない。解析側は各 file の不完全な最終1行だけを無視し、他 process の event を失敗扱いにしない。session directory または event log を作れない場合、その trial は観測不能なので active=false を同期保存し、recorder を開始せず、notification / logcat に失敗を示して service を停止する。

API 29+ では recorder の audio session ID と一致する `AudioRecordingConfiguration.isClientSilenced` を記録する。API 30+ では service 作成時と試行後の Activity 再表示時に最近の `ApplicationExitInfo` を記録する。利用できない API は推測値ではなく `UNSUPPORTED` とする。

### 5. 既知信号は finalized WAV を人間が確認する（ユーザー確認済み）

外部スピーカーは、環境音と区別しやすい固定の複数 tone pattern を固定間隔で再生する。signal asset の hash、各 tone の周波数 / duration / 間隔、再生音量、端末との距離を host の `protocol.env` に固定し、Activity と session state に protocol hash を残す。

自動 detector と合否 threshold は実装しない。各 measured trial の前に finalized WAV で positive preflight を人間が確認し、negative control では既知 pattern が聞こえないことを確認する。restart 後は、host emission event と audio timestamp から対象 WAV を特定し、人間が `CONFIRMED` / `NOT_CONFIRMED` / `AMBIGUOUS`、signal ID、chunk 名、確認時刻を repository 外の review record に記録する。`AMBIGUOUS` は成功にも失敗にも数えず再試行する。

### 6. host script は試行の証拠収集だけを担当する（agent 仮決め）

`tools/sticky-audio-poc/` に Bash と adb を中心に使う小さな trial script と手順書を置く。script は `mktemp -d "${TMPDIR%/}/sticky-audio-poc.XXXXXX"` で canonical host temp root の下に mode 0700 の private trial directory を作り、`git worktree list --porcelain` の全 root 配下、または macOS の `tmutil isexcluded` が backup 対象と報告する path を拒否する。試行 ID、端末 build、API level、adb transport、screen、charging、idle state、終了前後 PID、実行 command と exit status、command 時刻、10分の観測 window、復帰 PID、`dumpsys activity services` をその trial directory に保存する。data-only parser で検証した `protocol.env` の typed 値を Activity extras として渡し、app が再計算した protocol hash と一致させる。captured WAV、device identifiers、exit logs は repository へ生成しない。

measured trial の artifact identity は、source worktree が clean な commit SHA、build 直後の debug APK SHA-256、端末の `pm path` が返す installed base APK bytes の SHA-256、package name、versionCode、versionName として記録する。built / installed SHA-256 が一致しない、source tree が dirty、または package/version が期待値と違う場合は measured trial を開始しない。AVD smoke でも同じ照合を行うが、物理端末証拠の代用にはしない。

既知信号を鳴らすたびに、host 側の独立 clock による emission epoch、signal ID、asset hash、duration を `signal-events.jsonl` に記録する。trial 開始時と終了時には adb round trip の前後で host time と device wall / elapsed time の対応点を記録し、time-correlation uncertainty を残す。WAV の capture-time range と emission event が不確実性込みで重なる場合だけ、人間の確認対象にする。

script は終了理由を command 名から推測しない。API 30+ では app が出力した `ApplicationExitInfo` と照合し、次の三つを別 field に保持する。

- intended path
- mechanism invoked
- observed exit reason

`am kill` は FGS に対する対照経路、`am crash` は crash、許可された環境での `kill -9` は signal として分類する。LMK は同じ凍結手順で3回 memory pressure を試し、端末が LMK report をサポートする場合は `REASON_LOW_MEMORY`、サポートしない場合はその制限と `REASON_SIGNALED` / `SIGKILL` を併記できたときだけ成立候補にする。3回とも成立を証明できなければ経路結果を `UNVERIFIED` として PoC を完了し、別の kill で置き換えない。（ユーザー確認済み）観測 window 後に exit info 回収のため Activity を起動した PID は observer reopen として記録し、OS による service restart PID に数えない。

観測 window 中は host script が固定間隔で adb transport、process、service を poll し、各 poll の成功時刻を記録する。transport 切断、poll failure、または許容間隔を超える観測欠落が1度でもあれば `HOST_OBSERVATION_LOST` として trial を無効化し、3回の有効試行に数えない。後から回収できた device log は参考証拠として残すが、欠落区間を推測で補完しない。

各 trial 前に `StatFs` で no-backup storage の空き容量を記録し、PCM bytes/sec × protocol 上の最大 capture 秒数 × 2 + 16 MiB を下回る場合は trial を開始しない。cleanup はユーザーが正常 Stop し、service 不在、pending restart 不在、active=false、session file list / size が連続2回の観測で不変になった後だけ許可する。その quiescent state で最終 pull を行い、端末と host の file list、size、hash が一致した immutable snapshot だけを `run-as` の引数として渡した exact UUID path から削除する。shell 展開、`eval`、glob は使わない。条件を満たさなければ端末証拠を保持する。

host tool が private trial root に作成した managed `.wav` / `.wav.part` は、人間が verdict を記録し、その音声 file の hash、対応 signal ID、result row を保存した直後に明示削除する。（ユーザー確認済み）人間確認は managed file を `afplay` で直接再生し、手動 copy、別 directory への移動、media library / editor への import、cloud sync を禁止する。tool は managed root 内の raw audio 不在だけを検証し、管理外 copy の不在は保証しない。親 Issue 用の sanitized result と hash だけを残し、残る trial directory も親 Issue への転記後に明示削除する。production quota や常駐 cleanup 機構は作らない。

### 7. timeout と失敗を別の結果にする（ユーザー確認済み）

各経路は同じ protocol で3回実施し、process 終了成立後に service / recorder の復帰を待つ observation deadline は10分とする。10分以内に recorder start まで観測できた場合だけ、その時点から最初の10秒 chunk を close / sync して人間確認可能にするため最大15秒の evidence-finalization grace を追加する。host の連続 poll と signal emission log は grace 終了まで継続し、grace は service restart deadline を延長しない。

10分以内に service が復帰しなければ `NOT_OBSERVED_WITHIN_WINDOW` とし、永久に復帰しないとは表現しない。deadline 内に復帰しても grace 内に finalized WAV を作れなければ `AUDIO_EVIDENCE_NOT_FINALIZED` とし、`SIGNAL_NOT_CONFIRMED` にはしない。

各 trial 前に正常 Stop、service 不在、pending restart 不在、新しいユーザー Start、既知信号検出を確認する。同一 baseline を確認できなければ試行を開始せず、device reboot 後に再セットアップする。新規 Start から旧 PID の process death 成立確認までの pre-termination budget は180秒とする。180秒以内に process death を成立確認できなければ正常 Stop / cleanup し、その attempt を `TERMINATION_NOT_ESTABLISHED`、LMK の3回目なら経路を `UNVERIFIED` として記録する。これにより900秒の app-side上限へ、同じ Start 起点で180秒の準備・終了成立確認、600秒の観測、15秒の evidence grace が収まる。

trial outcome は少なくとも次を区別する。

- `TERMINATION_NOT_ESTABLISHED`
- `SERVICE_NOT_OBSERVED_WITHIN_WINDOW`
- `SERVICE_RESTARTED_RECORDER_FAILED`
- `SERVICE_RESTARTED_CLIENT_SILENCED`
- `SERVICE_RESTARTED_SIGNAL_NOT_CONFIRMED`
- `SERVICE_RESTARTED_SIGNAL_CONFIRMED`
- `AUDIO_EVIDENCE_NOT_FINALIZED`
- `SIGNAL_REVIEW_AMBIGUOUS`
- `HOST_OBSERVATION_LOST`
- `UNKNOWN_GAP`

## Risks / Trade-offs

- [debug-only Activity は実際の production UI lifecycle と異なる] → ユーザー操作から同じ Android FGS API を開始することだけを保証し、製品 UI の証明には使わない。
- [screen off で CPU 側処理が遅延する] → 手動 wake lock は追加せず実測結果として記録し、wake lock 比較は別仮説へ分離する。
- [人間の既知信号確認に主観が入る] → 自動判定を行わないことを明記し、固定 signal asset、独立 emission log、対象 WAV、3値 verdict、negative control を証拠として残す。曖昧判定は採用しない。
- [app process の終了で末尾 JSON / WAV が破損する] → process ごとの append-only JSONL、critical event の sync、`.wav.part` と finalized `.wav` の分離で既存証拠を保つ。
- [Stop と pending sticky restart が競合する] → `stopRequested` と `stopSelf()` で framework started state を fallible I/O より先に落とし、active=false を best-effort で同期保存する。null intent は active session を読める場合だけ再開し、Start は同一 process 内で idempotent にする。
- [10分後に restart する可能性を見落とす] → timeout を不可能判定にせず、実際の restart delay と観測 window を結果へ併記する。
- [10分直前の restart で最初の WAV が未完成になる] → restart deadline は動かさず、deadline 内の recorder start にだけ最大15秒の evidence-finalization grace を付け、未完成を no-signal と混同しない。
- [同じ command が端末ごとに異なる終了理由を生む] → PID と `ApplicationExitInfo` を正とし、command 名を終了理由に変換しない。
- [no-backup files は uninstall / clear data で消える] → 各 trial 後に `run-as` で host へ回収し、回収完了前に app data を消さない。
- [回収した実音声が repository / backup / host に残留する] → canonical host temp root の mode 0700 directory だけを使い、backup 対象と判定された path を拒否する。verdict と hash / result 記録の直後に raw audio を削除し、Issue 転記後に残りの trial directory も削除する。（ユーザー確認済み）
- [adb over Wi-Fi または host 自体が観測中に停止する] → poll continuity を記録し、欠落した trial は `HOST_OBSERVATION_LOST` とする。端末は永続化した deadline / byte limit を次の実行機会で検査し、上限後の PCM を保存しない。wake lock / alarm を足さないため wall-time ぴったりの service teardown は保証しない。
- [foreground / recorder の途中失敗で sticky service だけ残る] → 全 stage failure を共通 fail-closed cleanup へ送り、started state と active session を落として自動再試行しない。
- [反復試行で内部 storage が枯渇する] → trial 前の容量式と端末側 deadline / byte limit で上限を持ち、quiesce 後の最終 snapshot 検証に成功した session だけ明示削除する。

## Migration Plan

1. debug source set と host tool を追加し、release / billing artifact に PoC component が含まれないことを manifest と build variant で確認する。
2. AVD では build、permission、lifecycle、host tool の smoke test だけを行う。（ユーザー確認済み）
3. 物理 Pixel 系端末で signal preflight と measured trial を実行し、成果物を親 Issue #1 に要約する。（ユーザー確認済み）
4. PoC 終了後は debug-only 実験コードを production 層へ昇格させない。採用判断後に、別 change で production architecture を設計する。
5. PoC 自体が不要になった場合は debug source set と host tool を削除でき、production data migration は発生しない。

## Open Questions

- 物理 Pixel 系端末の model、build fingerprint、Android API level は trial 開始時に記録する実験入力であり、設計上は固定しない。AVD の結果だけでは PoC を完了しない。（ユーザー確認済み）
- LMK を決定的に成立させる手段は対象端末と test image に依存する。凍結した成立手順を3回試しても証明できない場合、その経路は `UNVERIFIED` で完了として親 Issue #1 へ報告し、signal kill で置き換えない。（ユーザー確認済み）
