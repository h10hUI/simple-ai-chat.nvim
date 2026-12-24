# simple-ai-chat.nvim: チャットの非表示と復元（hide/restore）仕様

## 目的

チャットの「閉じる」をウィンドウの非表示にし、入出力バッファとセッション状態（会話履歴・スティッキー・要約・モデルの上書き・system・入力中の下書き・プロンプト履歴・workflow の HUD／再開状態）を保持したまま、実行中の通常チャット応答と workflow を裏で継続させる。

- `<leader>aq` / `:AiChatClose` / `M.close()` は非表示にする。
- `M.open()` / `toggle_focus` / `open_with_sel` は、セッションが生きていれば既存バッファを新しい 2 ウィンドウへ再アタッチして復元する。
- セッションの破棄は `/quit` に残す。
- 非表示中の完了を `vim.notify`（INFO・title `ai-chat`）で 1 回通知する。

## 変更不要な箇所

- `deno/` と `lua/ai-chat/job.lua`：プロトコル・プロセス起動は変えない。
- `lua/ai-chat/hooks.lua`：Stop フックの実行・1 回再送の仕組みは変えない。
- `lua/ai-chat/stickies.lua` / `context.lua` / `diff.lua` / `workflow.lua`：読み込み・展開・差分・実行モデルは変えない。
- `/clear`（`commands.handlers.clear`）の挙動：変更しない。
- 公開 API（`lua/ai-chat/init.lua`）とユーザーコマンド・キーマップ（`plugin/ai-chat.lua`）：新しい入口は追加しない。
- 出力ペインの構造・キーマップ、`apply_*` と `resume_workflow` の到達経路：変更しない。
- Neovim プラグイン依存、プロセス終了をまたぐセッション永続化：追加しない。

## 設計

### セッションの生存判定

| 述語 | 条件 | 意味 |
| --- | --- | --- |
| `is_visible()` | `state.output_win` と `state.input_win` が両方とも有効なウィンドウ | チャットが表示されている |
| `has_session()` | `state.output_buf` と `state.input_buf` が両方とも有効なバッファ | セッションが生きている（非表示中も真になりうる） |

- 非表示かつ `has_session()` が真なら、バッファと `state` を保持した隠れたセッションがある。
- どちらかのバッファが外部から削除・無効化されて `has_session()` が偽になった場合は、次のオープンで新しいセッションを作る。

呼び出し元の対応:

| 呼び出し元 | 述語 | 理由 |
| --- | --- | --- |
| `M.open` の先頭ガード | `is_visible()` | 表示中なら入力ペインへフォーカスするだけ |
| `M.open` の復元判定 | `has_session()` | 隠れたセッションがあれば復元、なければ新規 |
| `toggle_focus` | `is_visible()` | 非表示なら `M.open` で復元 |
| `open_with_sel` | `is_visible()` | 非表示なら `M.open(opts, true)` で復元／新規 |
| `M.send` | `is_visible()` | 非表示中の公開 `send` は no-op |
| `M.retry` / `M.compact` | `has_session()` | 既存の `state.job_id` / `state.workflow` ガードを維持したうえで、生存セッションなら動作する |
| `M.resume_workflow` | `has_session()` | 既存ガードを維持する（到達経路は出力ペインの `R` のみ） |
| `apply_workflow_finish` の自動 diff | `is_visible()` | 非表示中は UI を開かない |

### 非表示（hide）

- `<leader>aq` / `:AiChatClose` / `M.close()` は、入力・出力の 2 ウィンドウだけを閉じる。
- バッファ、`state`、`state.hud_augroup`（`BufWinEnter` autocmd）、実行中のジョブ・spinner・workflow は保持し、非表示の出力バッファへの書き込みを続ける。
- `state.input_win` / `state.output_win` は閉じた後に `nil` にする。すでに非表示またはセッションなしの場合は何もしない。
- 新しい状態や専用コマンドは追加しない。

### 破棄（destroy）

内部関数 `destroy_session()` が次を行う。

1. spinner を停止する。
2. 実行中ジョブがあれば `job.stop()` して `state.job_id` を消す。`@` の展開中なら、それも止める（[async-context-spec.md](async-context-spec.md)）。
3. 有効な入出力ウィンドウを閉じる。
4. 有効な入出力バッファを `force` で削除する。
5. `state.hud_augroup` を削除する。
6. `reset_state()` で `state` を空にし、セッション世代を進める。

- `/quit` は `commands.handlers.quit` → `ctx.destroy()` → `destroy_session()` で破棄する。
- `/clear` は変更しない（履歴・要約・workflow 状態のみクリアし、セッション・バッファ・スティッキーを維持）。
- 新規セッションを作る `M.open` は、残存する古い state・ジョブ・ウィンドウ・バッファ・augroup があれば `destroy_session()` で破棄してから初期化する。

### 復元（restore）

`M.open(opts, has_sel)` は 3 分岐にする。

