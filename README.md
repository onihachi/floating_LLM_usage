# LLM Usage Float

Claude Code と Codex の現在の使用量（レート制限の消費率）と、そのリセットまでの残り時間を
macOS のデスクトップ上に **半透明の小さなガジェット** として常時表示するアプリです。

> **English:** A tiny macOS menu-bar app that shows your Claude Code and Codex rate-limit usage
> (5-hour / 7-day windows, time until reset) in a translucent desktop widget. It reads the OAuth
> tokens that the `claude` and `codex` CLIs already store on your Mac and calls the same usage
> endpoints the CLIs use. Build from source with `./build.sh install` (Xcode Command Line Tools
> required). The README is in Japanese; the menu items are in Japanese too.

```
┌──────────────────────────────────┐
│ ● Claude Code  Max               │
│  › 5時間  ▂▂▂░░░ 13%  あと4時間27分 │
│  › 7日間  ▂▂▂▂░░ 21%   あと1日9時間 │
│ ──────────────────────────────── │
│ ● Codex  Pro Lite                │
│  › 7日間  ▂▂▂▂░░ 23%  あと4日20時間 │
│ ↻ 更新 18:32                   ⚙ │
└──────────────────────────────────┘
```

- 既定ではデスクトップ上（他のウィンドウの下）に固定して全スペースで表示。ウィンドウをクリックすると通常のウィンドウのように前面に出て、他のウィンドウやデスクトップをクリックする（または他のアプリに切り替える）と元の最背面に戻ります。メニューの「表示モード」で「デスクトップに固定 / 通常のウィンドウ / 常に最前面」を切り替え可能。ドラッグで自由に移動（位置は記憶されます）
- 各枠は既定で 1 行のコンパクト表示（ラベル・短いバー・使用率・残り時間）。行をクリックすると詳細（フルバー + リセット時刻）に展開でき、状態は記憶されます
- 不透明度（50〜100%）と更新間隔（1〜30分）を右クリック / メニューバーから変更
- メニューバーにも「C 42% · X 13%」のように 5 時間枠の使用率を表示
- Dock にはアイコンを出さないメニューバー常駐アプリ

## 注意事項（公開版をお使いの方へ）

- 使用量の取得に使う API（Claude: `api.anthropic.com/api/oauth/usage`、Codex: `chatgpt.com/backend-api/wham/usage`）は
  **どちらも非公式・未ドキュメント**です。予告なく仕様が変わり、表示できなくなる可能性があります。
- アプリは Claude Code / Codex CLI がローカルに保存している **OAuth トークンを読み取ります**（macOS キーチェーンと
  `~/.claude` / `~/.codex` 配下）。キーチェーンは Claude Code CLI 自身と同じく `/usr/bin/security` コマンド経由で読むため、
  macOS の許可ダイアログは通常出ません（＝インストールした時点で読み取りに同意したものとして動きます）。トークンは上記の公式ドメインへの使用量取得にのみ使い、それ以外には送信・保存しません。
  コードは `Sources/LLMUsageFloat/ClaudeProvider.swift` と `CodexProvider.swift` で確認できます。
- アプリ自身はトークンを書き換えません。Claude のトークン（寿命は約 8 時間）が期限切れのときは、裏で `claude -p /cost` を実行して CLI 自身に更新させてから読み直します（モデルは呼ばないので使用量は消費しません。自動実行は 10 分に 1 回まで。「今すぐ更新」を押したときは即実行します）。Codex は期限切れ表示が出たら `codex` を一度起動してください。
- 動作確認環境: macOS 26/27、Apple Silicon、Claude Code 2.1.x、Codex CLI 0.159。他の環境での動作は未確認です。
- ライセンス: MIT。自己責任でご利用ください。

## Claude Code に任せてインストールする

Claude Code を使っている方は、次をそのまま貼り付ければクローンからインストールまで任せられます。

```
https://github.com/onihachi/floating_LLM_usage をクローンして、README の手順どおり
./build.sh install でビルドし、~/Applications/LLMUsageFloat.app を起動して。
Xcode Command Line Tools が無ければ先に入れて。途中で macOS のダイアログ
（CLT のインストールなど）が出たら、私が押すので教えて。
```

人が押す必要があるのは、Command Line Tools のインストール確認だけです。
起動後、メニュー「Claude にログイン…」からアプリ専用の Claude Code ログインを作成してください。

## 動作要件

