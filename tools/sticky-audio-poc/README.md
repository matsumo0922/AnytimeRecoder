# Sticky audio restart PoC

Android debug variant の user-visible Start から開始した microphone foreground service が process 終了後に再生成され、実音声まで復帰するかを観測する実験器具です。AVD は実装 smoke にだけ使い、製品判断には model、build fingerprint、API level を記録した物理 Pixel 系端末を使います。

## Protocol

`protocol.env` は固定既知信号と再生条件を表します。tool はこのファイルを shell として評価せず、6個の key を exact allowlist と grammar で解析します。Activity も typed extras を再検証し、key 順の `KEY=VALUE\n` から hash を表示します。

既知信号は `generate-signal.py` が mono 16 kHz PCM16 WAV として決定的に生成します。`660 Hz → 880 Hz → 660 Hz` の各200 msと、その間の100 ms無音を含むパターンです。生成物の SHA-256 は `f78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82` で固定されています。

```bash
tools/sticky-audio-poc/self-test.sh
bash -n tools/sticky-audio-poc/*.sh
```

## Measured trial の前提

1. source が clean commit で、同じ commit から debug APK を build する。
2. `prepare` で built APK hash、installed base APK hash、package metadata、device metadata、power / screen / adb state、no-backup 空き容量を記録する。hash や metadata が一致しない場合は開始しない。
3. screen off、non-charging、固定 volume / distance を成立させる。前 trial の Service、pending restart、active session が残る場合は reboot 後に baseline を作り直す。
4. `launch` 後、人間が表示中の Activity で Start を押す。tool や adb から録音を開始しない。
5. process death までを Start から180秒以内に成立させる。終了 command、exit status、pre/post PID、replacement PID、observer reopen PID、`ApplicationExitInfo` を別々に扱い、command 名を観測理由に読み替えない。
6. process death 成立後の restart deadline は600秒とする。deadline 前に recorder start が観測された場合だけ、最初の10秒 WAV 確定を最大15秒待つ。poll gapまたは adb failure があれば `HOST_OBSERVATION_LOST` として無効にする。

```bash
export ANDROID_SERIAL=<physical-pixel-serial>
./gradlew :androidApp:assembleDebug --no-daemon --no-configuration-cache
trial_root="$(tools/sticky-audio-poc/trial.sh prepare)"
tools/sticky-audio-poc/trial.sh launch
tools/sticky-audio-poc/trial.sh emit "$trial_root"
tools/sticky-audio-poc/trial.sh observe "$trial_root" 600
tools/sticky-audio-poc/trial.sh terminate crash "$trial_root"
```

`crash`、`am-kill` control、端末 UI の `task-manager-stop`、`force-stop`、`reboot` は別経路です。`signal` と `memory-pressure` は対象端末で明示的に利用できる凍結手順をそれぞれ `POC_SIGNAL_COMMAND` / `POC_MEMORY_PRESSURE_COMMAND` に指定した場合だけ実行します。LMK は3回の凍結手順で理由を証明できなければ `UNVERIFIED` とし、crash や signal を代用しません。各実行可能経路で3回の valid trial を行います。

## Signal review と negative control

終了操作前に finalized WAV のパターンを人間が確認し、positive preflight とします。negative control では同じ interval に信号を再生せず、対応 WAV に固定パターンがないことを確認します。emission ごとに host UTC / monotonic time、device clock 対応の前後値と uncertainty を trial record に残します。`AUDIO_TIMESTAMP` の `TIMEBASE_BOOTTIME` anchor が欠落・不連続・範囲外なら、人間が音を聞けても timed signal recovery の根拠にしません。

回収は app-generated UUID だけを受け付け、`adb exec-out run-as` から mode 0700 の private host temp directory に直接展開します。末尾が torn な JSONL は、その process file の不完全な最終行だけを無視します。正常 Stop、Service / pending restart 不在、`active=false`、2回の file snapshot 安定、name / size / hash が一致する final pull の後だけ exact device session を削除します。

```bash
tools/sticky-audio-poc/trial.sh pull "$trial_root" <session-uuid>
tools/sticky-audio-poc/trial.sh review "$trial_root" "$trial_root/device/<session-uuid>/<chunk>.wav" CONFIRMED
tools/sticky-audio-poc/trial.sh cleanup "$trial_root" <session-uuid>
```

review verdict は `CONFIRMED`、`NOT_CONFIRMED`、`AMBIGUOUS` のいずれかです。`afplay` で managed WAV を直接再生し、verdict、signal ID、WAV name、review time、SHA-256 を同期記録した直後にその raw WAV を削除します。手動 copy、移動、media library / editor import、cloud sync は行いません。親 Issue へ sanitized result を転記した後、残る private trial directory も明示削除します。

## Result table template

実測前に値を埋めません。unknown interval は原因を推測せず `UNKNOWN_GAP` とします。

| path | attempt | termination established | observed exit reason | Service restart | recorder restart | evidence finalized | client silenced | human signal confirmation | host gap | timeout | outcome |
| --- | ---: | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| crash | 1 |  |  |  |  |  |  |  |  |  |  |

outcome は `TERMINATION_NOT_ESTABLISHED`、`SERVICE_NOT_OBSERVED_WITHIN_WINDOW`、`SERVICE_RESTARTED_RECORDER_FAILED`、`SERVICE_RESTARTED_CLIENT_SILENCED`、`SERVICE_RESTARTED_SIGNAL_NOT_CONFIRMED`、`SERVICE_RESTARTED_SIGNAL_CONFIRMED`、`AUDIO_EVIDENCE_NOT_FINALIZED`、`SIGNAL_REVIEW_AMBIGUOUS`、`HOST_OBSERVATION_LOST`、`UNKNOWN_GAP` を区別します。Task Manager Stop、force-stop、reboot は sticky restart を抑止し得る対照経路であり、成功する sticky restart を期待した経路へ読み替えません。
