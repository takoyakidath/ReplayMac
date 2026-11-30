# ReplayMac Custom — セキュリティ監査レポート

| 項目 | 値 |
|---|---|
| 監査日 | 2026-11-30 |
| 対象コミット | `f41e072`（main、作業ツリーはクリーン） |
| 対象 | `Sources/`、`Resources/`、`Package.swift` / `Package.resolved`、`build-app.sh`、`scripts/install-dev.sh`、`.github/workflows/ci.yml`、`AppStore/project.yml` |
| 手法 | ソースの静的レビュー（全 Companion Server コードを精読、その他は危険 API の網羅 grep + 該当箇所の精読）、依存関係のピン検証、OSV 照会 |
| 状態 | Phase 1–8 完了。§1–§7 は修正前（`f41e072`）の監査結果、§9 以降は修正後の記録（未コミットの作業ツリー） |

---

## 1. サマリー

| 観点 | 結果 |
|---|---|
| 外部（インターネット）通信 | **あり — 1 件のみ**。直接配布ビルドで起動時に `https://api.github.com/repos/picccassso/ReplayMac/releases/latest` へ GET（アップデート確認）。`-DAPPSTORE` ビルドではコンパイル除外。 |
| 録画データの外部送信 | **なし**（ソース上）。録画・音声・カメラ映像を外部ホストに送るコードは存在しない。ただし Companion 機能を有効にすると、**LAN 内のペア済み端末へ録画クリップを平文 HTTP で配信する**（→ F-01）。 |
| テレメトリ / クラッシュレポート / 解析 SDK | **なし**。`telemetry_tick` は Companion への LAN 内状態通知で、外部送信ではない。 |
| 不要な権限 | 大きな過剰はない。ただし配布用途では `network.client`（更新確認専用）が不要になり得る。Accessibility 権限は要求していない（ホットキーは KeyboardShortcuts の Carbon ホットキー）。 |
| 不審な依存 | **なし**。直接依存 3 件 + 推移依存 1 件、すべて既知の公開リポジトリで、リビジョンハッシュ固定。 |
| 既知の脆弱性 | **なし**（OSV で 4 パッケージとも該当 0 件。照会形式が正しいことは既知脆弱パッケージ swift-nio で確認済み）。 |
| 動的実行・難読化・外部バイナリ実行 | **なし**（`Process`/`NSTask`/`posix_spawn`/`system`/`dlopen`/`NSAppleScript`/`JSContext`/`WKWebView` などはアプリコードに出現しない）。 |
| ハードコードされた秘密情報 | **なし**。 |
| 重大度 Critical | **0 件** |
| 重大度 High | **1 件**（F-01: Companion 通信が無暗号） |

**結論:** 通常の録画機能だけを使う限り、外部への送信は GitHub の更新確認のみ。リスクが集中しているのは、**既定 OFF の Companion Server** と **署名・Hardened Runtime なしの配布物**。Companion 機能に High の問題が残っているため、Companion を有効にした状態では「配布可能な完成版」とは判断しない。

---

## 2. 外部通信の一覧

| # | 通信先 | プロトコル | 方向 | 開始条件 | 送信データ | 受信データ | 該当箇所 |
|---|---|---|---|---|---|---|---|
| N-1 | `api.github.com`（上流リポジトリ `picccassso/ReplayMac`） | HTTPS (URLSession.shared) | 送信 | 直接配布ビルドの起動時に毎回（`#if !APPSTORE`） | `Accept`、`X-GitHub-Api-Version`、`User-Agent: ReplayMac` のヘッダ、送信元 IP。ユーザーデータ・録画は含まない | `tag_name`、`html_url` | `Sources/App/AppDelegate+Updates.swift:40-65`、呼び出し元 `Sources/App/AppDelegate.swift:253` |
| N-2 | LAN（全インターフェース）TCP 7375 | WebSocket（**TLS なし**） | 受信待ち | 設定で Companion を有効化したとき（既定 `false`: `AppSettings.swift:1110`） | ペアリング秘密鍵（初回のみ）、状態スナップショット（クリップ名・タグ・メモ、実行中アプリ名とアイコン、ディスプレイ名、音量、テーマ）、音声レベル、サムネイル | 操作コマンド（JSON、最大 64 KB） | `Sources/CompanionServer/CompanionServer.swift:144-195` |
| N-3 | LAN（全インターフェース）TCP 7376（使用中なら任意ポート） | HTTP/1.1（**TLS なし**） | 受信待ち | N-2 と同時に起動 | **クリップの MP4 本体**（トークン付き GET/HEAD、Range 対応） | HTTP リクエスト（ヘッダ最大 16 KB） | `Sources/CompanionServer/CompanionMediaServer.swift:256-296` |
| N-4 | mDNS / Bonjour `_replaymac._tcp` | マルチキャスト DNS | LAN へ広告 | N-2 と同時 | サービス名 = カスタム名、または **Mac のコンピュータ名**（例「◯◯の MacBook Air」）、TXT に `serverId`（UUID） | — | `CompanionServer.swift:168-173`、`701-707` |
| N-5 | SwiftPM 依存の取得（ビルド時のみ） | HTTPS (git) | 送信 | `swift build` で `.build` にキャッシュがないとき | — | 4 リポジトリ（ハッシュ固定） | `Package.swift`、`Package.resolved` |

- **DNS 問い合わせ**: 明示的なものはない。N-1 の名前解決と N-4 の mDNS のみ。
- **LAN と外部の区別**: N-2/N-3 は `NWListener` をポート番号だけで作っており、**インターフェースを制限していない**。そのため、Wi-Fi・有線・VPN（utun）・インターネット共有など、Mac のすべてのインターフェースで待ち受ける。グローバル IP が直接割り当てられた環境や VPN 上では LAN の外からも到達し得る（→ F-08）。
- **Apple フレームワークの暗黙的な通信**（OCSP、Gatekeeper、通知センターなど）はアプリコードの管理外で、**未確認**。

