# Sticky audio restart PoC

Android debug variant の user-visible Start から開始した microphone foreground service が process 終了後に再生成され、実音声まで復帰するかを観測する実験器具です。AVD は実装 smoke にだけ使い、製品判断には model、build fingerprint、API level を記録した物理 Pixel 系端末を使います。

## Protocol

`protocol.env` は固定既知信号と再生条件を表します。`prepare` はこのファイルを一度だけ data として解析し、Android と同じアルファベット順の `KEY=VALUE\n` に正規化した frozen copy と SHA-256 を private trial root に保存します。後続 command は frozen copy だけを読み、`PROTOCOL_FILE` の差し替えを拒否します。Activity も typed extras を再検証し、同じ正規化から hash を保存します。

既知信号は `generate-signal.py` が mono 16 kHz PCM16 WAV として決定的に生成します。`660 Hz → 880 Hz → 660 Hz` の各200 msと、その間の100 ms無音を含むパターンです。生成物の SHA-256 は `f78463d4837a8fff066c05398a344e1897b5a62e3cb7e8780730d5488790dd82` で固定されています。

```bash
tools/sticky-audio-poc/self-test.sh
bash -n tools/sticky-audio-poc/*.sh
```

## Measured trial の前提

1. source が clean commit で、同じ commit から debug APK を build する。
2. `prepare` で built APK hash、installed base APK hash、package metadata、device metadata、no-backup の必要量と空き容量を記録する。hash や metadata が一致しない場合は開始せず、容量不足時は cleanup 用の retained trial root を表示する。
3. screen off、non-charging、固定 volume / distance を成立させる。前 trial の Service、pending restart、active session が残る場合は reboot 後に baseline を作り直す。
4. `launch` 後、人間が表示中の Activity で Start を押す。tool や adb から録音を開始しない。
5. process death までを Start から180秒以内に成立させる。終了 command、exit status、pre/post PID、replacement PID、observer reopen PID、`ApplicationExitInfo` を別々に扱い、command 名を観測理由に読み替えない。
6. process death 成立後の restart deadline は600秒とする。deadline 前に recorder start が観測された場合だけ、最初の10秒 WAV 確定を最大15秒待つ。poll gapまたは adb failure があれば `HOST_OBSERVATION_LOST` として無効にする。

```bash
export ANDROID_SERIAL=<physical-pixel-serial>
./gradlew :androidApp:assembleDebug --no-daemon --no-configuration-cache
trial_root="$(tools/sticky-audio-poc/trial.sh prepare)"
tools/sticky-audio-poc/trial.sh launch "$trial_root"
# 表示中の Start を押す
tools/sticky-audio-poc/trial.sh baseline "$trial_root"
tools/sticky-audio-poc/trial.sh preflight "$trial_root" positive
tools/sticky-audio-poc/trial.sh terminate-observe "$trial_root" crash positive
```

`terminate-observe` は command return ではなく、成功した transport poll で exact old PID の消滅を Start 起点180秒以内に確認してから、固定600秒の観測を開始します。`reboot` は同じ期限内に adb reconnect と baseline からの `BOOT_COUNT` 変化を確認して boot boundary を成立させます。観測開始後の adb / event retrieval failure は空の観測へ読み替えず `HOST_OBSERVATION_LOST` です。replacement PID は別欄に記録し、Activity を observer として再表示しません。positive mode は protocol interval で信号を出し続け、negative mode は信号を一度も出しません。Service の再生成と `RECORDER_STARTED` は別々に判定します。

Start 起点180秒の期限切れや old PID death / reboot boundary を成立させられない場合、tool は `TERMINATION_NOT_ESTABLISHED` を同期記録し、表示中の Activity または通知から通常 Stop を行うよう求めます。`active=false`、`USER_STOP`、Service / pending restart 不在、snapshot 安定を検証して安全に回収し、device unavailable の場合は cleanup pending を記録します。

この無効trialの通常Stop cleanupは、name / size / hashが一致する回収後にexact inactive device sessionを削除し、回収した`.wav` / `.wav.part`も人間のreviewへ回さず直ちに削除します。全段階が成功した場合だけ`VERIFIED_AND_REMOVED`を記録し、途中失敗はevidenceを保持して`NORMAL_STOP_CLEANUP_PENDING`とします。

最初のreplacement PIDは専用artifactへ固定し、そのPIDの`SERVICE_START(nullIntent=true)`、`RECORDER_STARTED`、`CLIENT_SILENCED`、`FAILURE` stage/exceptionを別々に記録します。`CLIENT_SILENCED`は`TRUE`、`FALSE`、`UNSUPPORTED`、`UNAVAILABLE`、`NOT_OBSERVED`を保持し、`TRUE`は`SERVICE_RESTARTED_CLIENT_SILENCED`に分類します。

`crash`、`am-kill` control、端末 UI の `task-manager-stop`、`force-stop`、`reboot` は別経路です。`signal` と `memory-pressure` は対象端末で明示的に利用できる凍結手順をそれぞれ `POC_SIGNAL_COMMAND` / `POC_MEMORY_PRESSURE_COMMAND` に指定した場合だけ実行します。LMK は3回の凍結手順で理由を証明できなければ `UNVERIFIED` とし、crash や signal を代用しません。各実行可能経路で3回の valid trial を行います。

