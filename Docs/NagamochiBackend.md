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

`correctionHistoryDirectory` にアプリのデータコンテナ内の保存先を指定すると、Desktop 試用版の案2と同じ履歴を使えます。ホストは通常確定と訂正確定を実際の確定順で渡します。部分確定に対応する場合は、読みと表記を訂正された範囲に合わせます。

```swift
try converter.recordNagamochiHistory([
    .confirmation(surface: "案内を確認しました。"),
    .correction(reading: "カタガク", surface: "型学"),
], options: options)
```

明示的な候補訂正を1件だけ記録する場合は `recordNagamochiCorrection(_:replacing:options:)` も使えます。通常確定を含めた時系列は `recordNagamochiHistory(_:options:correctionTerms:)` で渡してください。長い訂正の一部を検索に使うときは、訂正のインデックスに対応する `correctionTerms` にその部分の読みと表記を指定できます。読み書きは `learningType` に従います。

変換時は AZKKC の辞書で候補の読みと表記を照合し、文書のまとまり、左右の文脈、訂正位置でチェックポイントを選びます。チェックポイントが見つからないときは、通常確定も取り込んだ直近の状態（Last）を使います。チェックポイントが退避済みなら、永続化した訂正辞書で見つけた表記を再生できます。ユーザ辞書の該当語も一時的に再生し、学習済みの訂正を優先します。

- `searchCorrectionCheckpoints: false` でチェックポイント検索を止め、Last を使えます。
- `useUserDictionaryHistory: false` でユーザ辞書の一時再生を止められます。

検索用の状態は最大256件を参照順で管理し、直近8件をメモリにキャッシュします。対応する Nagamochi v1 の状態はブロック単位の INT4（AZK4 v1）で保存します。Last はネイティブ精度のまま `state.bin` に保存します。Desktop 試用版と同じ GGUF を使い、試用版の履歴ディレクトリを指定すると、対応する `state.bin`、`checkpoints/`、`learned-corrections/` を読み込めます。書き込みは1つのコンバーターに集約してください。`resetNagamochiCorrectionHistory(_:)` で指定したモデルの履歴を消去できます。