---

## 3. ファイル・OS アクセス

| 対象 | 実装 | 評価 |
|---|---|---|
| 録画の書き込み | 既定 `~/Movies/ReplayCap`（`assets.movies.read-write`）、または NSOpenPanel で選んだフォルダ（security-scoped bookmark: `OutputDirectoryAccess.swift:34,144,163`） | 妥当 |
| 削除 | ユーザー操作・Companion 操作によるクリップ削除はすべて `trashItem`（ゴミ箱へ移動）。`removeItem` は自アプリのセグメント（プレフィックス + `.mp4` + 通常ファイルの照合: `LongBufferRecorder.swift:1080-1092`）、ステージング用ディレクトリ、エクスポート用一時ディレクトリに限られる | 妥当。完全削除は自アプリが生成したファイルだけ |
| 一時ファイル | `temporaryDirectory/ReplayMacExport-<UUID>`（`ClipExportCoordinator.swift:198-200`）。sandbox コンテナ内で、UUID により名前は予測不能 | 妥当 |
| クリップのリネーム（Companion 経由を含む） | `/ \ : ? % * | " < >` と制御文字を除去、`.`/`..` を拒否、同じディレクトリ内に限定（`MainWindowState.swift:402-461`） | パストラバーサルなし |
| 外部動画を開く | `isFileURL`、シンボリックリンク解決、ディレクトリを除外、最大 8 件（`ExternalVideoOpenPolicy.swift`） | 妥当（AVFoundation による不正メディアのパースは OS 側の責任範囲） |
| Keychain | ペアリング秘密を汎用パスワード 1 件にまとめて保存（`PairingSecretStore.swift`）。Keychain への保存に失敗した場合は **UserDefaults に平文で退避**（→ F-05） | 概ね妥当 |
| 環境変数 | アプリコードでは取得していない | — |
| プロセス起動・シェル | アプリコードにはない。`build-app.sh` / `install-dev.sh` は開発者が手動で実行するスクリプト（`osascript`/`pkill`/`tccutil reset` は自アプリの bundle id に限定） | 妥当 |
| LaunchAgent/Daemon | なし | — |
| 自動起動 | `SMAppService.mainApp.register()`。オンボーディングと設定画面でユーザーが ON にしたときだけ（`SettingsView+General.swift:216`、`OnboardingView.swift:377`） | 妥当 |
| 自動更新 | **ない**（新しいバージョンの通知のみで、ダウンロードや実行はしない） | 妥当 |
| 権限昇格 | なし | — |
| Accessibility | 要求していない | — |
| Screen Recording | ScreenCaptureKit によるリプレイバッファ（本来の用途） | 用途と一致 |
| マイク | マイク収録（`audio-input`） | 用途と一致 |
| カメラ | Web カメラのオーバーレイ（設定で ON にしたときだけ） | 用途と一致 |
| ローカルネットワーク | Companion 用（`NSLocalNetworkUsageDescription`、`NSBonjourServices`） | 用途と一致 |

---

## 4. 依存関係

| パッケージ | 種別 | 固定バージョン | リビジョン（Package.resolved = checkout 一致を確認） | 供給元 | OSV | 用途 |
|---|---|---|---|---|---|---|
| swift-collections | 直接 | 1.4.1 | `6675bc0f…` | Apple 公式 | 0 件 | `DequeModule`（リングバッファ） |
| KeyboardShortcuts | 直接 | 3.1.0 | `772133d9…` | sindresorhus（著名な OSS メンテナ） | 0 件 | グローバルホットキー |
| Defaults | 直接 | 9.0.8 | `5bfac492…` | sindresorhus | 0 件 | UserDefaults ラッパ |
| swift-syntax | 推移（Defaults のマクロ） | 603.0.0 | `2b59c0c7…` | Swift 公式（swiftlang） | 0 件 | **ビルド時のみ**のコンパイラプラグイン。アプリ本体にはリンクされない |

- `.build/checkouts/*` の HEAD がすべて Package.resolved のリビジョンと一致し、ローカル改変もないことを確認した。
- `Package.swift` の指定は `from:`（メジャーバージョン内の更新を許可）。`Package.resolved` がコミットされているため、通常のビルドでは固定される。`swift package update` を実行すると更新される。
- 不要・不審な依存はない。
- 照会日: 2026-11-30。照会先: `api.osv.dev`（エコシステム `SwiftURL`）。**GitHub Advisory Database への直接照会はしていない**（OSV が GHSA を取り込んでいるため間接的にはカバー）。

---

## 5. macOS 固有のセキュリティ

| 項目 | 状態 |
|---|---|
| App Sandbox | 3 種類の entitlements すべてで有効 |
| Entitlements（直接配布用 `ReplayCap.dev.entitlements`） | sandbox、`screen-capture`、`audio-input`、`camera`、`assets.movies.read-write`、`files.user-selected.read-write`、`files.bookmarks.app-scope`、`network.client`（更新確認用）、`network.server`（Companion 用） |
| Entitlements（App Store 用） | dev から `network.client` と `assets.movies` を除いたもの |
| Hardened Runtime | `build-app.sh:221-224` で **署名 ID があるときだけ** `--options runtime` を付ける。**このマシンには有効な署名 ID が 0 件**（`security find-identity` で確認）なので、ad-hoc 署名かつ Hardened Runtime なしになる（→ F-03） |
| コード署名 | ad-hoc（`-`）になる見込み。Developer ID なし |
| Notarization | **不可**（Developer ID と Hardened Runtime が必要） |
| Gatekeeper | ad-hoc 署名の DMG は、ダウンロードすると隔離属性付きで初回起動がブロックされる |
| Privacy Manifest | `Resources/PrivacyInfo.xcprivacy` あり。トラッキングなし、収集データなし、Required Reason API（UserDefaults / SystemBootTime / FileTimestamp / DiskSpace）を宣言済み |
| Info.plist | 各 UsageDescription が実際の用途と一致。`ITSAppUsesNonExemptEncryption=false` |
| 常駐 | メニューバー常駐。ログイン時の起動はユーザーが選んだときだけ |

