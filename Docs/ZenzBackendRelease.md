# ZenzBackend の配布

`ZenzBackend.xcframework` は AZKKC 内部用です。対応する AZKKC のリビジョンと組み合わせて使用します。

## GitHub Actions

リポジトリの Actions secrets に、配布用の Apple 署名証明書と秘密鍵を含む PKCS #12 の Base64 形式を `ZENZ_SIGNING_P12_BASE64`、パスワードを `ZENZ_SIGNING_P12_PASSWORD` として登録します。

Actions の **Release ZenzBackend** を `main` から実行し、未使用のリリース番号を入力します。ワークフローは macOS と、iOS・tvOS・visionOS の実機および Simulator 向けの成果物を署名し、`zenz-backend-v1` のような専用リリースに ZIP を公開します。公開した ZIP の URL とチェックサムはワークフローのサマリーに出力されます。

配布バイナリを更新するときは新しいリリース番号を使い、サマリーの URL とチェックサムを SwiftPM の binary target に反映します。

## ローカルで署名する場合

Xcode の macOS・iOS・tvOS・visionOS SDK と CMake 3.28 以上を用意し、AZKKC のルートで実行します。

```bash
AZK_SIGN_IDENTITY="<キーチェーンの署名ID>" \
    Native/ZenzBackend/build-xcframework.sh /tmp/zenz-backend
Native/ZenzBackend/verify-xcframework.sh /tmp/zenz-backend/ZenzBackend.xcframework.zip
swift package compute-checksum /tmp/zenz-backend/ZenzBackend.xcframework.zip
```
