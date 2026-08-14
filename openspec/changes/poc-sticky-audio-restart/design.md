## Context

PoC は Android 実機上で、録音開始、継続、停止、保存音声の再生、sticky service 再生成後の録音復帰を手動確認するための debug-only アプリ画面である。

```text
launcher → PoC Activity → microphone foreground service → PCM WAV chunks
              ↑                         │
              └──── Start / Stop ───────┘
              └──── Play latest ──────── saved WAV
```

## Decisions

### 1. PoC は debug source set に隔離する

`StickyAudioPocActivity` を debug APK の launcher から直接開けるようにし、`StickyAudioPocService` は non-exported にする。release / billing variant と共通 Home UI には PoC の component と権限を含めない。

### 2. 端末操作だけで録音を確認できるようにする

Activity は microphone と notification の runtime permission を要求する。ユーザーが表示中の画面で Start を押した場合だけ microphone foreground service を開始する。Stop は Activity と ongoing notification の両方から実行できる。

保存済みの最新 finalized WAV は、Activity の Play latest から Android 標準の `MediaPlayer` で再生する。録音の開始、停止、再生に host script、adb、external storage を必要としない。

### 3. sticky 再生成に必要な状態だけを永続化する

Start 時に app が session UUID を生成し、active flag、`BOOT_COUNT`、開始時の単調時刻、最大録音時刻、最大 PCM bytes を `AtomicFile` で `noBackupFilesDir` に同期保存する。

通常の Start は固定録音設定を使う。OS 再生成で `intent == null` の場合は、active state が存在し、同じ boot で、録音時間と byte 上限内の場合だけ録音を再開する。条件を満たさない場合は `START_NOT_STICKY` で停止する。

### 4. AudioRecord を PCM WAV chunk として保存する

録音形式は `MediaRecorder.AudioSource.MIC`、mono、16 kHz、PCM 16-bit little-endian とし、10秒ごとの WAV chunk を作る。書き込み中は `.wav.part` とし、header と data size を確定して sync した後だけ `.wav` へ rename する。Stop 時は10秒未満の chunk も finalized WAV にする。

保存先は `noBackupFilesDir/sticky-audio-poc/<session UUID>/` とする。外部 storage permission と新しい codec dependency は追加しない。

### 5. 失敗時は録音状態を残さない

foreground promotion、保存先作成、`AudioRecord` 初期化、録音開始、書き込みのいずれかが失敗した場合は service の started state を落とし、active state を解除し、recorder と notification を解放する。

Stop は recorder の解放と service 停止を先に行い、file finalization や state 保存の失敗で録音継続状態を残さない。

## 実機での動作確認手順

### 録音して再生する

最初に、端末だけで録音と再生を確認する。

1. アプリ一覧から `Sticky audio restart PoC` を開く。
2. `Start` を押す。
3. 初回はマイクと通知の権限を許可する。
4. 権限を許可したあと、もう一度 `Start` を押す。
5. 画面に `active=true` と表示され、録音中の通知が出ることを確認する。
6. 端末のマイクへ向かって、10秒ほど話す。
7. 画面の `Stop` を押す。
8. 画面に `active=false` と表示されるまで少し待つ。
9. `Play latest` を押し、直前に話した音声が再生されることを確認する。

音声が再生されれば、権限取得、foreground service、録音、WAV 保存、停止、再生までの基本動作を確認できる。

### 通知から停止する

次に、録音中の通知から停止できることを確認する。

1. PoC 画面を開き、`Start` を押す。
2. 通知領域を開く。
3. 録音中の通知にある `Stop` を押す。
4. PoC 画面へ戻り、`active=false` になっていることを確認する。
5. `Play latest` を押し、停止するまでの音声が再生されることを確認する。

### sticky 再生成を確認する

sticky 再生成は、録音中の app process を Android が終了し、その後に Service を null Intent で再生成した場合だけ確認できる。

Android が録音中の process を終了したことを確認できた場合は、次の順に確認する。

1. 録音中の通知が再び表示されるまで待つ。
2. アプリ一覧から PoC 画面を開き直す。
3. 終了前と同じ session が `active=true` のまま表示されることを確認する。
4. マイクへ向かって10秒ほど話す。
5. `Stop` を押してから `Play latest` を押し、再生成後の音声が再生されることを確認する。

端末設定の `強制停止`、実行中アプリ画面の `停止`、端末の再起動は、この確認には使わない。
これらの操作では Android が sticky 再生成を抑止する場合があり、端末の再起動後は保存した `BOOT_COUNT` も一致しないためである。

この change は process を意図的に終了させるボタンや自動試験スクリプトを持たない。
そのため、基本動作の確認と sticky 再生成の確認は別の結果として記録する。

## Risks

- debug-only Activity の lifecycle は production UI と同一ではない。
- `START_STICKY` の再生成時刻や可否は OS と端末状態に依存する。
- `noBackupFilesDir` の録音は uninstall またはアプリデータ削除で失われる。
- PoC の成功は Android 全端末での復帰保証や store policy 適合を意味しない。