---

## 6. 発見事項

> リスク評価は、実際の到達可能性と影響に基づく。**Companion Server は既定で無効**なので、F-01・F-02・F-04・F-06・F-08 は、ユーザーが Companion を有効にしたときだけ成立する。

| ID | ファイル | 行番号 | 問題 | リスク | 悪用条件 | 修正案 | 確認方法 |
|---|---|---|---|---|---|---|---|
| **F-01** | `Sources/CompanionServer/CompanionServer.swift`<br>`Sources/CompanionServer/CompanionMediaServer.swift` | CS:152（`NWParameters(tls: nil, …)`）、CS:686-691（`pairingSecret` を送信）、CS:920-931（メディアトークンを送信）、MS:257（`NWParameters.tcp`） | **Companion の WebSocket とメディア HTTP が無暗号。** ①ペアリング承認時の 256-bit 秘密鍵、②状態スナップショット（クリップ名・メモ・実行中アプリ）、③メディアトークン、④**クリップの MP4 本体**がすべて平文で流れる。4 桁のペアリングコードは「どの端末か」を見分けるためのもので、通信路を認証しない（中継者もそのまま転送できる）。QR にも鍵のピンはない | **High** | Companion が有効で、攻撃者が同じネットワーク上で通信を盗聴できる（共有 Wi-Fi、WPA2-PSK の他利用者、ARP スプーフィングなど）。ペアリングの瞬間を盗聴すれば秘密鍵が手に入り、以後は正規端末として録画の開始・停止、クリップのゴミ箱移動、**クリップ動画の取得**ができる。クリップの取得時を盗聴すれば、画面録画そのものが漏れる | (a) `NWProtocolTLS` による TLS 化。自己署名証明書の鍵を Keychain で生成・保存し、**証明書フィンガープリントを QR / ペアリング応答に含めてピン留め**する。(b) 平文しか話せない旧クライアントのために、少なくとも「メディア配信を無効にする」設定を用意する。**注意: Companion のスマホアプリはこのリポジトリになく、TLS とピン留めには相手側の対応が必須**。スマホアプリを改修できない場合の現実的な代替は、メディア配信の既定 OFF と、リスクを明示する UI 警告 | パケットキャプチャ（`tcpdump -i en0 port 7375 or 7376`）で平文が見えないこと。ピン不一致の証明書で接続が拒否されることのユニットテスト |
| **F-02** | `Sources/CompanionServer/CompanionMediaServer.swift` | 322-341（接続数の上限なし）、343-378（ヘッダ受信のタイムアウトなし） | **メディア HTTP サーバーに接続数の上限がなく、ヘッダ受信のタイムアウトもない。** 認証前の任意の LAN ホストが無制限に TCP 接続を開いたまま放置できる（slowloris）。WebSocket 側には上限 16 本と 10 秒の認証期限があるのに、メディア側にはない | **Medium** | Companion が有効で、攻撃者が LAN 上にいる。認証は不要。プロセスのファイルディスクリプタが枯渇すると、録画・保存に影響し得る（**実際に FD が枯渇するかは未検証**） | 同時接続数の上限（例: 8）、ヘッダ受信の期限（例: 5 秒）、ストリーミングが停滞したときの期限を追加 | 9 本目の接続が即座に切断されること、ヘッダを送らない接続が期限後に切断されることのテスト |
| **F-03** | `build-app.sh` | 81（ad-hoc へのフォールバック）、221-224（Hardened Runtime は実署名時だけ）、237 | **署名 ID がないと ad-hoc 署名かつ Hardened Runtime なしでビルドされ、警告だけで処理が続く。** Hardened Runtime がないと `DYLD_INSERT_LIBRARIES` などのインジェクションやライブラリ検証の欠如が許され、同じユーザー権限で動く別のマルウェアが ReplayMac にコードを注入して、**ReplayMac に与えた画面収録・マイク・カメラの TCC 許可を流用できる**。Notarization も不可 | **Medium** | 同じユーザーで任意コードを実行できる攻撃者がいること（TCC の保護を迂回する横展開）。配布 DMG を受け取った第三者は、署名で改ざんを検知できない | ad-hoc でも `codesign --options runtime` を付ける（ad-hoc でも Hardened Runtime フラグは付与できる。ライブラリ検証は Team ID なしでも同梱 dylib を ad-hoc 署名すれば通る見込みで、**要検証**）。配布用には Developer ID 署名と notarytool による公証が必須で、その旨を明記する。`--deep` は非推奨なので内側から個別署名にする | `codesign -dv --verbose=4` の `flags=0x10002(adhoc,runtime)` を確認。`DYLD_INSERT_LIBRARIES` が無視されることを確認 |
| **F-04** | `Sources/CompanionServer/CompanionServer.swift` | 608-648（`beginPairing`）、611・660（cooldown は deviceId 単位） | **ペアリング要求のクールダウンが、攻撃者が自由に選べる deviceId 単位。** deviceId を変えれば、未認証の LAN ホストが Allow/Deny ダイアログを繰り返し最前面（`.floating`、全スペース）に表示できる。端末名も攻撃者が自由に決められるため、ユーザーの実機と同じ名前を名乗れる。誤ってクリックするのを防ぐのはペアリングコードの目視確認だけ | **Low** | Companion が有効で、LAN 上の攻撃者が、ゲーム中のユーザーの誤操作か油断を狙う。成功すれば F-01 と同じ完全な操作権限を得る | 送信元 IP 単位のクールダウン、ペアリング要求の全体レート制限（例: 1 分に 3 回）、連続拒否後はペアリングを一時停止、「新しい端末のペアリングを受け付ける」モード（数分だけ有効）を設ける | deviceId を変えた連続 hello でダイアログが抑止されることのテスト |
| **F-05** | `Sources/CompanionServer/CompanionPairingManager.swift` | 118-127（`saveSecrets` の UserDefaults フォールバック）、97-107 | **Keychain への保存に失敗すると、ペアリング秘密鍵を UserDefaults（plist）に平文で保存する。** sandbox コンテナ内の plist は同じユーザーのプロセスから読める可能性があり、読めればペア済み端末になりすませる | **Low** | Keychain エラーが起きる環境で、さらに同じユーザーでのローカル読み取りがあること | フォールバックをやめる（保存に失敗したら再ペアリングを求める）。続けるなら、少なくともフォールバック中は UI で警告する | Keychain エラーを注入したテストで UserDefaults に秘密が書かれないこと |
| **F-06** | `Sources/CompanionServer/CompanionServer.swift`<br>`Sources/CompanionServer/CompanionMediaServer.swift` | CS:396-405（`handleDeviceRevoked` はトークンを失効させない）、MS:128-191（トークンは端末に紐づかない） | **端末を失効させても、発行済みのメディアトークン（有効期限 15 分、ベアラー、何度でも使える）が有効なまま。** 接続先 IP や端末にも紐づかないため、漏れたトークン（F-01）は誰でも使える | **Low** | 失効直後の 15 分以内、またはトークンが盗聴されたとき | トークンに deviceId を記録し、失効時に `tokenStore` から削除する。TTL を短くする（例: 2 分）。可能なら発行先 IP と照合する | 失効後にトークンでの GET が 401 になることのテスト |
| **F-07** | `Sources/App/AppDelegate+Updates.swift`<br>`Sources/UI/MenuBar/StatusItemController.swift` | Upd:40-65、AppDelegate.swift:253、SIC:647 | **起動のたびに上流の GitHub API へ更新確認を行う（無効化する設定なし）。** このフォークは `takoyakidath/ReplayMac` なのに、確認先は上流の `picccassso` で、Custom ビルドとは無関係なリリースを通知する。返ってきた `html_url` はスキーム未検証のまま `NSWorkspace.open` に渡される | **Low** | 送信元 IP と起動のタイミングが GitHub に伝わる（プライバシー）。`html_url` の悪用は GitHub か TLS の侵害が前提 | Custom ビルドでは更新確認を削除（`-DAPPSTORE` と同じく除外）するか、既定 OFF の設定にする。削除するなら `network.client` entitlement も外す。残す場合は `html_url` が `https://github.com/` で始まることを検証 | ビルドしたバイナリに `api.github.com` の文字列がないこと（`strings`）。`codesign -d --entitlements -` に `network.client` がないこと |
| **F-08** | `Sources/CompanionServer/CompanionServer.swift`<br>`Sources/CompanionServer/CompanionMediaServer.swift` | CS:163、MS:270 | **待ち受けインターフェースを制限していない**（VPN・インターネット共有・グローバル IP を含む全インターフェース）。Bonjour でコンピュータ名を広告する | **Info** | Mac にグローバル IP が直接付いている、ファイアウォールが無効、などの環境に限る | `requiredInterfaceType` で Wi-Fi・有線に限定する、または接続元アドレスがプライベートアドレス帯か検証する。Bonjour 名の既定を汎用名にする | 非プライベート IP からの接続が拒否されることのテスト |
| **F-09** | 複数（例: `Sources/Save/LongBufferRecorder.swift:991,1001,1005,1064` など） | — | ファイルパス（ユーザー名を含む `/Users/<name>/…`）を `privacy: .public` で統合ログに出力している（パス出力 14 箇所、`.public` は全体で 146 箇所）。録画内容・秘密鍵・トークンのログ出力は**確認されなかった**（受信メッセージ本文も「ログしない」と明記: CS:420-422） | **Info** | sysdiagnose などでログを共有したとき、ユーザー名やフォルダ構成が含まれる | パスは `privacy: .private` にするか、ファイル名だけをログに出す | `log show --predicate 'subsystem == "com.replaycap"'` でフルパスが `<private>` になること |
| **F-10** | `.github/workflows/ci.yml` | 15 | `actions/checkout@v6` をタグで参照（SHA で固定していない）。CI はシークレットを使わず、リリース公開もしない | **Info** | アクションのタグが改ざんされた場合に CI が汚染される（配布物には影響しない） | コミット SHA で固定する | — |

