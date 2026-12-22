# 参考にしたツールと、このアプリで決めたこと

2026年12月22日に、公開されている説明ページと利用者の感想を読んでまとめたものです。文章はすべて書き直しています。ほかのアプリのコード・画面・文章・アイコンは使っていません。

## 似ているツール

| ツール | 更新情報の集め方 | 特徴 | 弱いところ | 値段 | 動作条件 |
|---|---|---|---|---|---|
| [Updatest](https://updatest.app/) | Homebrew、App Store、Sparkle、Electron、GitHub、自分で足した更新元 | 一覧に現在の版と新しい版が並ぶ。Homebrewへの引き継ぎができる | pip・npm・フォルダ置きの記載がない | 無料。利用者から集めた版の情報は年12.99ドル | macOS 15以上 |
| [Floodtide](https://nektony.com/reviews/new-updater-floodtide) | Sparkle、Homebrew、GitHub、Electron、App Store、独自の一覧 | 不自然な版の上がり方を止める仕組み、1つ前に戻す機能 | 既定でアプリの一覧を送る(設定で止められる) | 10.99ポンド(3台)。調べるだけなら無料 | macOS 13以上 |
| [Version Tracker](https://alternativeto.net/software/version-tracker/about/) | Homebrew、App Store、npm、pip、Cargo、Dockerなど48種類 | 開発用のパッケージまで見られる | 更新の実行は有料 | 調べるだけなら無料。年19.90ユーロ、買い切り49.90ユーロ | macOS 15以上 |
| [Latest](https://github.com/mangerlahn/Latest) | App StoreとSparkle | ソースが公開されている | 見る先が2種類だけ | 無料 | 不明 |
| [Cork](https://github.com/buresdv/Cork) | Homebrewだけ | 自分で入れたものと、一緒に入った部品を分けて見せる | Homebrew以外は見ない | 組み立て済みは25ユーロ | macOS 13以上 |

## 利用者の不満から学んだこと

[TidBITSの掲示板](https://talk.tidbits.com/t/updatest-received-a-big-update-today/34396)と[MacUpdaterの代わりを探す記事](https://tidbits.com/2026/01/09/macupdater-shuts-down-leaving-users-searching-for-alternatives/)から。

| 不満 | このアプリでの対応 |
|---|---|
| もう最新なのに「更新あり」と出る | Homebrewの記録ではなく、アプリ本体の版と比べる。番号の付け方が違うときは「比べられない」と出す |
| 更新があるものを見つけるまでの手順が多い | 一覧の一番上に「更新あり」を並べ、件数を左に出す |
| 興味のない更新がずっと残る | 「この版は飛ばす」と「今後は無視する」を分けて用意する |
| ベータ版をすすめられる | Sparkleの別チャンネルと、GitHubのプレリリースは見ない |
| 更新したはずなのに変わっていない | 更新のあとに入っている版を読み直し、変わっていなければそう出す |

## 情報の取り方

| 知りたいこと | 取り方 | 参考 |
|---|---|---|
| アプリの名前・版 | アプリの中の `Info.plist` | |
| 発行元 | `codesign -dv` に出る署名の名義 | `man codesign` |
| Sparkleの更新 | アプリに書かれた更新フィードのXML | [Sparkleの説明](https://sparkle-project.org/documentation/publishing/) |
| Electronの更新 | `app-update.yml` と `latest-mac.yml` | [electron-builderの説明](https://www.electron.build/docs/features/auto-update) |
| App Storeの更新 | Appleの検索サービス(1分に約20回まで) | [Appleの説明](https://performance-partners.apple.com/search-api) |
| Homebrewの一覧と更新 | `brew info --json=v2 --installed` | [Querying Brew](https://docs.brew.sh/Querying-Brew) |
| 更新元のないアプリ | Homebrewの公開一覧と、名前・バンドルIDで照らし合わせる | [公開一覧の説明](https://formulae.brew.sh/docs/api/) |
| GitHubの更新 | 公開版(Release)。1時間に60回までなので、超えたときは公開ページから読む | [回数制限の説明](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api) |
| npmの更新 | 入っている `package.json` とnpmの登録情報 | |
| Pythonの更新 | 入っている `*.dist-info` とPyPI | [記録の決まり](https://packaging.python.org/specifications/recording-installed-packages/)、[PyPIの説明](https://docs.pypi.org/api/json/) |
| gitのフォルダ | 取得元が返すコミットとタグの一覧。GitHub以外でも使え、回数制限を受けない | [gitの通信の説明](https://git-scm.com/docs/gitprotocol-http) |
| 単体のコマンドの版 | インストーラの記録(`pkgutil`)、Goのコマンドに書き込まれた情報、頼まれたときだけ `--version` | |
| Rust・Ruby・Go・python.org | crates.io、RubyGems、Goの公開一覧、python.orgの配布情報 | |
| macOSの更新 | `softwareupdate -l` | |

## 更新のしかたで決めたこと

- 動かすコマンドを必ず先に見せ、押したときだけ動かします。
- 開いているアプリは、はじめは更新の対象から外します。
- アプリの中身を自分で差し替えることはせず、Homebrewやnpmなど、入れたときと同じ道具に任せます。
- 管理者のパスワードは受け取りません。必要なときはターミナルに渡します。

## IntelのMacで気をつけること

Homebrewは2026年9月からIntelのMacを正式なサポートの対象から外し、2027年9月以降は動かなくする予定です([Homebrewの説明](https://docs.brew.sh/Support-Tiers))。このアプリはHomebrewがなくても動くようにしています。