- macOS 13 Ventura 以降
- Xcode Command Line Tools（`xcode-select --install`）または Xcode
- Claude Code CLI をインストール済み。メニュー「Claude にログイン…」で Terminal を開き、`CLAUDE_CONFIG_DIR="$HOME/Library/Application Support/LLMUsageFloat/claude-config" claude auth login` を実行してアプリ専用のログインを作成します。Claude デスクトップアプリが共有の `Claude Code-credentials` キーチェーン項目を空のトークンで上書きすることがあるためです。ターミナル CLI の既存ログインもフォールバックとして使います。
- Codex CLI に ChatGPT アカウントでログイン済み（`codex login`）

## ビルド・インストール・起動

```bash
./build.sh install
```

ビルドして `~/Applications/LLMUsageFloat.app` に入れます（古いものは置き換えられます）。ビルドだけ行いたい場合は `./build.sh`（`build/LLMUsageFloat.app` を生成）、デバッグビルドは `./build.sh debug` です。

起動は次のいずれかで行います。

- Finder で `~/Applications` を開いて `LLMUsageFloat` をダブルクリック
- Spotlight（⌘Space）で「LLMUsageFloat」を検索して起動
- ターミナルで `open ~/Applications/LLMUsageFloat.app`

起動すると Dock には出ず、**メニューバー右上にゲージアイコン**が出ます。ウィンドウは既定でデスクトップ（他のウィンドウの下）に表示されるので、他のアプリを開いていると隠れて見えません。macOS の「デスクトップを表示」（F11）か、メニューバーのアイコン → 表示モード → 常に最前面 で確認できます。

ログイン時に自動起動したい場合は、システム設定 → 一般 → ログイン項目と機能拡張 → 「+」で `~/Applications/LLMUsageFloat.app` を追加してください。

終了はメニューバーのアイコン → 終了です。

### キーチェーンの許可ダイアログについて

通常、許可ダイアログやパスワード入力は**出ません**。アプリは Claude Code CLI と同じ `/usr/bin/security` コマンドで
キーチェーン項目を読みます。この項目は CLI が同じコマンドで作ったものなので、追加の許可は要りません。

`/usr/bin/security` を起動できなかった場合だけ、アプリが直接キーチェーンを読むフォールバックに切り替わり、
**「LLMUsageFloat がキーチェーン "Claude Code-credentials" を使用しようとしています」** というダイアログ（ログインパスワードの入力）が出ます。
このフォールバックでは「常に許可」を選んでも、時間が経ったり Claude Code がトークンを書き換えたりすると再び聞かれます
（自己署名証明書で署名しても解消しないことを確認しています）。頻繁に出る場合は `--dump` の出力で
`via security tool` の行が `unavailable` になっていないか確認してください。

## 仕組み

| サービス | 認証情報の取得元 | 使用量の取得元 |
| --- | --- | --- |
| Claude Code | アプリ専用ディレクトリの macOS キーチェーン `Claude Code-credentials-<hash>` → ターミナル CLI の同項目 → `Claude Code-credentials` → `~/.claude/.credentials.json` の順に探索（hash は設定ディレクトリの SHA-256 先頭 8 桁） | `GET https://api.anthropic.com/api/oauth/usage`（Claude Code の `/usage` が使うエンドポイント） |
| Codex | `~/.codex/auth.json`（`CODEX_HOME` 対応） | `GET https://chatgpt.com/backend-api/wham/usage`（Codex の `/status` が使うエンドポイント）。一時的なネットワークエラー以外の失敗時は `~/.codex/sessions/**/*.jsonl` に記録された直近の `rate_limits` にフォールバック |

- 5 時間 / 7 日間などの枠は、レスポンスの `limit_window_seconds` から判定します（モデル別の追加制限 `additional_rate_limits` も表示）。Claude 側で未知のキー（内部コードネーム）の枠が返ってきても表示しません。
- どちらも公式ドキュメント化されていないエンドポイントのため、仕様変更で表示できなくなる可能性があります。その場合はウィンドウ内にエラー理由を表示し、前回取得した値は保持します。
- オフライン中は最後の値を保持し、15 秒後から最大 5 分の間隔で再試行し、ネットワーク復帰時に更新します。
- Claude の usage エンドポイントはレート制限が厳しめなので、既定の更新間隔は 5 分です。
- アプリ自身はトークンをリフレッシュしません（CLI 側の認証状態を壊さないため）。Claude のアクセストークン（約 8 時間）が期限切れになったら、そのログインの設定ディレクトリで `claude -p /cost --safe-mode --no-session-persistence --strict-mcp-config --mcp-config '{"mcpServers":{}}'` を自動実行し、CLI に更新させます（`~/.local/bin` / Homebrew / PATH から `claude` を探します。別の場所にある場合は環境変数 `LLMUSAGEFLOAT_CLAUDE_PATH` で指定できます。`/cost` はローカルコマンドなのでモデルは呼びません。`--safe-mode` でフック・プラグイン・MCP・CLAUDE.md は読み込みません。所要約 2 秒）。CLI が `--safe-mode` を知らない古い版で `unknown option` エラーを返したときだけ、このオプションなしで 1 回再実行します（その場合はユーザー設定のフックが動くことがあります）。更新に失敗したときは 10 分経過後の次の更新タイミングに再試行します。Codex は期限切れ表示が出たら `codex` を一度起動してください。