### 確認できた良い実装（参考）

- ペアリング後の認証は、nonce に対する HMAC-SHA256 のチャレンジレスポンスで、定数時間で比較している（`CompanionAuth.swift:41-48`）。秘密鍵は 256-bit（CryptoKit）。
- WebSocket のメッセージ上限は 64 KB、同時接続は 16 本まで、認証期限は 10 秒。未認証の接続には `hello`/`auth_proof`/`ping` 以外を拒否する（`CompanionServer.swift:436-440`）。
- 古い接続を追い出すのは、新しい接続が認証を通過した後だけ（ID を知っているだけの攻撃者が正規端末を切断できない）。
- deviceId は印字可能な ASCII 128 文字まで、端末名は制御文字・双方向制御文字を除去して 40 文字に切り詰めている（`CompanionAuth.swift:55-88`）。
- クリップ操作は「最近のクリップ」一覧の ID でしか解決しないため、任意パスを指定できない。削除はゴミ箱への移動だけ。
- Allow ボタンには Return キーを割り当てていない（ゲーム中の誤承認を防止）。
- HTTP Range のパーサは複数範囲を拒否し、範囲外を 416 にしている。

---

## 7. 未確認の項目・監査できなかった範囲

| 項目 | 理由 |
|---|---|
| 実際の通信の観測（パケットキャプチャ、Little Snitch などでの接続先確認） | Phase 1 は静的監査のみ。修正後の Phase 5/7 で、ビルドしたアプリを実行して確認する予定 |
| Companion スマホアプリ（iOS/Android）の実装 | **このリポジトリに含まれていない**。TLS 対応・ピン留め・秘密鍵の保管方法はいずれも未確認 |
| F-02 の実際の影響（FD 枯渇で録画が止まるか） | 実行による検証はしていない |
| F-03 の ad-hoc + Hardened Runtime + 同梱 dylib の起動可否 | 実ビルドでの検証が必要 |
| Apple フレームワークの暗黙的な通信（OCSP、通知など） | アプリコードの管理外 |
| AVFoundation / VideoToolbox による不正な動画ファイルのパース | OS の責任範囲で、ファジングはしていない |
| GitHub Advisory Database への直接照会 | OSV 経由の間接照会のみ |
| 依存パッケージ本体のソースレビュー | ハッシュ固定と脆弱性 DB 照会のみ。コードは精読していない |
| `AppStore/ReplayCap.xcodeproj` の生成済み設定の詳細 | `project.yml` の entitlements 指定のみ確認。今回の対象は直接配布の DMG |
| UI モジュールの非セキュリティ部分（ClipLibrary などの全行） | 危険 API の grep と、パス・ファイル操作箇所の精読に限定 |

