# simple-ai-chat.nvim — 全体仕様

プラグイン全体の確定仕様。ここに全機能の要点を網羅し、機能ごとの詳細は同じディレクトリの `*-spec.md` にリンクする。

## 目次

- [概要](#概要) / [アーキテクチャ](#アーキテクチャ) / [ディレクトリ構成](#ディレクトリ構成) / [依存関係](#依存関係)
- [UI 仕様](#ui-仕様) / [キーマップ](#キーマップ) / [セットアップ](#セットアップ)
- [コンテキスト仕様](#コンテキスト仕様) / [スティッキーコンテキスト](#スティッキーコンテキスト)
- [スラッシュコマンド](#スラッシュコマンド)（`/retry` / `/compact` / `/model` / `/skills` / `/workflow` を含む）
- [スキル](#スキル) / [ワークフロー](#ワークフロー) / [フック](#フック通常チャット限定) / [差分適用仕様](#差分適用仕様)
- [system プロンプト](#system-プロンプト) / [プロバイダー切り替え](#プロバイダー切り替え) / [Deno スクリプト仕様](#deno-スクリプト仕様)
- [機能別仕様の索引](#機能別仕様の索引) / [未対応（スコープ外）](#未対応スコープ外)

---

## 概要

Neovim 上で動作する AI チャットプラグイン。
UI・キーマップ・コンテキスト収集・差分適用・外部コマンド実行は Lua で実装し、Anthropic API との通信だけを Deno スクリプトが担当する。
外部 Neovim プラグイン依存なし（スタンドアロン）。

---

## アーキテクチャ

```
Neovim (Lua)
  │
  ├── UI管理（チャットウィンドウ、差分表示）
  ├── キーマップ・コマンド
  ├── コンテキスト収集（@buf / @file / @cmd / @tree / @grep など）
  └── jobstart() で Deno プロセスを起動
          │ stdin:  JSON（model, system, messages, max_tokens）
          │ stdout: delta テキスト + 終端 \n[DONE]\n
          │ stderr: エラー / USAGE 行
          ▼
       Deno スクリプト
          └── Anthropic API (@anthropic-ai/sdk) でストリーミング
```

- Deno プロセスはリクエストごとに起動・終了する（都度起動方式）。常駐しない。
- 会話履歴・要約・スティッキー・workflow の HUD / 再開状態などの状態は Lua 側だけが保持する。
- Deno は `deno run --allow-net=<host> --allow-env <deno_script>` で起動する。`<host>` は通常 `api.anthropic.com`、`providers` にマッチした場合はその `base_url` のホスト。
- 外部コマンド（`@cmd` の `sh -c`、`@tree` / `@grep:` の git / grep）の実行は Lua 側だけで行う。AI の応答に含まれるコマンドの自動実行（tool use）はしない。必要なときは AI がユーザーに `@cmd` / `@tree` / `@grep:` の添付を依頼する。
- Lua 側から HTTP を直接叩かない。Anthropic SDK は Deno 側でのみ使う。
- 送信ガード：通常送信・`/retry`・`/compact`・`/workflow` は、実行中のジョブ（`state.job_id`）・workflow・`@` の展開（`state.expansion`）がある間は受け付けない（入力もクリアしない）。

---

## ディレクトリ構成

```
plugin/
  ai-chat.lua          # エントリポイント（ユーザーコマンド・グローバルキーマップ登録）
lua/
  ai-chat/
    init.lua           # setup() とモジュール公開 API
    chat.lua           # チャットウィンドウ管理・送信・状態管理
    claude_md.lua      # CLAUDE.md の読み込みと @import 展開
    commands.lua       # スラッシュコマンド
    completion.lua     # 入力ペインの補完（omnifunc）
    diff.lua           # 差分適用ロジック
    context.lua        # コンテキスト収集
    job.lua            # Deno プロセス管理
    hooks.lua          # .claude/settings.json のフック実行（UserPromptSubmit / Stop）
    skills.lua         # スキルの探索・索引・本文読み込み
    workflow.lua       # /workflow の実行
    health.lua         # :checkhealth ai-chat（環境の確認）
doc/
  ai-chat.txt          # :help ai-chat
deno/
  main.ts              # Deno エントリポイント
  api.ts               # Anthropic API クライアント
  deno.json            # タスク定義（run / fmt / lint / test）
test/lua/              # Lua 側のテスト（自前ランナー。`*_test.lua`）
.claude/docs/          # 仕様（このファイルと機能別 spec）
```

---

## 依存関係

- **Neovim** >= 0.9
- **Deno** >= 1.40（PATH に通っていること）
- **Anthropic API キー**（環境変数 `ANTHROPIC_API_KEY`。`providers` にマッチしたモデルでは、その `api_key_env` の環境変数）
- Neovim プラグイン依存：**なし**

---

## UI 仕様

### レイアウト

- 左側に縦分割でチャットウィンドウが開く（デフォルト幅: 40%、入力ペインの高さ: 5 行）
- チャットウィンドウは上部（出力）・下部（入力）の 2 ペイン構成。別バッファ
- 入力ペインは `winfixheight` で高さを固定する。quickfix や他の分割の開閉、`<C-w>=` では `input_height` から変わらない（`:resize` などの手動変更はできる）

```
┌──────────────────┬─────────────────┐
│  [AI Chat]       │                 │
│  > こんにちは    │   編集バッファ    │
│  ...応答...      │                 │
│──────────────────│                 │
│  入力欄          │                 │
└──────────────────┴─────────────────┘
```

- 出力バッファ：`filetype=ai-chat`、Markdown シンタックス（`set syntax=markdown`）、`nomodifiable`。出力は**追記のみ**
- 入力バッファ：`filetype=ai-chat-input`
- チャットを開く直前にフォーカスしていたウィンドウ（編集バッファ）を記憶し、`@buf` / `@diag` / 差分適用の対象にする

### 出力ペインの表示

| 表示 | 内容 |
|---|---|
| `**You**:` | 送信したプロンプト原文（`@` 展開前）。`/retry` では `**You** (retry):` / `**You** (retry, edited):` |
| `**<model>**:` | 応答のモデル名ヘッダ。以降に応答をストリーミング追記 |
| `─── $ <command>` … `───` | `@cmd` の出力ブロック（`@tree` / `@grep:` は `─── <token>` … `───`）。送信プロンプトの直後、モデル名ヘッダの前 |
| スピナー | 応答待ち（`応答待ち...`）→ 生成中（`生成中...`）。workflow では `<step名>: ` を前置 |
| `--- usage: input=... [cached_read=...] [cached_write=...] output=... ---` | 応答ごとの usage |
| `[ERROR] <message>` | エラー（API エラー、Deno 起動失敗、コマンドの引数エラーなど） |
| `--- cleared ---` / `--- model: <name> ---` / `--- system: <text> ---` | `/clear` / `/model` / `/system` の結果 |

### 入力ペインの上部表示

入力ペインの `winbar` にスティッキーを常時表示する（`📌 @buf @diag`。無いときは `📌 (none)`）。編集不可。

### 出力ペインの winbar

`/workflow` の進捗 HUD を表示する（[ワークフロー](#ワークフロー)参照）。入力ペインの winbar とは独立。

---

## キーマップ

### グローバル

| キー | 動作 |
|---|---|
| `<leader>ac` | チャットを開く / フォーカス切り替え |
| `<leader>aq` | チャットを非表示にする（セッション・バッファは保持） |
| `<leader>ac`（ビジュアルモード） | 選択範囲（文字単位）を `@sel` に記録してチャットを開く |

ユーザーコマンド：`:AiChatOpen`（開く / 非表示から復元）/ `:AiChatClose`（非表示）/ `:AiChatToggle`（開く、非表示なら復元、開いていればペイン間のフォーカス切り替え）/ `:[range]AiChatSel`（範囲の行を `@sel` に記録して開く）。

- `:AiChatSel` は**行単位**。`:` の範囲は行番号しか持たないため。範囲を省略したらカーソル行を使う。既定のビジュアルモードのキーマップは文字単位の選択を保つため、このコマンドには置き換えない。
- 非表示は入出力ウィンドウだけを閉じ、バッファ・セッション状態（履歴・スティッキー・要約・モデル上書き・`/system`・入力中の下書き・プロンプト履歴・workflow の HUD / 再開状態）・実行中のジョブを保持する。非表示中も応答・workflow は出力バッファへ継続し、完了時に `vim.notify`（INFO）で 1 回知らせる。
- 復元は生きているセッションの既存バッファを、現在のタブに新規オープンと同じレイアウトで再アタッチする。状態やスティッキーの読み込みはやり直さない。
- セッションを破棄するのは `/quit`（または非表示中にバッファが失われた後の新規オープン）。詳細は [hide-restore-spec.md](hide-restore-spec.md)。

既定のグローバルキーマップは、プラグイン読み込み前に `vim.g.ai_chat_default_keymaps = 0` を設定すると生成しない（未設定または 0 以外なら生成する）。ユーザーコマンドは設定に関係なく常に作られる。`setup()` にキーマップ用のオプションはない。

### チャットウィンドウ内（出力ペイン）

| キー | 動作 |
|---|---|
| `i` | 入力ペインにフォーカス |
| `ga` | カーソル下のコードブロックを差分適用 |
| `gA` | すべてのコードブロックを差分適用（workflow 後は適用候補の範囲だけ） |
| `gH` | カーソル下のブロックの SEARCH/REPLACE ペアを 1 つずつ確認して適用 |
| `gy` | カーソル下のコードブロックをヤンク |
| `]]` / `[[` | 次 / 前のコードブロックへジャンプ |
| `gp` | カーソル下の `@` トークンをスティッキーに追加 |
| `R` | 直近の `/workflow` が ABORT のとき再開 |
| `<C-c>` | ストリーミング中断（workflow 実行中なら workflow 全体を中断。`@` の展開中なら送信を取り消す） |

### チャットウィンドウ内（入力ペイン）

| キー | 動作 |
|---|---|
| `<CR>`（ノーマルモード） | 送信 |
| `<C-CR>`（インサートモード） | 送信 |
| `<C-c>`（ノーマル / インサート） | ストリーミング中断（`@` の展開中なら送信を取り消す） |
| `<Esc>`（ノーマルモード） | 出力ペインにフォーカス |
| `<C-j>`（ノーマルモード） | 出力ペインにフォーカス（`<Esc>` と同じ） |
| `<Up>` / `<Down>`（ノーマルモード） | プロンプト履歴（送信したプロンプト原文。セッションスコープ） |
| `<C-x><C-o>`（インサートモード） | 入力補完 |

### 入力補完

入力バッファの `omnifunc`（`v:lua.require'ai-chat.completion'.omnifunc`）だけで提供する。グローバルのマップ（fzf-complete 等）に奪われないよう、入力バッファに限り `<C-x><C-o>` をバッファローカルの noremap で固定する。それ以外の専用キーマップや自動ポップアップはない。候補がないときはポップアップを出さない。

| 文脈 | 候補 |
|---|---|
| 1 行目の `/` | スラッシュコマンド名（`commands.names()` から。ハードコードしない） |
| `@` トークン | `@buf` / `@bufs` / `@sel` / `@diag` / `@file:` / `@tree` / `@grep:` / `@cmd:` / `@skill:` の 9 種 |
| `@file:` の後ろ | cwd のファイルパス（glob 入力も補完対象） |
| `@tree:` の後ろ | cwd のディレクトリパス |
| `@grep:` の後ろ | 候補なし（検索パターンの自由入力） |
| `@cmd:` の後ろ | 候補なし |
| `@skill:` の後ろ | 有効なスキル名 |

`@` が単語の途中（`foo@bar`）にあるときは補完しない。詳細は [input-completion-spec.md](input-completion-spec.md)。

---

## セットアップ

```lua
require('ai-chat').setup({
  model = "claude-sonnet-4-6", -- デフォルトモデル
  max_tokens = 8192,           -- 1 リクエストの最大出力トークン
  window = {
    width = 0.4,               -- チャットウィンドウ幅（エディタ幅に対する割合）
    input_height = 5,          -- 入力ペインの高さ（行）
    side = "left",             -- チャットウィンドウの位置
  },
  context = {
    file_glob = {              -- @file: の glob 展開の上限（file-glob-spec.md）
      max_files = 20,          -- 最大ファイル数
      max_bytes = 200000,      -- 内容の合計バイト数
    },
  },
  providers = {},              -- モデル名ごとの接続先（deepseek-provider-spec.md）
  workflows = {},              -- /workflow の定義（workflow-spec.md）
  deno_script = nil,           -- nil の場合、プラグインディレクトリの deno/main.ts を使用
})
```

---

## コンテキスト仕様

コンテキストはプロンプト内で `@` プレフィックスで明示指定する方式のみ。自動挿入は行わない。

### 対応コンテキストタイプ（9 種）

| 指定 | 内容 | スティッキー |
|---|---|---|
| `@buf` | チャットを開く直前にフォーカスしていたバッファ全体 | 可 |
| `@bufs` | 開いているバッファをすべて渡す（`nofile` 系・チャット自身・不可視バッファは除外。未ロードの listed バッファはディスクから読む） | 可 |
| `@sel` | 直前のビジュアル選択範囲（`<leader>ac` をビジュアルモードで押したとき、または `:AiChatSel` で記録。その場合は `@sel` を入力に自動付与） | 可 |
| `@file:<path>` | 指定ファイルの内容。`*` `?` `[...]` `{...}` を含み、かつ同名の実在ファイルが無い場合は glob 展開。`!<除外パターン>` を続けると一致したファイルから外す（[file-glob-spec.md](file-glob-spec.md)） | 可 |
| `@tree` / `@tree:<dir>` | 作業ディレクトリ（または cwd 相対のサブディレクトリ）配下のファイル一覧（[tree-grep-context-spec.md](tree-grep-context-spec.md)） | 可 |
| `@grep:<pattern>` | 作業ディレクトリを POSIX 拡張正規表現で検索した結果（同上。パターンに空白は含められない） | 可 |
| `@diag` | チャットを開く直前のバッファの diagnostics（Neovim 標準、無ければ coc.nvim。無ければ `(no diagnostics)`） | 可 |
| `` @cmd:`<command>` `` / `@cmd:<word>` | 外部コマンドの実行結果（[cmd-context-spec.md](cmd-context-spec.md)） | **不可** |
| `@skill:<name>` | `SKILL.md` の本文（[skills-spec.md](skills-spec.md)） | 可 |

### 展開形式

各トークンは、プロンプト先頭に `<context <token>>` ブロックとして付与する。本文はファイルタイプ付きのフェンス（` ```<lang>:<path> `）で囲む。本文中の最長バッククォート列より長いフェンスを使うので、Markdown ファイルでも壊れない。同一トークンの重複は 1 回だけ展開する。

### 各タイプの要点

- **`@file:`**：単一パスは `vim.fn.expand` + `readfile`。読めなければ `[Error reading file: <path>]`。glob は `vim.fn.glob()` で展開し、ディレクトリを除いたファイルをパス昇順に連結する。`@file:src/**/*.ts!*test*` のように `!` で除外を足せる（複数可。`/` なしはファイル名、`/` ありはパス全体と比較。上限の計算より先に外す）。既定で最大 20 ファイル / 合計 200 KB（`setup()` の `context.file_glob` で変更可）で、超過分は `[truncated: N file(s) omitted]`。一致なしは `[Error: no files match: <pattern>]`。
- **`@tree` / `@tree:<dir>`**：1 行 1 パスのフラットな一覧（パス昇順）。git 管理下なら `git ls-files -co --exclude-standard`、管理外なら `readdir` の再帰走査（`.git` / `node_modules` 除外）。上限 2,000 エントリ / 100 KB（`[truncated: N entries omitted]`）。0 件は `(no files)`。
- **`@grep:<pattern>`**：git 管理下なら `git grep -n -E`、失敗時・管理外は `grep -rnE`（`.git` / `node_modules` 除外）。出力は `path:line:text`。上限 500 行 / 100 KB（`[truncated: output limit reached]`）。0 件は `(no matches)`、検索失敗は `[Error running search: <pattern>]`。
- **`@tree` / `@grep:` の共通**：10 秒（git 判定を含む総予算）で打ち切り、部分結果の末尾に `[timeout after 10s]`。展開結果は出力ペインにも `─── <token>` … `───` で表示する。
- **`@cmd:`**：`sh -c` で送信時に 1 回だけ実行（cwd は Neovim の cwd）。10 秒でタイムアウト（`[timeout after 10s]`）、stdout + stderr 合計 100,000 バイトで切り詰め（`[truncated]`）、終了コード非 0 は `[exit code: N]`、起動失敗は `[Error running command: <command>]`。出力は出力ペインにも `─── $ <command>` … `───` で表示する。
- **`@cmd` / `@tree` / `@grep:` の実行**：非同期に 1 つずつ実行し、すべて終わってからリクエストを送る。待っている間も Neovim は操作でき、`<C-c>` で送信ごと取り消せる。展開中は送信・`/retry`・`/compact`・`/workflow` を受け付けない。`@buf` や `@file:` などは送信した時点の内容を使う。詳細は [async-context-spec.md](async-context-spec.md)。
- **`@skill:<name>`**：未知は `[Error: unknown skill: <name>]`、無効は `[Error: invalid skill: <name>: <理由>]`。どちらも送信は止めない。

### 例

```
@buf このコードをレビューして
@sel この関数の型を修正して
@file:src/main.ts このファイルのバグを探して
@file:lua/ai-chat/*.lua このあたりの構成を説明して
@tree このリポジトリの構成を説明して
@grep:function この関数の使われ方を教えて
@cmd:`git diff --staged` このコミットメッセージを考えて
@skill:pdf この PDF を要約して
@diag エラーを直して
```

---

## スティッキーコンテキスト

セッション中、毎回のプロンプトに自動付与されるコンテキストを固定できる。

### 操作

| キー / コマンド | 動作 |
|---|---|
| `gp`（出力ペイン） | カーソル下の `@` トークンをスティッキーに追加 |
| `/pin @buf @diag` | 指定コンテキストをスティッキーに追加（複数可） |
| `/unpin @buf` | 指定コンテキストをスティッキーから除外 |
| `/unpin` | スティッキーをすべてクリア |

### 動作仕様

- セッションスコープ（チャットを非表示にしても維持。`/quit` またはバッファ消失後の新規セッションでリセット。`/clear` では維持）。
- 送信時、スティッキーをプロンプト先頭に自動付与する。プロンプト本文で同じトークンを明示した場合は重複させない。
- スティッキーの `@tree` / `@grep:` / `@file:` は送信のたびに再展開される。
- `@cmd:` は送信のたびに再実行される性質のためスティッキー非対応（`/pin` は `[ERROR] @cmd cannot be pinned` を出して無視する）。
- `/workflow` では開始時に 1 回だけ付与する。
- 新規セッションを作るとき、`<cwd>/.ai-chat/stickies.yaml` があればプロジェクト既定スティッキーとして読み、`state.stickies` の初期値にする（下記「プロジェクト既定スティッキー」）。非表示からの復元では再読込しない。

### プロジェクト既定スティッキー

`<cwd>/.ai-chat/stickies.yaml` の `stickies:` リストを、新規セッションを作った時点のスティッキー初期値にする。`/pin` / `/unpin` はセッションだけを変え、このファイルへは書き戻さない。非表示からの復元では維持し、`/quit` 後やバッファ消失後の新規セッションではファイル由来の既定に戻る。

```yaml
# .ai-chat/stickies.yaml
stickies:
  - "@buf"
  - "@file:lua/ai-chat/chat.lua"
  - "@tree:lua"
```

- 対応するのは、空行・`#` 行コメント・`stickies:` キー・`- 値` のリスト項目だけ（値の前後の空白は除去、前後の `"` は外す）。
- `stickies:` が無い、リストでない、サブセット外の記法（インライン配列・フロー記法・アンカー・複数ドキュメント等）を含む場合は、ファイル全体を無効として扱い、スティッキーは空にして警告を出す。
- 有効トークンは 9 種のみ。`@file:` / `@grep:` / `@skill:` / `@tree:` の引数は必須（`@tree` 単独は有効）。`@cmd:` は不可（`[ERROR] @cmd cannot be pinned`）。
- 有効トークンはファイル順で適用し、重複は初出のみ。無効トークンは 1 個ずつ警告してスキップする。
- 読み込みは新規セッション作成時だけで、再読込・キャッシュはしない（非表示からの復元では再読込も警告の再出力もしない）。trust 未確認・読み取り失敗時はスティッキー空で通常どおり開き、警告を出力ペインに出す。

---

## スラッシュコマンド

入力ペインで `/` から始まるビルトインコマンドを使用できる。コマンドは入力全体の先頭（先頭の空白は許容）で解釈する。

| コマンド | 動作 |
|---|---|
| `/clear` | 会話履歴・要約・workflow の HUD / 再開状態をクリア（`/model` / `/system` / スティッキー / 出力ペインのログは維持） |
| `/quit` | チャットを破棄して閉じる（ウィンドウ・バッファ・セッション状態・実行中ジョブ） |
| `/pin <context...>` | コンテキストをスティッキーに追加 |
| `/unpin [context]` | スティッキーを解除（引数なしで全解除） |
| `/model [name]` | 使用モデルを切り替え。引数なしで現在のモデルを表示 |
| `/system <text>` | システムプロンプトを設定（空で解除） |
| `/retry` | 直近の通常チャット要求を、履歴を重複させずに再生成 |
| `/retry <text>` | 直近の user プロンプトを `<text>` に置き換えて再生成 |
| `/compact` | 会話履歴を要約し、以降の通常チャットの system に引き継ぐ |
| `/skills` | 利用可能なスキルと探索元（personal / project）を表示 |
| `/workflow [name] <task>` | 複数ペルソナによる plan → implement → review → fix のループ実行（引数なしで一覧表示） |

### `/model`

- `/model <name>` はセッション上書き（`state.session_model`）を設定し、`--- model: <name> ---` を表示する。以降の通常チャット・`/retry`・`/compact` と、`model` を持たない workflow step がこれを使う。
- 引数なしは「次回の送信で実際に使われるモデル」（`/model` で設定した値、無ければ `setup()` の `model`）を `--- model: <実効モデル> ---` で表示する。provider 名は表示しない。
- セッション上書きは、チャットを非表示にしても維持され、`/quit`（またはセッション破棄後の新規オープン）までリセットされない。`/clear` ではリセットしない。
- モデル名で接続先が決まる（[プロバイダー切り替え](#プロバイダー切り替え)）。詳細は [model-show-spec.md](model-show-spec.md)。

### `/system`

`state.system` を設定する。空にすると解除（表示は `(cleared)`）。system プロンプトの最後尾（notice の前）に付く。

### `/retry`

- 引数なし：保存済みの user content をそのまま再送する。`@` の再展開・`@cmd` の再実行・スティッキーの再付与はしない。末尾の assistant 応答は置き換える。
- `/retry <text>`：直近の往復を取り除き、`<text>` を通常送信と同じ経路（スティッキー付与・`@` 展開・`@cmd` 実行）で送り直す。`<text>` は新たなスラッシュコマンドとして解釈しない。
- user を履歴に二重に積まない。`/retry` 自体は `<Up>` / `<Down>` の履歴に追加せず、`/retry <text>` は追加する。
- 対象となる user が無いとき（チャット開始直後、`/clear` 後、`/compact` 後）は `[ERROR] /retry: no previous request`。
- エラー・中断後も対象 user は残るので再生成できる。`/workflow` の step は対象外。
- 詳細は [retry-spec.md](retry-spec.md)。

### `/compact`

- 専用の system（`COMPACT_SYSTEM`。CLAUDE.md・persona・スキル索引・`/system` は混ぜない）で `state.messages` を要約し、成功したら `state.summary` に保存して `state.messages` を空にする。既存の要約があれば、それも含めて新しい要約にする。
- 要約は通常チャットと `/retry` の system に `## これまでの会話の要約` として入る。`/workflow` の step には渡さない。
- 引数あり → `[ERROR] /compact takes no arguments`、履歴なし → `[ERROR] /compact: no conversation history`、空の要約 → `[ERROR] /compact: empty summary`（状態は変えない）。API エラー時も状態は変えない。
- 開始時 `--- compact: summarizing <n> messages ---`、完了時 `--- compacted ---` を表示する。
- 詳細は [compact-spec.md](compact-spec.md)。

### `/skills`

有効なスキルを名前順（personal → project）に `- <name> (<source>): <description>` で表示する。同名が両方にあるときは `same name in project` / `shadowed by personal` を付ける。1 件も無ければ `(none)`。

### `/workflow`

[ワークフロー](#ワークフロー)を参照。

---

## スキル

Claude Code のスキル（`SKILL.md`）を、明示指定（`@skill:<name>`）で利用する。自動起動はしない。

- 探索元は 2 か所だけ：personal `~/.claude/skills/<name>/SKILL.md`、project `<cwd>/.claude/skills/<name>/SKILL.md`。親ディレクトリ・入れ子・プラグインのスキル・`.claude/commands/` は探索しない。
- front matter（`---` で囲む）の `name` と `description` の両方が空でないものだけが有効。値は `|` / `>` のブロックスカラーと対の引用符に対応する。無効なスキルは一覧・補完・索引から除外する（`@skill:<name>` で明示されたときはエラーマーカー）。
- 同名は personal 優先。personal が無効なら有効な project にフォールバックする。名前は 1 階層のディレクトリ名のみ（`..` や `/` を含むものは未知）。
- `@skill:<name>` は本文（front matter を除く）を `<context @skill:<name>>` として展開する。
- 通常チャットの system には、有効なスキルが 1 件以上あるときだけ `## 利用可能なスキル`（名前・説明・`@skill:` の案内）を挿入する。`/workflow` の step と `/compact` の要約生成には挿入しない。
- スキル一覧はキャッシュしない（送信時・`/skills`・補完のたびにディスクを読む）。
- 詳細は [skills-spec.md](skills-spec.md)。

---

## ワークフロー

`/workflow [name] <task>` は、複数のペルソナ（planner / coder / reviewer など）に plan → implement → review → fix のループを順に実行させる。step の遷移は AI の裁量ではなく、各 step の出力末尾のマーカーと `rules` で Lua 側が決める。

### コマンド

```text
/workflow <task>            default workflow を実行
/workflow <name> <task>     名前を指定して実行
/workflow                   定義済み workflow の一覧（出所 builtin / global / local つき）を表示
```

第 1 引数が workflow 名に一致すればそれを使い、残りを task とする。一致しなければ全体を task として `default` を使う。task が空なら `[ERROR] /workflow requires a task`。

### 定義

- 置き場所：ビルトイン `default` < グローバル `setup({ workflows = ... })` < ローカル `<cwd>/.ai-chat/workflows.lua`。同名は優先度の高い定義が**丸ごと置き換える**（step 単位のマージはしない）。
- ローカルは `/workflow` のたびに読み直し、`vim.secure.read()` の trust 確認を通す（拒否時は無視）。評価エラーはそのローカル定義だけ無視する。
- workflow：`max_steps`（既定 10）と `steps`。step：`name` / `persona` / `instruction`（必須）、`model` / `rules`（`{ marker, next }`）/ `next` / `edits`（任意）。`next` の予約語は `COMPLETE` / `ABORT`。
- `instruction` のテンプレート変数：`{task}` / `{previous_response}` / `{last_edit}` / `{edit_check}` / `{iteration}`。
- 定義は実行前に検証する。問題があれば `[ERROR]` を表示して実行しない。
- ビルトイン `default`：plan → implement（`edits`）→ review（`APPROVE` → COMPLETE / `REJECT` → fix）→ fix（`edits`、→ review）。モデルは固定しない。

### 実行モデル

- 各 step は独立した 1 リクエスト。`messages` は展開後の `instruction` 1 件のみで、チャットの `state.messages` は参照も更新もしない。
- `@` コンテキスト・`@skill:`・スティッキーは開始時に 1 回だけ展開して `{task}` に埋め込む。`@cmd` / `@tree` / `@grep:` は step ごとに再実行しない。
- `rules` を持つ step は、最後の `[MARKER]` 単独行で遷移する。マーカー無し・未知のマーカーは `ABORT`。`rules` を持たない step は `next`（省略時は配列の次）へ進む。
- 実行 step 数が `max_steps` に達したら `ABORT`。`<C-c>` で workflow 全体を中断する。
- `edits = true` の step の出力は機械検査し（閉じていないフェンス、SEARCH/REPLACE マーカーの欠落、SEARCH が対象に存在しない、SEARCH の複数一致、など）、結果を `{edit_check}` に渡す。
- system は `BASE_SYSTEM` + CLAUDE.md + persona + `/system` + notice（workflow 中は `@cmd` / `@tree` / `@grep:` の実行・展開を依頼しない旨）。要約・スキル索引は渡さない。

### 進捗 HUD・終了サマリ・再開

- 出力ペインの winbar に HUD を出す：`▶ <workflow名> · <step名> · <実行数>/<上限> · <MM:SS> · usage ...` / `✓ COMPLETE · <n> steps · <MM:SS>` / `✗ ABORT (<理由>)`。次の `/workflow`・`/clear`・`/quit`（セッション破棄）まで保持する。非表示中も状態を保持し、復元時に `BufWinEnter` で winbar を復元する。
- 終了（COMPLETE / ABORT）時は、結果・理由・最後の rules step とマーカー・経過時間・累積 usage・適用候補（ブロック数と対象ファイル）のサマリを出力ペインに出す。
- 適用候補は `edits` の step 以降の SEARCH/REPLACE ブロックだけ。候補があり、チャット（入力 / 出力ペイン）にフォーカスがあれば `gA` と同じ diff キューを開く。それ以外は通知のみ。非表示中は候補があれば候補通知のみ、候補が無ければ完了通知を INFO で 1 回出す。**ファイルの自動適用は決してしない**。
- `R`（出力ペイン）は ABORT のあとだけ有効。保持した状態（展開済みタスク・step 位置・各変数・上限）から再開し、`@` の再展開・`@cmd` の再実行・定義の再読込はしない。`max_steps` 超過のときは新しい上限を `vim.ui.input`（既定: 現在の上限 + 10）で聞いて、次の未実行 step から再開する。それ以外は失敗した step を同じ実行数で再試行する（見出しに ` (再開)`）。再開状態は `/clear`・新規 `/workflow`・`/quit`（セッション破棄）で破棄する（非表示では保持）。
- 詳細は [workflow-spec.md](workflow-spec.md)。

## フック（通常チャット限定）

プロジェクトの `<cwd>/.claude/settings.json` に宣言された Claude Code 形式の `UserPromptSubmit` / `Stop` コマンドフックを、通常チャットの送信と正常完了時に実行する。コマンドは Lua 側で同期実行し、外部プラグイン依存は追加しない。

- 対象は通常チャットだけ。`/retry`（引数あり・なし）・`/workflow` の step・`/compact` では設定を読まず、通知もフック実行もしない。
- 読むのは `<cwd>/.claude/settings.json` の `hooks.UserPromptSubmit` / `hooks.Stop` だけ。公式のネスト形式（イベント配列 → `hooks` 配列 → 要素）で、`matcher` は評価せず、`type` が `"command"` のものだけを宣言順にすべて実行する。`timeout` は数値の秒数（数値でなければ 10 秒）。`setup()` にフック用の設定項目は追加しない。
- 設定は送信のたびに読み直し、読む前に既定スティッキーと同じ trust 確認（`filereadable` → `vim.secure.read`）を行う。ファイル不在は通知なし、trust 拒否は `[info] .claude/settings.json: not trusted (run :trust in the file to enable)`、不正 JSON / 形式違反は `[ERROR] .claude/settings.json: invalid hooks configuration` を出力ペインに出し、どれもフックを実行せずに送信・応答を継続する。
- コマンドは `sh -c`、cwd = プロジェクトルート、環境変数 `CLAUDE_PROJECT_DIR` = プロジェクトルートで実行する。`UserPromptSubmit` の stdin は `{"prompt": ...}`、`Stop` の stdin は `{"transcript_path": ..., "stop_hook_active": ...}`（現在の履歴から生成した一時 jsonl を渡し、実行後に削除）。
- `UserPromptSubmit` の `hookSpecificOutput.additionalContext` は user メッセージ本文の末尾に空行区切りで追記して履歴に保存し、system には入れない。出力ペインに `[HOOK] UserPromptSubmit: <context>` を表示する。追加コンテキストが無い正常応答では本文を変えず表示もしない。
- `Stop` は応答が正常に完了したときだけ実行する（中断・エラー終了では実行しない）。`decision: "block"` のときは 1 応答につき 1 回だけ、最初の応答を保持したまま `[HOOK] Stop: <reason>, retrying` を表示し、`reason` を user メッセージとして履歴に追加して再送する。再送後の `Stop` には `stop_hook_active: true` を渡し、2 回目の block では再送しない。
- コマンドの失敗（非 0 終了・stdin 書き込み失敗・タイムアウト・不正 JSON 出力）は `[ERROR] hook <Event>: <理由>` を表示し、追加コンテキストなし / block なしとして送信・応答を継続する。複数コマンドは 1 件失敗しても後続をすべて実行し、失敗が優先される（`Stop` は失敗が無ければ最初の block の reason、無ければ allow）。
- 詳細は [hooks-spec.md](hooks-spec.md)。

---

## 差分適用仕様

レスポンス内のコードブロック（` ``` ` で囲まれた部分）を対象とする。

フェンスは CommonMark と同様に扱う：開きフェンスは 3 個以上のバッククォート、閉じフェンスは開きフェンス以上の長さのバッククォートのみの行。本文に ` ``` ` を含む場合（Markdown ファイルの差分など）は、AI が外側を ` ```` ` のように長くする（`BASE_SYSTEM` で指示）。`@buf` / `@file` 等でコンテキストを添付するときも、本文中の最長バッククォート列より長いフェンスを使う。

### ヘッダ規約

コードブロックのヘッダは ` ```<lang>:<path> ` 形式でファイルパスを指定する（例: ` ```lua:lua/ai-chat/chat.lua `）。ヘッダにパスが無い場合は、チャットを開く直前にフォーカスしていた編集バッファを対象とする。

### コードブロックの 2 つの書式

**A. SEARCH/REPLACE 形式（推奨・部分書き換え）**

````
```<lang>:<path>
<<<<<<< SEARCH
<変更前のコード>
=======
<変更後のコード>
>>>>>>> REPLACE
```
````

- SEARCH は対象（ロード済みバッファまたはファイル）の内容と**完全一致**する必要がある（空白・インデント含む）
- 1 コードブロック内に SEARCH/REPLACE ペアを複数並べてよい（逐次適用）
- 新規ファイルは SEARCH を空にして REPLACE のみ
- 空でない SEARCH が対象内で 2 箇所以上に一致する場合は、そのペアを適用しない（先頭一致の置換もしない）。一致件数と、前後の context を足して SEARCH を一意にする案内を通知する。空の SEARCH は一意性検査の対象外

**B. 全文置換形式**

````
```<lang>:<path>
<ファイル全文>
```
````

SEARCH/REPLACE マーカーが含まれない場合、コードブロック内容でファイル全体を置換する。

### 対象の解決（ロード済みバッファ優先）

パス付きブロックの対象は、ヘッダのパスを正規化した絶対パス（`resolve(fnamemodify(expand(path), ":p"))`）で解決する。

- 正規化したパスに対応する**ロード済み**バッファがあれば、そのバッファを対象にする。SEARCH 照合・差分左側・適用前の検証・適用はすべてバッファ内容（未保存の編集を含む）を使う。適用はバッファだけを更新し、ディスクへは書き込まない。バッファは `modified` のまま残る（自動保存しない）。
- ロード済みバッファが無ければ（未ロード・新規ファイル）、従来どおりディスク上のファイルを読み書きする。
- パスなしブロックは従来どおり、チャットを開く直前にフォーカスしていた編集バッファを対象にする。

### 適用フロー（`ga`）

1. `ga` でカーソル下のコードブロックを検出
2. ファイルパスをヘッダから取得し、対応するロード済みバッファがあればそれを、無ければディスクのファイルを対象にする（パスが無ければ現在フォーカスしていた編集バッファを対象）
3. コードブロック内に SEARCH/REPLACE があれば各ペアを順次適用、無ければ全置換として new_content を構築
4. 現在の内容 vs new_content を `:diffthis` で新規タブの vimdiff として表示
5. 差分バッファで `<CR>` で適用、`q` でキャンセル（`]]` / `[[` で hunk 移動）。右ペインを編集してから `<CR>` すると、その内容が適用される

SEARCH 文字列が対象（バッファまたはファイル）内に見つからない場合、または空でない SEARCH が 2 箇所以上に一致する場合は通知してタブは開かない。

### `gA` / `gH` / その他

- `gA`：すべてのコードブロックを順に vimdiff タブで確認する。`/workflow` の終了後は、`edits` の step 以降のブロックだけが対象（通常のチャット送信・`/clear` で解除）。
- `gH`：カーソル下の 1 ブロックの SEARCH/REPLACE ペアを 1 つずつ vimdiff で確認し、採用（`<CR>`）・却下（`q`）する。書き込みは全ペア決定後に 1 回だけで、確認中にターゲットが変更されたら何も適用せず警告する。複数一致のペアは「見つからない」場合と同じく却下して残りの確認を続行し、候補一覧は出さない。`ga` / `gA` の挙動は変えない。詳細は [hunk-apply-spec.md](hunk-apply-spec.md)。
- `gy`：カーソル下のコードブロックの本文をヤンクする。`]]` / `[[`：次 / 前のコードブロックへ移動する。
- `ga` / `gA` / `gH` はいずれも自動適用ではなく、ユーザーの確認（`<CR>`）を経て書き込む。

---

## system プロンプト

### 構成

送信時の system は、次の順に存在するものだけを空行区切りで連結する。

| 順 | 内容 | 通常チャット・`/retry` | `/workflow` の step |
|---|---|---|---|
| 1 | プラグイン組み込みの指示（`BASE_SYSTEM`：SEARCH/REPLACE 書式、フェンスの長さ、`@cmd` / `@tree` / `@grep:` の依頼方法） | ○ | ○ |
| 2 | CLAUDE.md の内容 | ○ | ○ |
| 3 | `## これまでの会話の要約`（`/compact` 済みのときだけ） | ○ | ×（渡さない） |
| 4 | `## 利用可能なスキル`（有効なスキルがあるときだけ） | ○ | ×（渡さない） |
| 5 | persona（workflow の step が持つ場合） | × | ○ |
| 6 | `/system` で設定した内容 | ○ | ○ |
| 7 | notice（AI が `@cmd` / `@tree` / `@grep:` の実行・展開をユーザーへ依頼しない旨） | × | ○ |

`/compact` の要約生成だけは、この構成を使わず専用の `COMPACT_SYSTEM` を system にする（CLAUDE.md・persona・スキル索引・`/system` を混ぜない）。

通常チャットの `UserPromptSubmit` フックの追加コンテキストは system ではなく user メッセージ本文の末尾に入る（[フック](#フック通常チャット限定)）。

### 組み込み指示（`BASE_SYSTEM`）

プラグインは送信時、次を AI に指示する。

- ファイル変更は SEARCH/REPLACE 形式のコードブロック（` ```<lang>:<path> `）で、変更部分のみを返す。複数の変更は 1 ブロックに並べ、SEARCH は一意に特定できる十分な context を含める。新規ファイルは SEARCH を空にする。本文に ` ``` ` を含むときは外側のフェンスを長くする。全文書き換えが必要なときだけ通常のコードブロックで全文を返す。
- コマンドの実行結果が必要なときは、自分で実行せず、`` @cmd:`<command>` `` の添付をユーザーに依頼する。
- ファイル一覧・検索結果が必要なときは、`@tree` / `@tree:<dir>` / `@grep:<pattern>` の添付をユーザーに依頼する。

### プロジェクト指示の自動読み込み（CLAUDE.md）

送信時、以下のファイルがあれば自動で内容を読み込み、system プロンプトに連結する（詳細は [claude-md-import-spec.md](claude-md-import-spec.md)）：

1. `~/.claude/CLAUDE.md`（ユーザーグローバル）
2. `<cwd>/CLAUDE.md`、なければ `<cwd>/.claude/CLAUDE.md`（最初に見つかった 1 つ）

- 親ディレクトリの CLAUDE.md は読まない。`CLAUDE.local.md` / `settings.json` / `agents/` / `commands/` は対象外。
- CLAUDE.md 内の `@path` は再帰的（最大深さ 5）に展開する。`.claude/**` のその他のファイルは `@import` で参照されたときのみ読み込む（ディレクトリスキャンはしない）。
  - トークンは `@` で始まり `/` `~` `.` のいずれかを含むもの。相対パスは、そのトークンを含むファイルのあるディレクトリ基準。`~/` は `$HOME` 基準。
  - インラインコードとフェンス付きコードブロック内は展開しない。循環参照・存在しないファイル・深さ超過は原文のまま残す。
- 送信ごとに読み直すので、編集後は次の送信から即反映される。

---

## プロバイダー切り替え

`providers` により、モデル名に応じて API の接続先を切り替える。同じセッション内の `/model` で Claude（Anthropic）と DeepSeek などの Anthropic 互換エンドポイントを行き来できる。

| フィールド | 説明 |
|---|---|
| `match` | モデル名にマッチさせる Lua パターン |
| `base_url` | Anthropic 互換エンドポイントの URL |
| `api_key_env` | API キーを読む環境変数名 |

- 配列の先頭から評価し、最初にマッチした要素を採用する。どれにもマッチしなければ Anthropic（`api.anthropic.com`）。デフォルトは空配列。
- マッチした場合、Lua が Deno に `--allow-net=<base_url のホスト>`、`ANTHROPIC_BASE_URL`、`ANTHROPIC_API_KEY`（`api_key_env` の値）を渡す。
- `api_key_env` が未設定ならエラーで中断する。Anthropic のキーにはフォールバックしない。
- 通常チャット・`/retry`・`/compact`・workflow の各 step（step の `model` 含む）のすべてでモデル名から接続先を決める。
- 詳細は [deepseek-provider-spec.md](deepseek-provider-spec.md)。

---

## Deno スクリプト仕様

### 入力（stdin, JSON）

```json
{
  "model": "claude-sonnet-4-6",
  "system": "...",
  "messages": [
    { "role": "user", "content": "..." },
    { "role": "assistant", "content": "..." }
  ],
  "max_tokens": 8192
}
```

- `system` は `cache_control: ephemeral` 付きで渡す。複数ターンの履歴は、直前の assistant メッセージにもキャッシュ境界を置く。
- API キーは環境変数 `ANTHROPIC_API_KEY`、接続先は `ANTHROPIC_BASE_URL`（`providers` にマッチしたときだけ Lua 側が設定）で受け取る。`ANTHROPIC_API_KEY` が未設定なら `ANTHROPIC_API_KEY is not set` で終了する。

### 出力（stdout）

ストリーミングデルタをテキストとして逐次 stdout に書き出す。終了時に `\n[DONE]\n` を出力する。Lua 側はこの `[DONE]` を区切りとしてストリーム完了を判定する。

### エラー

stderr にエラーメッセージを書き出し、非ゼロで終了する。Lua 側は `on_stderr` で受け取り、出力ペインに `[ERROR] ...` を表示する。Deno の起動失敗や非ゼロ終了も同様に表示する。

### usage

ストリーム完了後、stderr に `USAGE:<json>` を 1 行出す。Lua 側はこれを `--- usage: ... ---` として出力ペインに表示する（`cache_*` が無ければ省略）。

---

## 機能別仕様の索引

| 機能 | 仕様ファイル |
|---|---|
| `providers`（接続先の切り替え） | [deepseek-provider-spec.md](deepseek-provider-spec.md) |
| `@cmd` | [cmd-context-spec.md](cmd-context-spec.md) |
| `@file:` の glob | [file-glob-spec.md](file-glob-spec.md) |
| `@tree` / `@grep:` | [tree-grep-context-spec.md](tree-grep-context-spec.md) |
| CLAUDE.md の `@import` | [claude-md-import-spec.md](claude-md-import-spec.md) |
| `/workflow` | [workflow-spec.md](workflow-spec.md) |
| `/model` | [model-show-spec.md](model-show-spec.md) |
| `/retry` | [retry-spec.md](retry-spec.md) |
| `/compact` | [compact-spec.md](compact-spec.md) |
| `gH` | [hunk-apply-spec.md](hunk-apply-spec.md) |
| 入力補完 | [input-completion-spec.md](input-completion-spec.md) |
| `@skill:` / `/skills` | [skills-spec.md](skills-spec.md) |
| プロジェクト既定スティッキー | [default-stickies-spec.md](default-stickies-spec.md) |
| フック（`UserPromptSubmit` / `Stop`） | [hooks-spec.md](hooks-spec.md) |
| チャットの非表示と復元（hide/restore） | [hide-restore-spec.md](hide-restore-spec.md) |
| `:help` / `:checkhealth` | [help-health-spec.md](help-health-spec.md) |

---

## 未対応（スコープ外）

- telescope / fzf-lua との連携
- プロセス終了をまたぐセッション保存・復元（同一 Neovim プロセス内の非表示と復元は hide/restore で扱う）
- Anthropic 互換エンドポイント以外のプロバイダー対応（`providers` で切り替えられるのは Anthropic 互換のものだけ）
- ビジュアルモードでのインライン編集
- AI の応答に含まれるコマンドの自動実行（tool use）
