# Zenz の推論バックエンド

> `ZenzBackend.xcframework` は AZKKC 専用のプライベートフレームワークです。単体利用や外部からの直接リンクはサポート対象外です。
> リリース間の C API・ABI 互換性は保証しません。AZKKC が指定する対応バイナリを使用してください。

AZKKC の Swift コードは、バージョン付き C ABI の関数テーブルを通じてモデルと推論コンテキストを操作します。現行の配布設定では C アダプターが既存の llama.cpp ライブラリを呼び出し、既存の SwiftPM 利用方法を維持します。

`ZenzBackend.xcframework` には同じ C アダプターと llama.cpp b4846 を組み込みます。配布対象は macOS（arm64、x86_64）、iOS 実機（arm64）、iOS Simulator（arm64、x86_64）です。スライス間で共通なのは C ABI です。各スライスのネイティブ実装は、プラットフォームごとに更新できます。iOS の `ZenzaiCPU` では CPU のみを推論に使います。

## ローカルでの確認

Xcode と CMake を用意し、AZKKC のルートで実行します。

```bash
Native/ZenzBackend/build-xcframework.sh Native/ZenzBackend/Artifacts
AZK_LOCAL_ZENZ_FRAMEWORK=1 swift build -c release --traits Zenzai
```

Xcode で利用側をビルドする場合も、ローカルの AZKKC を指定して `AZK_LOCAL_ZENZ_FRAMEWORK=1` を付けます。SwiftPM が対象プラットフォームのスライスを選び、Xcode がアプリに同梱して署名します。

## 配布への切り替え

1. `AZK_SIGN_IDENTITY` に配布用の署名 ID を指定して XCFramework を生成します。
2. 出力された ZIP を配布し、`Package.swift` の binary target に URL と出力された checksum を設定します。
3. 利用側の AZKKC 依存をそのリビジョンに更新します。

Linux・Windows では既存のシステムライブラリを C ABI 経由で使用します。