---

## 8. 修正計画（Phase 3 — 2026-11-30 承認済み: F-01 は B 案、F-02〜F-10 はすべて実施）

| 優先 | ID | 対応 | 既存機能への影響 |
|---|---|---|---|
| 1 | F-01 | **選択が必要（下記 A/B）** | A: スマホアプリ側の対応が必要。B: スマホでのクリップ再生がオプトインになる |
| 2 | F-03 | `build-app.sh` で ad-hoc でも `--options runtime` を付ける。`--deep` をやめて内側から個別に署名する。署名状態を明記して出力する | ad-hoc ビルドが起動しなくなる可能性がある（同梱 dylib のライブラリ検証）。実ビルドで検証し、起動しなければ元に戻して理由を記録する |
| 3 | F-02 | メディアサーバーに接続数の上限（8）、ヘッダ受信の期限（5 秒）を追加 | スマホでの同時再生が 8 本を超えると拒否される（実用上の影響はないと見込む） |
| 4 | F-07 | Custom ビルドでは更新確認を削除し、`network.client` を dev entitlements から外す | 上流のリリース通知が出なくなる（フォークでは元々不適切な通知） |
| 5 | F-04 | ペアリング要求の全体レート制限と、送信元 IP 単位のクールダウンを追加 | 正規の再ペアリングが短時間に何度も失敗するとしばらく待たされる |
| 6 | F-06 | 端末の失効時にメディアトークンを削除。TTL を 15 分から 5 分へ短縮 | 長い動画を 5 分以上かけて Range 再生すると、トークンを再取得する必要がある（スマホアプリの挙動は**未確認**のため、TTL 変更は保守的にする） |
| 7 | F-05 | UserDefaults への平文フォールバックを廃止 | Keychain エラー時にペア済み端末の再ペアリングが必要になる |
| 8 | F-08 | 接続元がプライベート / リンクローカルのアドレスか検証 | VPN 越しの接続はできなくなる |
| 9 | F-09 | パスのログを `.private` に変更 | なし |
| 10 | F-10 | CI のアクションを SHA で固定 | なし |

**F-01 の選択肢:**
- **A. TLS 化と証明書ピン留め**（根本的な対策）: Mac 側は実装可能。ただし、**このリポジトリにないスマホアプリが TLS とピン留めに対応しない限り、Companion は接続できなくなる**。
- **B. 緩和策**（スマホアプリの改修不要）: メディア配信（クリップ本体の平文送信）を既定 OFF にして設定でオプトインにする。Companion 設定に「通信は暗号化されません。信頼できるネットワークでのみ使用してください」と明示する。ペアリングは 5 分間だけ受け付けるモードにする。**秘密鍵の平文送信そのものは残る**ため、F-01 は High のまま「未解決」と記録する。

Phase 6（省電力最適化）以降は、上記の修正が承認・完了した後に着手する。

---

## 9. 修正内容（Phase 4）

