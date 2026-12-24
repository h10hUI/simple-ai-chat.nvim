# simple-ai-chat.nvim: `@tree` / `@grep:` コンテキスト仕様

## 目的

AI にファイル一覧や検索結果を渡すための探索系コンテキストを追加する。AI 自身に探索させるのではなく、ユーザーがプロンプトで明示指定したときだけ、プラグインが結果を集めて添付する。

- `@tree`：作業ディレクトリ配下のファイル一覧。
- `@tree:<dir>`：cwd 相対のサブディレクトリ配下のファイル一覧。
- `@grep:<pattern>`：作業ディレクトリを POSIX 拡張正規表現で検索した結果。

## 変更不要な箇所

- `@buf` / `@bufs` / `@sel` / `@file:` / `@diag` / `@cmd:` / `@skill:` の挙動。
- `@cmd` の実行方式（`sh -c`、10 秒タイムアウト、100 KB 上限、スティッキー非対応）。
- Deno / プロトコル、差分適用、workflow の状態管理。
- パターン中の空白（`@grep:` では扱わない。空白を含む検索は `@cmd:` を使う）、`.gitignore` の独自解釈、適用確認 UI（スコープ外）。

## 設計

### ディレクトリの決定

- `@tree` は Neovim の cwd を対象にする。
- `@tree:<dir>` は cwd 相対の `<dir>` を対象にする。存在しないディレクトリは「ファイル 0 件」として扱い、`(no files)` を返す。
- `@tree:` でディレクトリが空の場合は単独 `@tree` と同じ扱いにする。
- 単独 `@tree` は、直後が `:` やトークン継続文字（`%w` / `_` / `.` / `/` / `-`）でない場合だけ採用する（`@trees` や `@tree.lua` を誤認しない）。

### git の利用とフォールバック

`@tree` と `@grep:` は共通して、まず `git rev-parse --is-inside-work-tree` で git 管理下かを判定する（判定も 10 秒の総予算に含める）。

- git 管理下：
  - `@tree` は `git -c core.quotePath=false ls-files -co --exclude-standard -- <dir>` を使い、追跡ファイルと未追跡（ignore されていない）ファイルを列挙する。`.gitignore` は git に任せる。
  - `@grep:` は `git -c core.quotePath=false grep -n --no-color -E -e <pattern> -- .` を使う。
  - `-c core.quotePath=false` により、非 ASCII パスをユーザー設定（`core.quotePath`）に関係なく実パスで受け取る。
- git 管理外、または git コマンドが失敗した場合：
  - `@tree` は Lua のディレクトリ走査（`readdir` の再帰、パス昇順）にフォールバックし、パス構成要素が `.git` / `node_modules` のものを除外する。各エントリの処理前に 10 秒の期限を確認し、超えたらその時点までの部分結果を返す。
  - `@grep:` は `grep -rnE -I --exclude-dir=.git --exclude-dir=node_modules -e <pattern> .` にフォールバックする。
- git 検出・git コマンドのタイムアウトはフォールバックせず、部分結果に `[timeout after 10s]` を付けて終了する。

### 出力形式

- `@tree` はツリー描画ではなく、1 行 1 パスのフラットな一覧。パス昇順。
- `@grep:` はコマンドの出力行（`path:line:text`）をそのまま並べる。先頭の `./` は除去する。
- どちらも `<context @tree>` / `<context @tree:<dir>>` / `<context @grep:<pattern>>` ブロックに入れる。

### 上限とマーカー

| 種類 | 上限 | 超過時 |
| --- | --- | --- |
| `@tree` | 2,000 エントリ / 100 KB | 収まるところまで出力し、`[truncated: N entries omitted]` |
| `@grep:` | 500 行 / 100 KB | 収まるところまで出力し、`[truncated: output limit reached]` |

- 1 エントリ・1 行の途中で切らない。上限を超える行は出力しない。
- `@tree` の 0 件（存在しないディレクトリを含む）は `(no files)`。
- `@grep:` の一致 0 件は `(no matches)`。
- 不正な正規表現などで検索自体が失敗した場合は `[Error running search: <pattern>]`。
- 実行（git 判定を含む）が 10 秒を超えたら打ち切り、部分結果の末尾に `[timeout after 10s]` を付ける。

### 出力ペインへの表示

