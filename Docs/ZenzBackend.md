# Zenz の推論バックエンド

> `ZenzBackend.xcframework` は AZKKC 専用のプライベートフレームワークです。単体利用や外部からの直接リンクはサポート対象外です。
> リリース間の C API・ABI 互換性は保証しません。AZKKC が指定する対応バイナリを使用してください。

AZKKC の Swift コードは、バージョン付き C ABI の関数テーブルを通じてモデルと推論コンテキストを操作します。macOS・iOS で `Zenzai` または `ZenzaiCPU` を有効にすると、SwiftPM が `Package.swift` に固定された配布版を取得します。

`ZenzBackend.xcframework` には同じ C アダプターと llama.cpp b4846 を組み込みます。ビルド対象は macOS（arm64、x86_64）、iOS・tvOS・visionOS の実機（arm64）と Simulator（arm64、x86_64）です。スライス間で共通なのは C ABI です。各スライスのネイティブ実装は、プラットフォームごとに更新できます。iOS の `ZenzaiCPU` では CPU のみを推論に使います。

## ローカルでの確認

Xcode の macOS・iOS・tvOS・visionOS SDK と CMake 3.28 以上を用意し、AZKKC のルートで実行します。

```bash
Native/ZenzBackend/build-xcframework.sh Native/ZenzBackend/Artifacts
AZK_LOCAL_ZENZ_FRAMEWORK=1 swift build -c release --traits Zenzai
```

Xcode で利用側をビルドする場合も、ローカルの AZKKC を指定して `AZK_LOCAL_ZENZ_FRAMEWORK=1` を付けます。SwiftPM が対象プラットフォームのスライスを選び、Xcode がアプリに同梱して署名します。

tvOS・visionOS では、この設定で新しいフレームワークを試せます。追加スライスを含む配布版が公開されたら、`Package.swift` の URL とチェックサムを更新し、両プラットフォームを配布版の対象に加えます。

配布版の更新方法は [ZenzBackend の配布](ZenzBackendRelease.md) を参照してください。

Linux・Windows では既存のシステムライブラリを C ABI 経由で使用します。