| ID | 対応 | 変更ファイル |
|---|---|---|
| F-01（B 案: 緩和策） | ① **クリップ配信をオプトイン化**: `companionClipStreamingEnabled`（既定 `false`）。OFF の間は HTTP メディアサーバー自体を起動せず（ポート 7376 は閉じたまま）、`request_clip_media` にはエラーを返す。② **新規ペアリングを Mac 側の操作で開く 5 分間だけ受け付ける**（「Allow New Device」ボタン、サーバーを有効にしたとき、QR を表示したとき）。ペア済み端末の再接続は影響を受けない。③ 設定画面に「通信は暗号化されない」旨の警告を表示 | `CompanionServer.swift`、`CompanionSettingsView.swift`、`AppSettings.swift`、`AppDelegate+CompanionServer.swift` |
| F-02 | メディアサーバーに同時接続数の上限（8 本）と、ヘッダ受信の期限（5 秒）を追加 | `CompanionMediaServer.swift` |
| F-03 | ad-hoc 署名でも `--options runtime` を必ず付与し、署名に `runtime` フラグがなければビルドを失敗させる。`--deep` 署名を廃止。最後に署名状態を明示的に出力する | `build-app.sh` |
| F-04 | 新しいペアリングプロンプトはネットワーク全体で 60 秒に 3 回まで。拒否・タイムアウト時のクールダウンを、deviceId に加えて**送信元 IP にも**適用 | `CompanionServer.swift` |
| F-05 | 秘密鍵を UserDefaults に平文で退避する処理を削除。旧バージョンが残した平文コピーは、移行に成功したかどうかに関係なく削除する | `CompanionPairingManager.swift` |
| F-06 | メディアトークンに deviceId を記録し、端末の失効時に削除。TTL を 15 分から 5 分に短縮。乱数のフォールバックを `SystemRandomNumberGenerator` と明示 | `CompanionMediaServer.swift`、`CompanionServer.swift` |
| F-07 | 更新確認は `-DREPLAYMAC_UPSTREAM_UPDATES` を付けたときだけコンパイルされるようにした（既定のビルドには含まれない）。`network.client` entitlement を削除。`html_url` は `https://github.com/` 以外を開かない | `AppDelegate+Updates.swift`、`StatusItemController.swift`、`ReplayCap.dev.entitlements` |
| F-08 | WebSocket・メディアの両サーバーで、接続元がループバック、RFC1918 プライベート、リンクローカル、IPv6 ULA のいずれかでなければ切断する。100.64/10（CGNAT・一部 VPN）も拒否 | `CompanionNetworkPolicy.swift`（新規） |
| F-09 | ファイルパスのログ出力 14 箇所を `privacy: .private` に変更 | `LongBufferRecorder.swift`、`ClipSaver.swift`、`ClipMetadata.swift` |
| F-10 | `actions/checkout` をコミット SHA `d23441a4…`（v6.1.0）で固定 | `.github/workflows/ci.yml` |

**既存機能への影響:** スマホでのクリップ再生・ダウンロードには、設定で「Stream clips to paired devices」を ON にする必要がある。新しい端末のペアリングには「Allow New Device」（または QR の表示）が必要。ペア済み端末の再接続、操作、状態表示、サムネイルはこれまでどおり動く（Companion のテスト 84 件で確認）。

## 10. 修正後の再監査（Phase 5）

| 観点 | 修正前 | 修正後 | 確認方法 |
|---|---|---|---|
| 外部（インターネット）通信 | `api.github.com` へ起動のたびに 1 回 | **なし** | ビルドしたバイナリの `strings` に URL が 0 件。実行中の `lsof -i` でソケットなし（Companion OFF 時） |
| entitlements | 9 件（`network.client` を含む） | **8 件**（`network.client` を削除し、追加はなし） | DMG 内のアプリに対して `codesign -d --entitlements -` |
| Hardened Runtime | なし（ad-hoc のとき） | **あり**（`flags=0x10002(adhoc,runtime)`） | `codesign -dv` |
| Companion のポート（既定 OFF） | ON にすると 7375 と 7376 を両方開く | ON にしても 7375 のみ。7376 はクリップ配信を ON にしたときだけ | `testClipMediaIsRefusedAndPortClosedWhenStreamingIsOff` |
| 未承認の LAN ホストによるプロンプトの連続表示 | 無制限（deviceId を変えれば回避できた） | Mac 側でペアリングを開いた 5 分間に限り、60 秒に 3 回まで。IP 単位のクールダウンあり | `testPairingPromptsAreRateLimitedAcrossDeviceIds`、`testDenialCooldownAppliesToTheAddressNotJustTheDeviceId`、`testNewDeviceIsRefusedWhilePairingWindowIsClosed` |
| メディアサーバーの DoS | 接続数の上限・期限なし | 8 本まで、ヘッダ受信は 5 秒以内 | `testMediaServerDropsIdleConnectionsAndCapsConcurrency` |
| 失効した端末のトークン | 最大 15 分間有効 | 失効と同時に無効。TTL は 5 分 | `testRevokingDeviceInvalidatesItsMediaTokens`、`testRevokeFromPairingManagerReachesTheMediaServer` |
| 平文の秘密鍵 | Keychain エラー時に UserDefaults へ保存 | 保存しない（旧データも削除） | `testFailedStoreWriteNeverLeavesSecretsInUserDefaults` |
| LAN 外のアドレスからの接続 | 受け付けていた | 拒否 | `testNetworkPolicyAcceptsOnlyLocalAddresses` |
| 依存関係 | 4 件・既知の脆弱性 0 | 変更なし（追加の依存なし。IOKit は OS のフレームワーク） | `Package.resolved` に差分なし |
| 新しいプロセス起動・動的読み込み | なし | なし（プロセス起動はベンチマークテスト内の `pgrep` のみで、アプリ本体には含まれない） | grep |

**新しく生じた懸念（再監査で確認した点）:**
- 当初、メディアサーバーのヘッダ期限を `DispatchWorkItem` で実装したところ、Swift 6 のアクター分離チェックによるトラップ（SIGTRAP）が起きた。テストで検出し、MainActor の `Task` に置き換えて解消した。新規コードと関連テストは Thread Sanitizer で 114 件を実行し、警告 0。
- ペアリング窓が開いている 5 分間は、LAN 上の攻撃者がレート上限（3 回）を使い切って、正規のペアリングを最大 1 分程度遅らせることができる（可用性のみ。Low 未満）。

