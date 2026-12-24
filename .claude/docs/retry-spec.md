# simple-ai-chat.nvim: 直前リクエストの再生成（`/retry`）仕様

## 目的

直近の通常チャット要求を、履歴を重複させずに再生成できるようにする。

- `/retry`: 直近の user プロンプトをそのまま再送し、直近の assistant 応答を新しい応答で置き換える。
- `/retry <text>`: 直近の user プロンプトを `<text>` に置き換えて再送する（編集再送）。
- どちらも、同じ user / assistant のやり取りを履歴に二重に積まない。

対象は通常チャットの要求だけとし、`/workflow` の step は対象外とする。

## 変更不要な箇所

- 通常送信の経路: `lua/ai-chat/chat.lua` の `M.send`、`lua/ai-chat/chat.lua` の `run_request`、`lua/ai-chat/job.lua` の `job.start` と Deno プロトコル（stdin JSON / stdout delta + `[DONE]` / stderr）は変えない。
- `state.messages` の意味: `{ role = "user" | "assistant", content = string }` の配列で、通常チャットの履歴だけを保持する。system は含めない。新規セッション作成時（`M.open` の非復元経路）に空にする（非表示からの復元では保持）。
- `state.prompt_history` と `<Up>` / `<Down>`（`chat.lua` の `history_prev`、`chat.lua` の `history_next`）の挙動は変えない。`/retry` 自体は `prompt_history` に追加しない。
- `/clear`（`lua/ai-chat/commands.lua` の `handlers.clear`）の `state.messages` クリアは変えない。
- `/workflow` の実行モデル（各 step は独立した `messages` で、`state.messages` を参照・更新しない）は変えない。
- 入力ペインの既存キーマップ（`chat.lua` の `setup_input_keymaps`）と送信ガード（`chat.lua` の `state.job_id or state.workflow`）は変えない。
- `@` コンテキストの 7 種類（`@buf` / `@bufs` / `@sel` / `@file:<path>` / `@diag` / `` @cmd:`<command>` `` / `@skill:<name>`）と `context.lua` の `extract_tokens` の解析は変えない。`/retry <text>` は既存の展開経路を使う（引数なしの `/retry` は `@skill:` も再展開しない）。
- 差分適用（`ga` / `gA`）は変えない。`/retry` は出力ペインの差分ブロックに触れない。
- 出力ペインの `filetype=ai-chat` / Markdown / `nomodifiable` / 追記のみは変えない。

## 設計

### 用語

| 用語 | 意味 |
| --- | --- |
| 対象 user | `state.messages` の末尾から見て最後の `role = "user"` のメッセージ |
| 直近 assistant | 対象 user より後ろにある `role = "assistant"` のメッセージ。通常は 0 個または 1 個 |
| 通常チャット要求 | `M.send` が `commands.handle` を通さずに送信した要求。`/workflow` の step は含まない |

### 履歴の形と不変条件

通常送信後、`state.messages` は次のいずれかになる。

1. `[..., { user: U }]` — 応答が空、またはエラー・中断で assistant が積まれていない
2. `[..., { user: U }, { assistant: A }]`

`M.send` は user を 1 回だけ追加し、`on_done` で本文が空でなければ assistant を追加する。

不変条件（形式仕様 `invNoDuplicateLastPrompt` に対応）:

- 直近 user のコピーは常に 0 個または 1 個。
- `/retry` と `/retry <text>` は新しい user を追加しない。既存の対象 user をそのまま使うか、置換する。
- assistant は置換する（古い assistant を残して新しい assistant を追加しない）。

対象 user は通常送信経路で追加され、同じ経路で `state.prompt_history` にも原文が 1 件追加される。`/retry <text>` も同じ経路で両方に追加するため、対象 user があるときは `state.prompt_history` の末尾が対応する原文になる。

### `/retry`（引数なし）

前提: セッションが生きている（`has_session()`。非表示でも可）、`state.job_id` と `state.workflow` がない、対象 user がある。非表示中の公開 `M.retry` はバッファを書き換えて同じセッションで実行し、ウィンドウを開かない。

手順:

1. `state.messages` の末尾が `role = "assistant"` なら、それを 1 個取り除く。
2. 出力ペインに次の順で追記する（既存の `user_lines` と同じ体裁）。
   - `**You** (retry):`
   - 空行
   - `state.prompt_history` の末尾の文字列（送信時の原文。`@` 展開前）
   - 空行
   - `**<current_model>**:`
   - 空行
