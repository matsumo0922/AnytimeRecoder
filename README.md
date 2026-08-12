# AnytimeRecoder

`AnytimeRecoder` は Android と iOS を対象とする Kotlin Multiplatform プロジェクトです。
パッケージ名と application ID は `me.matsumo.recoder` です。

## iOS

iOS アプリは CocoaPods を使用せず、ローカル Swift Package `AnytimeRecoderShared` を通じて KMP の XCFramework を参照します。
次のコマンドは Debug XCFramework と Xcode project を生成します。

```shell
make generate
open iosApp/AnytimeRecoder.xcodeproj
```

Release XCFramework を参照する Xcode project は次のコマンドで生成します。

```shell
make generate KMP_CONFIGURATION=Release
```