- `@tree` / `@grep:` の展開結果は、送信内容に添付すると同時に出力ペインにも表示する。
- 表示は `─── <token>` で始まり `───` で終わるヘッダ付きブロックにする（`@cmd` の `─── $ <command>` と同様の見た目）。
- `@file:` / `@cmd:` の既存表示は変更しない。

### スティッキー

- `@tree` / `@tree:<dir>` / `@grep:<pattern>` はスティッキーに固定できる。送信のたびに再展開される。
- `@cmd:` は従来どおりスティッキー非対応。

### AI への案内

- `BASE_SYSTEM` に、ファイル一覧や検索結果が必要なときはユーザーへ `@tree` / `@tree:<dir>` / `@grep:<pattern>` を含めるよう依頼する案内を追加する。
- workflow の共通注意書き（`workflow.lua` の `M.NOTICE`）は、`@cmd:` に加えて `@tree` / `@grep:` の依頼も不要であることを明記する。

### 入力補完

- `@` トークン候補に `@tree` / `@grep:` を加える。
- `@tree:` の後ろは `getcompletion(prefix, "dir")` でディレクトリを補完する。
- `@grep:` の後ろは候補を出さない（`findstart` で `-3`）。

### `/workflow`

- `/workflow` は既存どおり、開始時に `@` コンテキストを 1 回だけ展開する。`@tree` / `@grep:` も開始時の 1 回だけ実行し、step ごとに再実行しない。

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/context.lua` | `context_tree` / `context_grep` と、git 判定・`deps.run`（argv、タイムアウト、行単位 stdout、タイムアウト時の部分結果）・Lua 走査フォールバック・上限整形を追加する。`extract_tokens` に `tree` / `grep` を追加し、`build_user_content` が探索結果の display ブロックも返すようにする。 |
| `lua/ai-chat/completion.lua` | `TOKENS` に `@tree` / `@grep:` を追加し、`@tree:` のディレクトリ補完と `@grep:` の候補なしを実装する。`dir_complete` を `deps` に追加する。 |
| `lua/ai-chat/chat.lua` | `BASE_SYSTEM` に探索トークンの案内を追加する。表示ブロックを `@cmd` 専用から `@cmd` / `@tree` / `@grep:` 共通に一般化する。`gp` は既存トークンをパス/glob 文字で切り出し、`@grep:` だけ空白以外のパターンを保持する。 |
| `lua/ai-chat/workflow.lua` | `M.NOTICE` に `@tree` / `@grep:` の依頼禁止を追記する。 |
| `test/lua/context_test.lua` | git 経路、Lua 走査フォールバック（`.git` / `node_modules` 除外）、空ディレクトリ、タイムアウト、上限、grep の一致・不一致・不正パターン・フォールバックを検証する。 |
| `test/lua/completion_test.lua` | 9 トークン、`@tree:` のディレクトリ補完、`@grep:` の候補なしを検証する。 |

### テスト

- `deps.run` を差し替え、git 判定と各コマンドの引数・終了コード・行を制御する。
- Lua 走査フォールバックは一時ディレクトリへ chdir して検証する。期限は `deps.now_ms` を差し替えて注入し、部分結果と `[timeout after 10s]` を固定する。
- 非 ASCII パスは、`core.quotePath=true` を設定した一時 git リポジトリで実コマンド経路を検証する（git が無い環境ではスキップする）。

## 決定事項

- 探索は送信時（`build_user_content` 内）に非同期で実行する（[async-context-spec.md](async-context-spec.md)）。常駐プロセスやキャッシュは持たない。
- git 管理下では git に列挙・検索を任せる。`.gitignore` の独自解釈はしない。
- git が使えない場合は Lua 走査 / `grep` にフォールバックし、`.git` と `node_modules` を除外する。
- `@grep:` のパターンは POSIX 拡張正規表現（`-E`）。空白を含む検索はスコープ外とし、`@cmd:` を案内する。
- 出力はフラットな一覧・行のままとし、ツリー描画や整形はしない。
- 上限は「丸ごと採用できる分だけ」。途中で切らない。
- タイムアウトは git 判定を含む総予算 10 秒。打ち切り時も部分結果を捨てない。
- `@tree` / `@grep:` はスティッキー可能、`@cmd:` は不可という既存方針を維持する。
