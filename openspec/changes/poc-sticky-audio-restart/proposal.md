## Why

GitHub Issue #2 で、ユーザー操作により開始した microphone foreground service が process 終了後に OS から sticky 再生成されたとき、service だけでなく実音声も復帰するかを製品設計前に確認する。（ユーザー確認済み）

この挙動を未検証のまま production の録音・保存設計へ進むと、自動復帰を前提にした設計全体を作り直す可能性がある。

## What Changes

- Android debug build に限定した操作画面、microphone foreground service、`AudioRecord` による10秒 WAV chunk 保存を追加する。（agent 仮決め）
- `START_STICKY` と null intent の再生成経路を観測し、service 復帰と実音声復帰を分けて判定する。（ユーザー確認済み）
- 端末内 JSON Lines と host 側の試行記録に、単調時刻、PID、終了手段、終了理由、録音状態、既知信号の人間確認結果を残す。（ユーザー確認済み）
- crash、signal、LMK、`am kill`、Task Manager Stop、force stop、reboot を別経路として、固定条件で各3回試行する。LMK は成立手順を3回試しても終了理由を証明できなければ `UNVERIFIED` で完了し、別の kill を LMK の代用にしない。（ユーザー確認済み）
- 保存済み WAV の既知信号は自動 threshold で合否判定せず、人間の確認結果を試行記録へ残す。（ユーザー確認済み）
- 端末側に protocol の最大録音時刻と最大 PCM bytes を保存して host 喪失時も fail-closed で停止し、host へ回収した raw WAV は判定と hash / result 記録の直後に削除する。（ユーザー確認済み）
- measured trial は clean source commit、built APK SHA-256、installed base APK SHA-256、package version を一致確認した artifact だけで開始する。（agent 仮決め）
- AVD は実装 smoke test に限定し、PoC の実音声判断には物理 Pixel 系端末を必須とする。（ユーザー確認済み）
- Android platform API と既存依存だけを使い、production 用の抽象化や永続化基盤は追加しない。検証には Kotlin toolchain と同じ version の test-only `kotlin-test` だけを許可する。（agent 仮決め）

### Non-goals

- production 用の録音 backend、segment、SQLite、quota、自動削除、期間ロック、再生・export を設計しない。
- KMP common code、iOS、API level / OEM の全マトリクス、24時間連続稼働を対象にしない。
- PoC の結果を、そのまま製品保証または store policy 適合の証明として扱わない。

## Capabilities

### New Capabilities

- `sticky-audio-restart-observation`: sticky service 再生成前後の process、service、microphone 実音声 coverage を再現可能な手順で記録し、人間が保存音声を判定する PoC capability。

### Modified Capabilities

なし。

## Impact

- 対象は `androidApp` の debug source set と PoC 実行用の host script / 手順に限定する。（agent 仮決め）
- debug manifest に録音・FGS 権限、PoC Activity、microphone FGS を追加する。
- 新しい production / runtime library、production API、保存 schema、既存 KMP module の変更は発生させない。（agent 仮決め）

## Delivery

この change は、設計を独立して確認した後に同じ契約へ実装を積む Stack で配送する。（ユーザー確認済み）

| Layer | Branch | Scope |
| --- | --- | --- |
| PR-proposal | `design/sticky-restart-poc` | OpenSpec 初期化、proposal、delta spec、design、tasks |
| PR-implementation | `feat/sticky-restart-poc` | tasks 1.1〜4.3 の debug-only PoC、試験器具、検証記録 |
| PR-archive | `chore/archive-sticky-restart-poc` | G1〜G4 成立後の spec 同期と change archive |

proposal と実装はレビュー観点が異なり、実装はこの delta spec に依存するため Stack とする。一方、Android 側と host 側は同じ試行契約を同時に満たす一つの実験器具なので、実装 PR をさらに分割しない。（agent 仮決め）

## Issue #2 Trace

| Issue #2 完了条件 | Delta spec |
| --- | --- |
| AC1: ユーザー操作で FGS と `AudioRecord` を開始 | Recording starts from an informed user action |
| AC2: `START_STICKY` と null intent 再生成 | Sticky recreation does not depend on a delivered Intent |
| AC3: 録音中通知と Stop | Recording starts from an informed user action |
| AC4: WAV chunk と観測ログ | Audio evidence is stored as inspectable WAV chunks / Observations remain correlatable across process death |
| AC5: 既知信号と negative control | Actual audio recovery is proven with a known signal / Known-signal emissions have independent timing evidence |
| AC6: 終了成立、終了理由、service、実音声を分離 | Recorder state and platform failures are explicit / Process termination is established independently from the requested command |
| AC7: 固定 window、初期化、各経路3回 | Trials use a repeatable protocol。LMK は成立手順を3回試し、証明不能なら `UNVERIFIED` とする |
| AC8: 経路別結果を親 Issue #1 へ報告 | Trial output supports the parent product decision / Product evidence requires a physical Pixel-class device |
| AC9: 製品の自動復帰方針を判断 | Trial output supports the parent product decision |