1. `is_visible()` が真：`focus_input()` のみ。
2. `has_session()` が真：既存セッションを復元する。
3. それ以外：`destroy_session()` で残骸を破棄してから新規セッションを作る。

復元手順:

1. 部分的に残る有効な旧入出力ウィンドウを閉じる（バッファは `bufhidden = "hide"` で保持される）。
2. 新規オープンと同じ規則で現在のタブに 2 ウィンドウを作る。
   - `topleft vsplit`、幅 `math.floor(vim.o.columns * opts.window.width)`
   - その下に `rightbelow split`、高さ `opts.window.input_height`
   - ウィンドウローカル設定（`number` / `relativenumber`、入力ペインは `signcolumn` / `winfixheight`）を新規と同じ値にする。
3. `state.output_buf` / `state.input_buf` を新しいウィンドウへ `nvim_win_set_buf` で再アタッチする。
4. `update_winbar()`（`state.stickies` から入力 winbar）と `update_output_winbar()`（`state.hud` から出力 winbar）を呼ぶ。`BufWinEnter` の既存 autocmd はセッション生存期間中そのまま使う。
5. `focus_input()` で入力ペインへフォーカスする。

- 復元時は `state` をリセットしない。`state.origin_win` は、元のウィンドウがまだ有効でカレントタブにある間は上書きしない。閉じられた・別タブにある場合は、復元時にフォーカスしているウィンドウへ更新する（`@buf` / `@sel` / 差分適用の対象が無効にならないようにする）。復元後は出力ペインを末尾へスクロールする。`M.close()` は片方のウィンドウだけ残っている場合も残りを閉じる。
- 復元時は `stickies.load()` を呼ばず、trust 確認・既定スティッキー警告・`@sel` 警告を再実行しない。
- バッファ内容（会話履歴・入力中の下書き・出力ログ）、バッファローカルキーマップ、`hud_augroup` は保持される。

新規セッション作成は既存の初期化経路を通す。

- `origin_win` の記録、`state` 各フィールドの初期化、`stickies.load(vim.fn.getcwd())`、trust 確認・既定スティッキー警告・`@sel` 警告の出力、バッファ・キーマップ・augroup の作成を行う。
- `open_with_sel` 由来の新規作成では従来どおり `@sel` 警告を抑止する。

`toggle_focus(opts)`:

- 非表示なら `M.open(opts)` で復元し、フォーカスは入力ペイン。
- 表示中なら従来どおり入出力ペイン間でフォーカスを切り替える。

`open_with_sel(opts, sel)`:

- `is_visible()` が偽なら `M.open(opts, true)` を呼ぶ（復元または新規）。
- `state.sel = sel` を設定し、入力バッファ 1 行目に `@sel` が含まれていなければ先頭に `"@sel "` を付与する（重複付与しない）。
- 入力ペインへフォーカスする。

### バッファ消失とセッション世代

- 非表示中に入力バッファのみ／出力バッファのみ／両方が外部削除・無効化されると `has_session()` が偽になる。次の `M.open()` は `destroy_session()` で古い state・ジョブ・残存ウィンドウ・有効な残存バッファ・augroup を破棄し、既定スティッキーを改めて読み込む新規セッションを作る。
- モジュールローカルの世代カウンタ `session_generation` を `reset_state()` ごとに進める。
- `run_request` は開始時の世代を捕捉し、`vim.schedule` で実行される `on_text` / `on_done` / `on_error` / `on_usage` / `on_exit` で世代が変わっていれば何もしない。
- `request_chat` の `on_complete` は世代が変わっていれば何もしない。
- workflow の env は開始時の世代を捕捉し、`request` / `print` / `mark_edit_start` / `check_edit` / `hud` / `finish` / `candidates` が古い世代なら state やバッファへ書き込まず、`apply_workflow_finish` からスケジュールした自動 diff も世代と表示状態を確認する。
- これにより旧ジョブ・旧 workflow の完了が新しいセッションの state・バッファ・通知へ混入しない。

### 完了通知

非表示中に通常チャットの応答または workflow が完了したら、`vim.notify(message, vim.log.levels.INFO, { title = "ai-chat" })` を 1 回だけ出す。表示中の完了挙動とエラー通知は変えない。

#### 通常チャット

- `request_chat` の `on_complete` で Stop フックを評価する。
- 再送を開始しない場合に限り、非表示なら INFO 通知を 1 回出す。
  - `hook_ctx` なし（`/retry`）、イベントなし、Stop が allow、Stop の失敗、`resend_count == 1` での block は最終完了として通知する。
  - `decision == "block"` かつ `resend_count == 0` で再送を開始する場合は中間完了として通知しない。再送後の最終完了で 1 回だけ通知する。
- 通知文言は `Response complete (chat hidden)` とする。
- `run_request` の `on_error` は従来どおり `[ERROR]` 行と ERROR 通知を行い、完了通知は出さない。

#### workflow