## 常駐時の負荷

アイドル時の CPU は 0.0%、メモリは約 27 MB です（M1 Max / macOS 27 で実測）。常駐中の処理は次のとおりです。

1. 更新間隔（既定 5 分）ごとに HTTPS GET を 2 本（Claude / Codex）
2. 画面の「あと◯分」を更新するための、30 秒ごとの軽い再描画
3. 半透明背景のウィンドウ合成（GPU を使いますが、ごく軽微です）

- Claude のトークンが切れたとき（約 8 時間ごと）だけ、`claude` CLI を約 2 秒起動します。
- Codex の API が失敗したときだけ、`~/.codex/sessions` の新しい 5 ファイルの末尾を読みます。
- ネットワーク通信は更新時以外ありません。
- 更新間隔を 10〜30 分にすれば、さらに下がります。

## 構成

```
Package.swift                    SwiftPM マニフェスト（macOS 13+）
build.sh                         ビルドして build/LLMUsageFloat.app を生成
Resources/Info.plist             LSUIElement=true（Dock 非表示）
Sources/LLMUsageFloat/
  App.swift                      エントリポイント
  AppDelegate.swift              パネル・メニューバー・タイマー
  FloatingPanel.swift            半透明の NSPanel（表示モードでウィンドウレベルを切替）
  UsageView.swift                SwiftUI の表示部分
  UsageStore.swift               取得状態の管理
  ClaudeProvider.swift           Claude Code の認証情報読み取りと usage 取得
  CodexProvider.swift            Codex の認証情報読み取り・usage 取得・ログフォールバック
  Settings.swift                 不透明度・更新間隔などの永続化
  Models.swift                   データ型と JSON / 表示用ヘルパー
  Diagnostics.swift              --dump 診断モード
```

## トラブルシューティング

- **Claude の使用量が取得できない**: メニュー「Claude にログイン…」を選んでください。Terminal でアプリ専用ディレクトリにログインします。メニューが使えない場合は、上記の `CLAUDE_CONFIG_DIR=... claude auth login` コマンドを Terminal で実行してください。
- **取得できない原因を調べたい**: `./build/LLMUsageFloat.app/Contents/MacOS/LLMUsageFloat --dump` を実行すると、認証情報の探索結果と使用量 API の生レスポンスをターミナルに表示します（トークンは表示しません）。`--dump --refresh` にすると、アプリが使うトークン更新コマンドも実際に実行して結果を表示します（CLI が起動し、期限切れならトークンが更新されます）。
- **ログインし直した直後**: メニューからの専用ログインは完了を最長 10 分間監視し、自動更新します。手動でログインした場合は「今すぐ更新」を押してください。
- **トークン更新の履歴を見たい**: `/usr/bin/log show --last 1d --predicate 'subsystem == "dev.local.llmusagefloat"'`（zsh では `log` が組み込みコマンドと衝突するのでフルパスで） で、期限切れの検出と CLI による更新の成否が見られます。
- **「Codex の認証情報が見つかりません」**: `codex login` を実行してください。API キーのみでのログインでは使用量は取得できません。
- **「レート制限中」**: Claude の usage エンドポイント側の制限です。更新間隔を長めにしてください。
- **ウィンドウが見当たらない / 画面外に行った**: メニューバーのゲージアイコン → 「ウィンドウを表示」、または「位置」→ 右上 などで画面の四隅に戻せます。
- **前面に出すクリックでは行が開閉しない**: 最背面にあるウィンドウを前面に出す最初のクリックは、通常の macOS ウィンドウと同じく「前面に出すだけ」です。行の開閉は前面に出たあとのクリックで行います。
- **ウィンドウを動かしたい**: ボタン以外の場所（タイトルやバーの上）をドラッグします。「デスクトップに固定」中は他のウィンドウに覆われていると掴めないので、「デスクトップを表示」(F11) で露出させてからドラッグするか、「位置」メニューを使ってください。
- **「デスクトップに固定」だと他のアプリに隠れて見えない**: 他のウィンドウの下に表示される仕様です。macOS の「デスクトップを表示」（F11 / トラックパッドで親指と 3 本指を広げる）で表示するか、メニューバーのゲージアイコン → 「表示モード」で切り替えてください。