3. `run_request` に、現在の `state.messages`（対象 user を含む）を渡す。system は通常送信と同じ `build_system(state.system, nil, nil, state.summary)` を使い、`/compact` の要約を含める。
4. `on_done` で本文が空でなければ、`{ role = "assistant", content = text }` を `state.messages` に追加する。

- 送信内容は `state.messages` に保存済みの user content をそのまま使う。`@cmd` の再実行、`@` コンテキストの再展開、スティッキーの再付与は行わない（形式仕様 `retryScenario`）。
- `state.prompt_history` は変更しない。`history_index` は通常送信と同じく `nil` にし、`state.workflow_edit_start` も `nil` にする。
- ヘッダ `**You** (retry):` は再送であることを示す。`@cmd` の出力ブロックは再実行しないため再表示しない。

### `/retry <text>`（編集再送）

前提: `/retry` と同じ。`<text>` はコマンド名以降の全文（複数行を含む）。

手順:

1. `state.messages` の末尾が assistant なら取り除く。
2. 対象 user を 1 個取り除く（末尾の 1 往復を取り除く）。
3. `<text>` の前後の空白を trim し、空なら `/retry`（引数なし）として扱う。
4. 通常送信と同じく `apply_stickies(<text>)` → `context.build_user_content` の順で content と `cmd_blocks` を作る。`@cmd` はここで実行される（編集再送は新しい通常チャット要求のため）。
5. `state.prompt_history` に `<text>` を追加し、`history_index = nil`、`state.workflow_edit_start = nil` にする。
6. 出力ペインに `**You** (retry, edited):`、空行、`<text>`、空行、`cmd_blocks`、`**<current_model>**:`、空行を追記する。
7. `{ role = "user", content = user_content }` を `state.messages` に追加し、system を通常送信と同じ `build_system(state.system, nil, nil, state.summary)` で組み立てて `run_request` を実行する。
8. `on_done` で assistant を追加する（`/retry` と同じ）。

- 4 の展開は非同期で、履歴の置き換え（1・2・7）は展開が終わってから行う。展開を `<C-c>` でキャンセルしたときは、履歴を変えない（[async-context-spec.md](async-context-spec.md)）。
- `<text>` はスラッシュコマンドとして再解釈しない。`/retry /compact` は `/compact` を実行せず、文字列 `/compact` を user プロンプトとして送る。
- 編集再送後も直近 user は 1 個、assistant は高々 1 個（形式仕様 `editScenario`）。

### 対象がない場合

`state.messages` に `role = "user"` がない場合（チャット開始直後、`/clear` 後、`/compact` 後など）は、リクエストを送らず、出力ペインに次を追記する。

```text
[ERROR] /retry: no previous request
```

`/retry <text>` でも同じメッセージを使う（置換対象がないため）。

### 実行中・workflow 実行中

`M.send` は入力の読み取りより前に `is_busy()`（`state.job_id` / `state.workflow` / `state.expansion`）を確認し、真なら何もせずに返る。したがって `/retry` / `/retry <text>` は、通常送信・再生成・`/workflow` の実行中にはコマンドとして処理されず、入力バッファもクリアされない。実行中の二重リクエストは発生しない。

`/retry` 自体が開始したリクエストも `state.job_id` を持つため、完了・エラーまで次の `/retry` は受け付けない。公開 `M.retry` は `has_session()` で判定し、非表示でも同じガードで動作する。非表示中の最終完了は `vim.notify`（INFO・title `ai-chat`、文言 `Response complete (chat hidden)`）で 1 回通知する（`/retry` は `hook_ctx` を持たないため常に最終完了）。

### エラー・中断後

- `run_request` の `on_error`は `state.job_id` を `nil` に戻すが、`state.messages` は変更しない。したがって対象 user は残り、`/retry` で再生成できる。
- `<C-c>`（`M.stop_job`）で中断した場合も、assistant は `on_done` でしか追加されないため、`state.messages` は対象 user で終わる。再生成できる。
- ストリーミング中に表示された途中までの本文は出力ペインに残るが、`state.messages` には入らない。
- `on_done` で本文が空だった場合は assistant を追加しない。対象 user は残るため再生成できる。
- エラー後に最後が assistant になっている場合は、`/retry` がその assistant を取り除いてから再送する。

