# Nagamochi の推論バックエンド

Apple Silicon の macOS で、呼び出し側のアプリが Nagamochi を明示してかな漢字変換を実行できます。既存の Zenz 用とは別に、RWKV-7 対応の llama.cpp からビルドしたバックエンドを使います。

## ビルド

Xcode と CMake が使える環境で、リポジトリのルートから実行します。

```bash
Native/NagamochiBackend/build.sh /tmp/nagamochi-backend
```

生成された `libazk-nagamochi.dylib` をアプリの `Contents/Frameworks` に同梱し、アプリの署名手順に含めます。同じディレクトリに出力される `LLAMA-LICENSE` も配布物に含めてください。モデルの GGUF はアプリ側で用意します。

## AZKKC での選択

AZKKC の `Zenzai` または `ZenzaiCPU` trait を有効にし、解決済みのローカル URL を `ConvertRequestOptions.ZenzaiMode.nagamochi` に渡します。

```swift
let mode = ConvertRequestOptions.ZenzaiMode.nagamochi(
    weight: modelURL,
    backendLibrary: libraryURL,
    context: .init(leftSideContext: "次の会議では")
)
```

既存の `.on(weight:...)` は Zenz を選びます。Nagamochi では連続したトークンの再帰状態を再利用し、入力が分岐した場合は該当する系列を先頭から評価します。推論コンテキストはコンバーターが所有します。アプリ終了までコンバーターを保持する場合は、終了処理で `releaseZenzaiResources()` を呼んでください。

このライブラリは AZKKC 専用の内部実装です。呼び出し側は自身が同梱・署名した対応ライブラリを指定してください。リリース間の C API・ABI 互換性は保証しません。

## 訂正履歴

`nagamochi` の `correctionHistoryDirectory` にアプリのデータコンテナ内のディレクトリを指定すると、訂正の保存と検索が有効になります。

ユーザーが候補を訂正して確定したとき、選んだ `Candidate` を `recordNagamochiCorrection(_:replacing:options:)` に渡します。部分確定の場合は訂正された範囲の候補を渡します。元の候補も渡すと、表記が変わった辞書語を検索キーに追加します。

```swift
try converter.recordNagamochiCorrection(selected, replacing: previous, options: options)
```

変換時は AZKKC の辞書で確定した読みの区間を探し、左右の文脈と訂正順を使って状態を選びます。見つからない入力は空の状態から変換します。訂正履歴の書き込みと読み出しは `learningType` に従います。

保存先ではモデルとライブラリの組み合わせごとに最大256件の状態を保持します。状態はコンバーターを作り直した後も検索できます。モデルやライブラリを差し替えると別の履歴になります。`resetNagamochiCorrectionHistory(_:)` で指定したモデルの訂正履歴を削除できます。
