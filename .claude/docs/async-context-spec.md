# simple-ai-chat.nvim: `@cmd` / `@tree` / `@grep:` の非同期展開 仕様

## 目的

`@cmd` / `@tree` / `@grep:` は送信時に `jobwait()` で終了を待つため、1 つにつき最大 10 秒、Neovim 全体が操作できなくなる（`@cmd` が 2 つなら最大 20 秒）。展開を非同期にし、待っている間も編集できるようにする。すべての展開が終わってからリクエストを送る点は変えない。

## 変更不要な箇所

- `deno/*` とプロトコル：Lua 側の展開方法だけが変わる。
- 各トークンの出力形式・上限・タイムアウト（1 トークン 10 秒）・マーカー：従来どおり。
- `/retry`（引数なし）と workflow の再開（`R`）：引き続き `@` を再展開しない。
- フック（`UserPromptSubmit` / `Stop`）：従来どおり同期実行。対象外とする。

## 設計

### 展開の順序

`context.build_user_content(prompt, state, deps, context_opts, on_done)` は戻り値の代わりに `on_done(content, display_blocks)` を呼ぶ。

1. 外部コマンドを使わないトークン（`@buf` / `@bufs` / `@sel` / `@diag` / `@file:` / `@skill:`）を、呼び出した時点で先に展開する。待っている間に編集やフォーカス移動をしても、送信時点の内容が送られる。
2. `@cmd` / `@tree` / `@grep:` を **1 つずつ** 実行する。順番は従来と同じで、種類ごとに `` @cmd:`...` `` → `@cmd:<word>` → `@tree` → `@grep:`、同じ種類の中ではプロンプトに書いた順になる。`@tree` を `@cmd` より前に書いても、`@cmd` が先に実行される。並行実行はしない。副作用のあるコマンド同士が競合しないようにするため。
3. 結果は従来と同じ並びで `on_done` に渡す。

- 2 の対象が無ければ、`on_done` は呼び出し中に同期的に呼ばれる。
- `on_done` は 1 回だけ呼ぶ。キャンセルした場合は呼ばない。
- 戻り値は `{ cancel = function }`。`cancel()` は実行中のジョブとタイマーを止める。
- cwd は呼び出し時点のものを最後まで使う。`autochdir` などで途中に cwd が変わっても影響しない。
- 展開中に想定外の Lua エラーが起きたトークンは `[Error expanding <token>: <理由>]` を本文にし、残りの展開は続ける。

### ジョブの実行と出力の収集

- `jobstart()` の起動・タイムアウト・停止・終了通知は `run_process` の 1 か所にまとめ、`@cmd` と `@tree` / `@grep:` の両方で使う。
- 終了は `on_exit`、タイムアウトはタイマーで検知する。タイムアウトや収集上限で止めたときも、プロセスが終了してから次のトークンへ進む（`SIGTERM` で終わらなければ Neovim が強制終了する）。`jobwait()` は使わない（`vim.system()` は 0.10 以降のため使わない）。
- `@cmd` は stdout と stderr を別々に集め、stdout、stderr の順につなぐ。上限を超えた分は保持しない。
- `@cmd` がタイムアウトしたときは、その時点までの出力に `[timeout after 10s]` を付ける。
- git が使えないときの Lua 走査は、ディレクトリを `fs_scandir` の非同期呼び出しで読み、20ms ごとに処理を譲る。読めないディレクトリは飛ばす。

### 展開中の状態

展開が同期的に終わらなかったとき、`state.expansion` に展開のハンドルを持ち、スピナーに `コンテキスト展開中...` を表示する。

| 操作 | 展開中の動作 |
| --- | --- |
| 送信・`/retry`・`/compact`・`/workflow`・`R` | リクエスト実行中と同じく何もしない（入力は消さない） |
| `<C-c>` | 実行中のコマンドを止め、`[cancelled]` を出力する。リクエストは送らない |
| 非表示（`:AiChatToggle` など） | 展開を続け、終わったらそのまま送信する |
| `/quit` 相当の破棄 | 実行中のコマンドを止める。結果は捨てる |
| チャットのバッファの消失 | 展開が終わっても送信しない |

### 呼び出し元ごとの扱い

- **共通**：`**You**:` とプロンプト原文は展開を始める前に出力ペインへ出す。展開結果とモデル名ヘッダは、展開が終わってから追記する。
- **通常送信**：モデルと system は送信時点の値を使う。`UserPromptSubmit` フックは展開後に実行する（従来と同じ順序）。`state.messages`・`state.last_prompt`・`state.workflow_edit_start`（`gA` の適用候補の範囲）は展開後に更新する。
- **`/retry <text>`**：会話履歴の置き換えと `state.workflow_edit_start` のリセットは展開後に行う。キャンセルしたときは元のまま残る。
- **`/workflow`**：展開後に workflow を開始する。キャンセルしたときは、前回の再開待ち（`state.resume`）を破棄しない。
  開始時の cwd を `run.cwd`（中断後は `state.resume.cwd`）に持ち、全 step と再開で同じプロジェクトの CLAUDE.md を使う。
- **応答の終了待ち**：`Stop` フックが再送するかどうかは Deno プロセスの終了後に決まる。それまでは `state.job_id` を保ち、別の送信や展開を受け付けない。
- キャンセルしたプロンプトは入力履歴に残るので、`<Up>` で呼び出せる。

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/context.lua` | `run_process` を追加し、`context_cmd` / `default_run` をその上に置く。`context_tree` / `context_grep` はコルーチン内で動かし、待つ箇所で `coroutine.yield` する。`build_user_content` をコールバック形式にする |
| `lua/ai-chat/chat.lua` | `expand_context` と `is_busy` を追加する。`send` / `retry` / `run_workflow` を展開前後に分ける。`stop_job` と `destroy_session` で展開を止める |
| `test/lua/context_test.lua` | 固まらないこと・順序・送信時点の内容・キャンセル・タイムアウト・cwd の固定を検証する |
| `test/lua/chat_test.lua` | 展開中のガード・`<C-c>`・非表示・破棄・`/retry <text>` の履歴保持・`/workflow` を検証する |

## 決定事項

- 複数のトークンは並行実行せず、順に実行する。合計の待ち時間は従来と同じだが、その間も操作でき、`<C-c>` で止められる。
- `@file:` は `@cmd` より先に読む。同じプロンプト内の `@cmd` が書き換えたファイルの内容は反映されない（従来は `@cmd` の後に読んでいた）。
- 専用のキャンセルキーは増やさず、`<C-c>` を使う。
