## Why

GitHub Issue #2 の製品設計へ進む前に、Android 実機上で microphone foreground service による録音と `START_STICKY` 再生成を確認する。

PoC は開発者が端末を通常操作して試せることを優先し、host script や自動試験器具を前提にしない。

## What Changes

- Android debug build に、launcher から開ける PoC 画面を追加する。
- 画面から microphone 権限を許可し、録音の Start、Stop、最新 WAV の再生を行えるようにする。
- microphone foreground service が PCM WAV chunk を端末内へ保存し、`START_STICKY` の null intent 再生成時は保存済み active state から録音を再開する。
- PoC は Android platform API と既存依存だけで実装する。

### Non-goals

- host script、adb による自動試験、既知信号の自動判定、試験結果の自動回収を実装しない。
- production 用の segment、database、quota、自動削除、期間ロック、export を設計しない。
- KMP common code、iOS、全 API level、全 OEM、24時間連続稼働を対象にしない。

## Impact

- 変更対象は `androidApp` の debug source set と PoC の OpenSpec に限定する。
- release / billing variant と既存の KMP UI は変更しない。
- 新しい runtime dependency は追加しない。

## Delivery

設計 PR `design/sticky-restart-poc` の上に、実装 PR `feat/sticky-restart-poc` を積む。