### 残存リスク（未解決）

| ID | 状態 | 内容 |
|---|---|---|
| **F-01** | **High のまま未解決** | ペアリング秘密鍵、状態スナップショット、サムネイル、（クリップ配信を ON にしたときの）クリップ本体は、依然として**平文**で流れる。緩和策によって、露出するのは「ユーザーが開いた 5 分間のペアリング」と「ユーザーが ON にしたクリップ配信」に限られるが、根本的な解決には TLS と証明書のピン留め（Companion スマホアプリ側の対応が必須）が必要。公衆 Wi-Fi など他人のいるネットワークでは、F-08 の対策（プライベートアドレスの判定）は効かない |
| F-03 | 一部未解決 | Hardened Runtime は有効になったが、**Developer ID 署名と公証はされていない**（このマシンに署名 ID がない）。配布先では Gatekeeper にブロックされ、改ざんを署名で検証できない |
| F-02 | 一部 | ストリーミング中に停滞した接続（ヘッダ受信後）の期限はない。上限 8 本があるので影響は限定的 |

## 11. 省電力最適化（Phase 6）— MacBook Air 13" M2（Mac14,2）

### 実装内容

| 項目 | 内容 |
|---|---|
| 電源連動モード | `PowerMonitor`（IOKit の `IOPSNotificationCreateRunLoopSource`、`NSProcessInfoPowerStateDidChange`、`thermalStateDidChangeNotification`）。**ポーリングなし**で、電源の状態が変わったときだけ再評価する |
| 既定値 | バッテリー駆動かつ放電中: **30% 以下 → Power Saver、15% 以下 → Ultra Power Saver**。**充電中・電源アダプタ接続中 → 通常**。追加の規則として、macOS の低電力モードが ON なら最低でも Saver、熱圧が serious/critical なら Saver（ファンレス対策） |
| 設定 | General → Power に「Save power on battery automatically」（ON/OFF）と、2 つのしきい値のステッパーを追加。現在のモードも表示 |
| Saver | 30 fps 以下、ビットレート ×0.7、高さ 1440 以下、`MaximizePowerEfficiency` |
| Ultra | 24 fps 以下、ビットレート ×0.5、高さ 1080 以下、`MaximizePowerEfficiency` |
| 録画中の切り替え | fps は `SCStream.updateConfiguration` で、ビットレートと省電力設定は既存の VTCompressionSession のプロパティを変更して、**リプレイバッファを消さずにその場で反映**する。解像度の上限はセッションの作り直し（＝バッファ消去）が必要なため、**次回キャプチャ開始時**から適用 |
| ハードウェアエンコード | `EnableHardwareAcceleratedVideoEncoder` を明示（Require ではないため、非対応環境でも録画は続く）。起動時に `UsingHardwareAcceleratedVideoEncoder` をログに出力。テストで HEVC と H.264 が両方ともハードウェアで動いていることを確認 |
| リプレイバッファのメモリ上限 | 既存の `memoryCapMB` とメモリ圧力ポリシーをそのまま使う。モードによるビットレート低下で、バッファの使用量も比例して減る（例: 30 秒 × 25 Mbps ≈ 94 MB → Saver で約 66 MB、Ultra で約 47 MB） |
| インスタントリプレイ | どのモードでもキャプチャは止めない（仕様どおり） |

### 計測（2026-11-30、この M2 Air、バッテリー駆動、2 回計測）

`REPLAYMAC_POWER_BENCH=1 swift test --filter EncoderPowerTests/testPowerBenchmark` を使用。合成した 4:2:0 フレームを実時間のペースで 8 秒間エンコードし、テストプロセスと `VTEncoderXPCService` の CPU 時間・CPU エネルギーを `proc_pid_rusage` で計測した。

| ケース | 出力フレーム | 出力 Mbit/s | CPU ms/秒（1 回目 / 2 回目） | CPU mW（1 回目 / 2 回目） |
|---|---|---|---|---|
| HEVC 通常 2560×1664@60 25 Mbps（**最適化前**） | 480/480 | 22.7 | 86.4 / 79.4 | 8.6 / 8.0 |
| HEVC 通常 + MaximizePowerEfficiency | 480/480 | 22.7 | 73.8 / 81.1 | 7.9 / 8.7 |
| HEVC Saver 2214×1440@30 17.5 Mbps | 240/240 | 16.8 | 52.3 / 48.6 | 4.6 / 4.6 |
| HEVC Ultra 1662×1080@24 12.5 Mbps | 192/192 | 12.1 | 37.1 / 39.0 | 5.3 / 4.1 |
| H.264 通常（最適化前） | **120/480** | 24.0 | 67.6 / 74.2 | 8.8 / 8.2 |
| H.264 Saver | **66/240** | 14.5 | 64.1 / 51.3 | 5.3 / 7.0 |
| H.264 Ultra | **89/192** | 11.2 | 50.1 / 52.7 | 6.8 / 6.1 |

**読み取れること:**
- HEVC では、Saver で CPU 時間が約 **-40%**、CPU エネルギーが約 **-45%**、Ultra でそれぞれ約 **-50%**。出力ビットレート（＝メモリとディスクへの書き込み）は -26% / -47%。**フレーム落ちは 0**。
- `MaximizePowerEfficiency` 単独の効果は、CPU 側では誤差の範囲だった。この設定はメディアエンジン側に効くもので、その電力は計測できていない（下記）。
- **HEVC と H.264 の比較:** CPU 側のコストはほぼ同じ。一方、H.264（低遅延レートコントロール）は、この合成入力で**入力フレームの 25〜46% しか出力しなかった**。ハードウェア指定を外しても同じだったため、**今回の変更とは無関係に以前からある挙動**。実際の画面キャプチャで同様に起きるかは**未確認**。HEVC は全フレームを出力し、同じビットレートで画質も高いため、**M2 Air では HEVC（既定）を推奨**する。