## Signal review と negative control

終了操作前に finalized WAV のパターンを人間が確認し、positive preflight とします。negative control では同じ interval に信号を再生せず、対応 WAV に固定パターンがないことを確認します。tool は `afplay` 完了後に verdict を入力させ、positive は `CONFIRMED`、negative は `NOT_CONFIRMED` の記録がなければ終了観測へ進みません。negative の不検出は product failure ではなく control 成功です。emission、preflight review、measured review は frozen protocol hash、signal ID、asset hash を記録し、analyzer が WAV event を含めて一致を検証します。PCM chunk の frame range は recorder start 起点の delivered-frame cursor で記録し、`AUDIO_TIMESTAMP` の `TIMEBASE_BOOTTIME` anchor は read 境界と同一視しません。連続 anchor の slope residual、endpoint の extrapolation と freshness は AudioRecord buffer duration / frame count を上限として検証し、tolerance と uncertainty も evidence に保存します。anchor が欠落・不連続なら、人間が音を聞けても timed signal recovery の根拠にしません。

回収は app-generated UUID だけを受け付け、`adb exec-out run-as` から tool-created marker を持つ mode 0700 の canonical private host temp directory に直接展開します。全 git worktree と backup 対象 path は拒否します。process別JSONLの改行されていない不完全な最終行だけを無視し、非最終行や改行済みの不正JSONはtrialを無効にします。正常 Stop、Service / pending restart 不在、`active=false`、2回の file snapshot 安定、name / size / hash が一致する final pull の後だけ exact device session を削除します。

```bash
# 通知または表示中の Activity で Stop を押す
tools/sticky-audio-poc/trial.sh record-stop "$trial_root"
tools/sticky-audio-poc/trial.sh pull "$trial_root"
tools/sticky-audio-poc/trial.sh cleanup "$trial_root"
tools/sticky-audio-poc/trial.sh review "$trial_root" "$trial_root/device/<session-uuid>/<chunk>.wav" positive
```

`reboot`後にpersisted stateが`active=true`のままServiceだけ消えている場合、`record-stop`はfrozen protocolでActivityをobserverとして再表示します。表示されたStopを押すと、録音やforeground promotionを開始せずstale stateをinactive化して`USER_STOP`を残します。このobserver PIDは`cleanup-observer.tsv`へ別記録され、replacement PIDには使われません。

3回のreboot試行は、各回で新しい`prepare` → `launch` → Start → screen off → `baseline` → `preflight` → `terminate-observe ... reboot ...`を行います。観測終了後は各trial rootに対して`record-stop` → `pull` → `cleanup` → evidence-readyの場合だけ`review`を完了してから、次のtrialを新規sessionで開始します。

review verdict は `CONFIRMED`、`NOT_CONFIRMED`、`AMBIGUOUS` のいずれかです。exact device sessionを検証後に削除してもhost copyは保持されるため、そのhost copyを `afplay` で再生してから対話入力を受け付けます。verdict、signal ID、WAV name、review time、SHA-256 を同期記録した直後にmanaged raw WAVをすべて削除します。手動 copy、移動、media library / editor import、cloud sync は行いません。親 Issue へ sanitized result を転記した後、残る private trial directoryも明示削除します。

measured reviewは`RESTART_EVIDENCE_READY_FOR_REVIEW`に到達したtrialだけを受け付け、選択したWAVの`CHUNK_FINALIZED` PIDが専用artifactのreplacement PIDと一致することを検証します。preflight WAVやoriginal PIDのWAVはpost-restart verdictに使用できません。

## Result table template

実測前に値を埋めません。unknown interval は原因を推測せず `UNKNOWN_GAP` とします。

| path | attempt | termination established | observed exit reason | Service restart | recorder restart | evidence finalized | client silenced | human signal confirmation | host gap | timeout | outcome |
| --- | ---: | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| crash | 1 |  |  |  |  |  |  |  |  |  |  |

outcome は `TERMINATION_NOT_ESTABLISHED`、`SERVICE_NOT_OBSERVED_WITHIN_WINDOW`、`SERVICE_RESTARTED_RECORDER_FAILED`、`SERVICE_RESTARTED_CLIENT_SILENCED`、`SERVICE_RESTARTED_SIGNAL_NOT_CONFIRMED`、`SERVICE_RESTARTED_SIGNAL_CONFIRMED`、`AUDIO_EVIDENCE_NOT_FINALIZED`、`SIGNAL_REVIEW_AMBIGUOUS`、`HOST_OBSERVATION_LOST`、`UNKNOWN_GAP` を区別します。Task Manager Stop、force-stop、reboot は sticky restart を抑止し得る対照経路であり、成功する sticky restart を期待した経路へ読み替えません。

LMK / memory-pressure は同じ凍結済み手順を3回実行し、3回とも exact old PID death と観測された exit reason を結び付けられない場合は `UNVERIFIED` として表に残します。別の crash、signal、command 名から理由を補完しません。positive と negative control は別 session とし、各 session で `baseline` と `preflight` を実行します。