### コマンドと配線

| 箇所 | 変更 |
| --- | --- |
| `lua/ai-chat/commands.lua` | `handlers.retry` を追加し、`ctx.retry(full_rest)` に委譲する。 |
| `lua/ai-chat/chat.lua` | `build_cmd_ctx(opts)` に `retry = function(full_rest) M.retry(opts, full_rest) end` を追加する。`M.retry(opts, full_rest)` を追加する。 |
| `lua/ai-chat/init.lua` | 変更なし（スラッシュコマンドとして入力ペインから到達する）。 |
| `plugin/ai-chat.lua` | 変更なし。 |

専用のキーマップは追加しない。到達経路は入力ペインで `/retry` または `/retry <text>` を入力し、`<CR>` / `<C-CR>` で送信する既存経路。

### 形式仕様との対応

| 形式仕様 | 対応 |
| --- | --- |
| `retryScenario` | `/retry` 後も `lastPromptCopies = 1`、`conversation = active` |
| `editScenario` | `/retry <text>` 後も `lastPromptCopies = 1`、`conversation = active` |
| `invNoDuplicateLastPrompt` | 対象 user を追加せず、assistant だけを置換する |
| `responseGeneration < 3` | モデル検査の有限化。製品上の再生成回数上限は設けない（「決定事項」） |

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/commands.lua` | `handlers.retry` を追加する。未知コマンドの挙動は変えない。 |
| `lua/ai-chat/chat.lua` | `M.retry(opts, full_rest)` を追加する。`build_cmd_ctx(opts)` に `retry` を追加する。system は `build_system(state.system, nil, nil, state.summary)` で組み立て、`/compact` の要約を反映する。出力用の `user_lines` をラベル付きに一般化し、通常送信と workflow は `"You"`、`/retry` は `"You (retry)"`、`/retry <text>` は `"You (retry, edited)"` を渡す（`**You**:` の表示は変えない）。 |
| `lua/ai-chat/init.lua` | 変更なし。 |
| `plugin/ai-chat.lua` | 変更なし。 |

- `M.retry` は、対象検証 → 古い assistant の除去 → 編集再送なら user の置換 → 表示 → `run_request`、の順に分ける。
- `run_request` の `on_done` は `M.send` と同じく、本文が空でなければ assistant を追加する。
- 出力の組み立ては `M.send` と共通のヘルパーに寄せ、`/retry` 用のラベルだけを変える。

### テスト（実装時）

- `test/lua/commands_test.lua`: `/retry` が `ctx.retry(full_rest)` を呼ぶこと、未知コマンドの挙動が変わらないこと。
- chat 系テスト（新規または既存）: `state.messages` の末尾 assistant の除去、対象 user の再利用、`/retry <text>` の置換、対象なしのエラー、`on_done` の assistant 追加を、`run_request` をスタブ化して検証する。
- `/compact` 成功後に通常送信を 1 回行い、`/retry` と `/retry <text>` の送信 system に `## これまでの会話の要約` が含まれることを、`run_request` をスタブ化して検証する。
- 実行中ガード（`state.job_id` / `state.workflow`）は `M.send` の既存分岐のため、コマンドが呼ばれないことを検証する。
- 同一セッションで `/retry` を 2 回実行し、user が増えないことを確認する（存続するセッション状態の連続観測）。
- UI（出力ペインの実際の追記）と実 API は手動確認とする。

## 決定事項

- 引数なしの `/retry` は保存済みの user content を再送する。`@` を再展開しない（`@cmd` の副作用を繰り返さないため）。
- 表示用の原文は `state.prompt_history` の末尾から取る。新しい `state.last_prompt` は追加しない（user 追加と `prompt_history` 追加が同じ送信経路で行われるため）。
- `/retry <text>` は通常送信と同じ経路（スティッキー・`@` 展開）を通る。編集再送は新しい要求だから。
- `/retry <text>` の表示ヘッダは `**You** (retry, edited):` とし、引数なしの `**You** (retry):` と区別する。
- 再生成回数の製品上限は設けない。形式仕様の `responseGeneration < 3` はモデル検査の有限化。
- `/retry` は通常チャット専用で、`/workflow` の step は対象にしない。
- `state.messages` を唯一の履歴の正本とし、`/retry` 用の別コピーを持たない。