**計測できなかったもの（未確認）:** GPU・メディアエンジンの消費電力（`powermetrics` に root が必要）、アプリ全体でのバッテリー消費量、実際の画面キャプチャ時のフレーム落ち（このビルドに画面収録の権限がないため。§12 参照）、長時間の熱挙動。

## 12. テスト結果（Phase 7）

| テスト | 結果 |
|---|---|
| `swift build`（debug） | ✅ 成功 |
| `./build-app.sh`（release、universal arm64+x86_64） | ✅ 成功。`codesign --verify --deep --strict` も通過 |
| 型チェック | ✅（Swift 6 のコンパイルで兼ねる。新規のエラー・警告なし） |
| ユニット・結合テスト `swift test` | ✅ **582 件中 0 件失敗**（1 件はスキップ: 必要時にだけ実行するベンチマーク）。修正前のベースラインは 556 件中 0 件失敗。追加 26 件 = セキュリティ 11、省電力ポリシー 10、エンコーダ 5（うち 1 件がベンチマーク） |
| Thread Sanitizer（Encoder / Companion / Power、114 件） | ✅ 警告 0 |
| 省電力ベンチマーク | ✅ 2 回実行（§11） |
| 起動テスト（ad-hoc + Hardened Runtime） | ✅ 起動して常駐。dyld やライブラリ検証のエラーなし |
| 権限の確認 | ✅ entitlements 8 件、`network.client` なし |
| 通信先の確認 | ✅ 起動中のプロセスにネットワークソケットなし（`lsof -i`）。バイナリに URL 文字列なし |
| 省電力モードの実機動作 | ✅ サンドボックス内で IOKit から電源情報を取得できることを確認（「battery=47% onBattery=true notifications=true」）。macOS の低電力モードが ON だったため、ポリシーどおり Saver に入った。しきい値の判定はユニットテスト 10 件で確認 |
| メモリリーク（`leaks`、起動後のアイドル時） | ⚠️ 286 件・14 KB を検出。すべて macOS 側の XPC 接続（`LNDaemonApplicationInterface`）に由来し、アプリのコードではない。物理フットプリントは 37 MB。**録画中の長時間リーク推移は未確認** |
| 録画テスト・リプレイ保存テスト・音声録音テスト（実機キャプチャ） | ❌ **未実施**。新しい ad-hoc ビルドには画面収録の TCC 許可がなく、ログに `SCStreamErrorDomain -3801 "The user declined TCCs"` が出る。許可にはユーザーによるシステム設定での操作が必要。保存パイプライン・音声同期・リングバッファは既存のテスト（SavePipelineTests、AVSyncHarness、AudioTests、RingBufferTests）が通過しているが、**実際の画面での確認ではない** |
| 長時間動作テスト | ❌ **未実施**（上記の権限の理由による） |
| App Store 用 Xcode プロジェクト（`AppStore/ReplayCap.xcodeproj`） | ❌ **未ビルド**。生成済みの pbxproj はソースファイルを明示的に列挙しているため、新規の `Sources/App/AppDelegate+PowerMode.swift` が含まれていない。`xcodegen generate --spec AppStore/project.yml` で再生成する必要がある（このマシンには xcodegen がない）。今回の DMG は SwiftPM の `build-app.sh` で作成しており、影響はない |

## 13. 配布物（Phase 8）

| 項目 | 結果 |
|---|---|
| 保存先 | `~/Downloads/ReplayMac-Custom.dmg`（新規作成。既存ファイルはなく、`mv -n` で上書きを防止） |
| サイズ / SHA-256 | 11,041,781 bytes / `f1fecad75f1d6c9e104d3ee9f3686f9e88cb85ee0135d6fb6e21dfd6423d65d9` |
| `hdiutil verify` | VALID |
| マウントして確認した内容 | `ReplayMac.app`（com.replaymac.app 2.4.0、x86_64 + arm64）と `Applications → /Applications` のシンボリックリンク |
| アプリの署名 | **ad-hoc**、Hardened Runtime あり（`flags=0x10002(adhoc,runtime)`）、TeamIdentifier なし。`codesign --verify --deep --strict` は通過 |
| Developer ID 署名 | **なし**（このマシンに有効な署名 ID が 0 件） |
| Notarization | **なし**（`stapler validate`: ticket なし） |
| Gatekeeper（`spctl --assess`） | **rejected**。ダウンロードした場合、初回起動時にユーザーによる明示的な許可が必要 |
| DMG 自体の署名 | なし |

## 14. 結論

- 外部への通信はゼロになった。録画データを外部へ送る経路もない。権限は 1 つ減り、依存関係に既知の脆弱性はない。
- **Companion 機能（既定 OFF）には、通信が無暗号という High の問題（F-01）が残っている**。また、配布物は Developer ID 署名・公証がされていない。したがって、**第三者に配布する「完成版」とは判断しない**。自分のマシンで Companion を OFF のまま使う、または信頼できるネットワーク／USB だけで使う範囲であれば、残るリスクは限定的。
- 完成版にするために必要なこと: ① Companion の TLS 化と証明書ピン留め（スマホアプリ側の改修を含む）、② Developer ID 署名と `notarytool` による公証、③ 画面収録の許可を与えたうえでの、実機での録画・保存・長時間テスト。