- `apply_workflow_finish(info)` で判定する。
- 表示中は従来どおり。
  - 候補あり：チャットペインにフォーカスがあれば `gA` と同じ diff キューを開く。それ以外は既存の候補通知を出す。
  - 候補なし：通知しない。
- 非表示中の候補あり：既存の候補通知 `Workflow <RESULT>: <n> candidate block(s). Use gA in the output pane.` のみを 1 回出し、完了通知を重複させない。
- 非表示中の候補なし（COMPLETE / ABORT）：`Workflow <RESULT> finished (chat hidden)` を INFO 通知で 1 回出す。API エラー ABORT でも既存の ERROR 通知はそのまま残り、この完了通知も出る。
- ユーザー中断（`state.workflow.cancelled`）の既存動作は壊さない。

### 非表示中の操作

- 公開 `M.send(opts)` は非表示なら何もしない（ジョブ開始・ウィンドウ表示・バッファ変更を起こさない）。復元は `open` / `toggle_focus` / `open_with_sel` からのみ行う。
- 非表示中の Stop フック再送は、送信時に保存した `hook_ctx`（設定・依存）、`state.messages`、バッファを使い、同じセッションのままウィンドウを開かずに動作する。設定の再読込・`@` の再展開はしない。
- `M.retry` / `M.compact` は既存の `state.job_id or state.workflow` ガードを維持し、`has_session()` で判定する。`M.resume_workflow` も既存ガードを維持し、`has_session()` を使う。これらはウィンドウを暗黙に開かない。
- `apply_*` と `resume_workflow` のキーマップ入口は出力ペインのみで、非表示中は到達しない。

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `.claude/docs/hide-restore-spec.md`（新規） | 本仕様を追加する。 |
| `lua/ai-chat/chat.lua` | `session_generation` と `reset_state()` での更新、`is_open()` → `is_visible()` 改名と `has_session()` 追加、`destroy_session()` 切り出し、`M.close()` の非表示化、ウィンドウ構築の共通化と `M.open` の 3 分岐（表示中・復元・新規）、`toggle_focus` / `open_with_sel` / `send` / `retry` / `compact` / `resume_workflow` の述語整理、`run_request` / `request_chat` / `make_workflow_env` / `apply_workflow_finish` の世代ガード、通常チャットと workflow の非表示完了通知、`build_cmd_ctx` の `destroy` 追加。 |
| `lua/ai-chat/commands.lua` | `handlers.quit` を `ctx.destroy()` に変更する。`handlers.clear` は変更しない。 |
| `test/lua/chat_test.lua` | 破棄ヘルパー導入、`open()` ヘルパーを破棄→新規に更新、旧「close＝破棄」前提テストの更新、非表示・復元・バッファ消失・`/quit`・完了通知・Stop 再送・workflow 通知・送信 no-op のテスト追加。 |
| `test/lua/commands_test.lua` | `ctx` スタブを `destroy` に合わせ、`/quit` の委譲テストを追加する。 |
| 関連ドキュメント | `overview.md` / `workflow-spec.md` / `default-stickies-spec.md` / `deepseek-provider-spec.md` / `model-show-spec.md` / `compact-spec.md` / `README.md` / `.claude/CLAUDE.md` / `.claude/rules/design-rules.md` の「閉じる＝リセット」記述を非表示（保持）と `/quit`（破棄）の区別に更新する。 |

## 決定事項

- 非表示と破棄を分離する。公開 `M.close()` は非表示専用、破棄は内部 `destroy_session()` と `/quit` のみ。
- セッション本体は `state` と入出力バッファ、ウィンドウは再生成可能な表示資源とする。非表示中もバッファと state は同一実体のまま存続する。
- 復元時は状態をリセットせず、既定スティッキーの読み込み・trust 確認・警告を再実行しない。入力 winbar は `state.stickies` から、出力 HUD は `state.hud` から描画する。
- 復元レイアウトは新規オープンと同一規則を再利用し、元のタブ・ウィンドウ位置は記憶しない。
- バッファ消失時は古い state を破棄して新規セッションを作る。旧非同期コールバックは世代カウンタで無効化する。
- 非表示中の通常チャット完了通知は Stop フックの再送を開始しない最終完了時点で 1 回出す（再送時の中間完了では出さない）。`/retry` も同じ最終完了で通知する。`/compact` は通知対象にしない。
- workflow は候補ありなら既存の候補通知のみ、候補なしの COMPLETE／ABORT なら完了通知を 1 回出す。候補通知と完了通知を二重に出さない。
- エラー通知（`on_error` の ERROR 通知）は従来どおり変更しない。非表示中の workflow エラー ABORT では ERROR 通知に加えて候補なしの完了通知が出る。
- 非表示中の `M.send` は no-op とし、暗黙にウィンドウを開かない。
- 新しいコマンド・キーマップ・公開 API・外部依存・プロセス終了をまたぐ永続化は追加しない。
- 通知文言は本仕様で定めた簡潔なものとし、テストではレベル・title・回数を主に検証する。
