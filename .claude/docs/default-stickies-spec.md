# simple-ai-chat.nvim: プロジェクト既定スティッキー仕様

## 目的

プロジェクトごとの定番コンテキストを `<cwd>/.ai-chat/stickies.yaml` に定義し、チャットを開いた時点のセッションスティッキー（`state.stickies`）の初期値にする。外部 YAML ライブラリや Neovim プラグイン依存は追加せず、Lua の簡易パーサで読む。

## 変更不要な箇所

- `deno/`：プロトコル・API 通信は変更しない。
- `setup()`（`lua/ai-chat/init.lua`）と `.ai-chat/workflows.lua` の形式：新しい設定項目は追加しない。
- `/pin` / `/unpin` / `/clear` の既存契約：セッションスコープ、ファイル非書き戻し、`/clear` でのスティッキー維持は変えない。
- `/workflow` の開始経路：`context.build_user_content(apply_stickies(task), state)` を 1 回だけ実行する既存経路をそのまま使う（初期値が変わるだけ）。
- ユーザー全体の既定スティッキー・セッション保存・復元：対象外。

## 設計

### 対象ファイルとサブセット

- 置き場所は `<cwd>/.ai-chat/stickies.yaml`。プロジェクトローカルのみ。
- 対応する YAML は次のサブセットだけとする。
  - 空行
  - 行頭（空白許容）が `#` の行コメント
  - `stickies:` キー（1 回だけ）
  - `stickies:` の下の `- 値` 形式のリスト項目（行頭の空白は許容）
  - 値は前後の空白を除いた文字列。前後を `"` で囲んだ場合は引用符を除く
- 次はサブセット外としてファイル全体を扱わない（警告を出し、スティッキーは空）。
  - `stickies:` が無い / 空ファイル
  - `stickies:` がリストでない（`stickies: foo`、インライン配列 `stickies: [...]`）
  - キー行・リスト項目以外の行（`---` などの複数ドキュメント、別キー、ネスト）
  - 未引用値の先頭が YAML インジケータ（`[` `{` `&` `*` `!` `|` `>` `#` `%` `'`、`-`/`?`/`:` の直後空白）
  - 未引用値に `" #"`（インラインコメント）や `": "`（マッピング）を含む
  - 単一引用符の値、閉じていない二重引用符

### トークン検証

- 有効なトークンは既存の 9 種に限る。
  - 完全一致：`@buf` / `@bufs` / `@sel` / `@diag` / `@tree`
  - 引数必須：`@file:<path>` / `@grep:<pattern>` / `@skill:<name>` / `@tree:<dir>`（引数は空白を含まない 1 個以上の文字列）
- `@file:` / `@grep:` / `@skill:` / `@tree:` の引数が空のものは無効。`@tree` 単独は有効。
- `@cmd:` はスティッキー非対応。既存 `/pin` と同じ `[ERROR] @cmd cannot be pinned` を出す。
- 無効なトークンは 1 個ずつ警告してスキップし、有効なトークンは適用する（ファイル全体は無効化しない）。
- 有効トークンはファイル順を保ち、同じ文字列の 2 回目以降は無視する。

### trust と警告

- `vim.fn.filereadable()` で存在確認し、その後に `vim.secure.read()` で trust 確認を通す。
- trust 拒否・読み取り失敗はスティッキー空で、`[info] .ai-chat/stickies.yaml: not trusted (run :trust in the file to enable)` を出力ペインに表示し（正常な確認手順の途中なので `[ERROR]` にはしない。他の警告は `[ERROR]` のまま）、チャットは通常どおり開く。
- サブセット外はスティッキー空で、`[ERROR] .ai-chat/stickies.yaml: unsupported YAML syntax` を表示する。
- 無効トークンは `[ERROR] invalid sticky token: <token>`、`@cmd:` は `[ERROR] @cmd cannot be pinned`。
- 警告は既存の出力ペイン追記（`output_append`）に `[ERROR]` 行として出す。

### セッションと再読込

- 読み込みは新規セッションを作るときだけ（`M.open` の非復元経路）。非表示からの復元では再読込・trust 確認・警告の再出力をしない。キャッシュもしない。
- `/pin` / `/unpin` は `state.stickies` だけを変え、ファイルへ書き戻さない。非表示では維持し、`/quit` 後やバッファ消失後の新規セッションではファイル由来の既定に戻る（`/clear` では維持）。
- `/clear` はスティッキーを維持する（既存挙動）。
- 詳細な hide/restore の境界は [hide-restore-spec.md](hide-restore-spec.md)。

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/stickies.lua`（新規） | `PATH` / `parse` / `is_valid_token` / `validate` / `notice_lines` / `default_deps` / `load` を追加する。 |
| `lua/ai-chat/chat.lua` | 新規セッション作成経路（`M.open` の非復元経路）で入出力バッファ生成後・`update_winbar` 前に `stickies.load(vim.fn.getcwd())` を呼び、`state.stickies` と警告ブロックを設定する。復元経路では呼ばない。 |
| `lua/ai-chat/commands.lua` | `M.CMD_PIN_ERROR` を追加し、`handlers.pin` と `stickies.notice_lines` が同じ文言を使う。 |
| `test/lua/stickies_test.lua`（新規） | `parse` / `is_valid_token` / `validate` / `notice_lines` / `load` の単体テスト。 |
| `test/lua/chat_test.lua` | open 連携（winbar・送信 payload・警告・trust・セッション・再 open・workflow 1 回付与）。hide/restore では復元時に再読込・trust 確認・警告再出力をしないこと、`/quit` やバッファ消失後の新規セッションで再読込されることを検証する。 |

## 決定事項

- パーサはスキル front matter と同様の行単位の簡易実装とし、YAML ライブラリ依存は追加しない。
- サブセット外はファイル全体を無効化する。無効トークン（未知型・引数不足・`@cmd:`）は個別スキップと区別する。
- 行末の CR（CRLF）は無視する。値なしの `-` は空値として扱い、`<empty>` のトークン警告にする（ファイル全体は無効にしない）。
- `@sel` は選択範囲から開いたセッションでだけ内容を持つ。通常の `:AiChat` では空になるため、`@sel` が既定スティッキーに含まれていれば open 時に警告（`stickies.SEL_WARNING`）を 1 行出す。スティッキー自体は残す。
- 引数に空白を含むトークンは無効とする。`apply_stickies` がトークンを空白区切りで連結するため、空白入りは 1 個のスティッキーとして機能しない。
- 空のリスト値は未知トークンとしてスキップし、警告では `<empty>` と表示する。
- 重複判定は文字列の完全一致で行う（種類単位では同一視しない）。
- 警告文言は要件が指定した `@cmd` 以外は本仕様で定める（上記「trust と警告」）。出力ペインに出す。
