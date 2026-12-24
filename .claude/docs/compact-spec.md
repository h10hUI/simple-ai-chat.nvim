# simple-ai-chat.nvim: `/compact`（履歴の要約圧縮）仕様

## 目的

会話履歴を要約して圧縮する `/compact` を追加する。

- 要約はセッション内に保持し、以降の通常チャットの system に付与する。
- 要約後も通常チャットを続けられる。
- 既存の `/clear` との関係を明確にする。

## 変更不要な箇所

- Deno の都度起動とプロトコル（stdin JSON / stdout delta + `[DONE]` / stderr）。要約も 1 リクエストとして同じ経路を使う。
- `state.messages` を通常チャットの履歴の正本とする。要約を合成 user / assistant メッセージとして `state.messages` に積まない。
- 通常送信の経路（`chat.lua` の `M.send`、`chat.lua` の `run_request`）。
- `build_system` の既存の順序（`BASE_SYSTEM` → `CLAUDE.md` → persona → `/system` → notice）。要約は通常チャットのときだけ、`CLAUDE.md` の後・persona の前に挿入する。
- `/clear` の既存の挙動（`state.messages` と `state.workflow_edit_start` のクリア、`--- cleared ---` の表示）。`state.summary` のクリアだけ追加する。
- `/workflow` の実行モデル。workflow の step は要約を system に付与しない。
- 差分適用（`ga` / `gA`）と `@` コンテキストの 7 種類（`@buf` / `@bufs` / `@sel` / `@file:<path>` / `@diag` / `` @cmd:`<command>` `` / `@skill:<name>`）は変えない。`/compact` はこれらに触れない。要約生成の system にスキル一覧は入れない。
- 出力ペインの仕様。
- 入力ペインの既存キーマップと送信ガード（`M.send` の `state.job_id or state.workflow` 確認）。

## 設計

### 状態

| 状態 | 型 | 意味 |
| --- | --- | --- |
| `state.summary` | `string` or `nil` | `/compact` で作られた要約。セッションスコープ。`nil` なら要約なし |
| `state.messages` | array | 通常チャットの履歴。`/compact` 成功時に空にする |

- `state.summary` は新規セッション作成時に `nil` に初期化する。非表示・復元では保持し、`/quit` による破棄で消える。`/clear` でも `nil` にする。
- 形式仕様の会話状態との対応:
  - `empty`: `state.messages` が空で `state.summary` が `nil`。
  - `active`: `state.messages` が空でなく、`state.summary` が `nil`。
  - `compacted`: `state.summary` が `nil` でない（`state.messages` は空でもよい）。
  - 3 状態は排他である。
- 不変条件: `compacted` では要約が存在する（`invCompactHasSummary`）。`empty` では要約が存在しない（`invEmptyHasNoSummary`）。

### 実行条件

`/compact` は入力ペインから送信する。`M.send` は `state.job_id` または `state.workflow` がある間、コマンドを処理しない。したがって実行中・workflow 中は `/compact` を受け付けない。非表示中の公開 `M.send` は no-op のため入力経路では起動されないが、公開 `M.compact(opts)` は `has_session()` と既存ガードを満たせば非表示でも同じセッションで動作し、ウィンドウを開かない。`/compact` は非表示完了通知の対象外。

状態ごとの扱い:

| 条件 | 動作 |
| --- | --- |
| `state.job_id` がある | コマンドを処理しない。入力もクリアしない |
| `state.expansion` がある（`@` の展開中） | 同上 |
| `state.workflow` がある | コマンドを処理しない。入力もクリアしない |
| `full_rest` が空でない | 出力ペインに `[ERROR] /compact takes no arguments` を表示し、リクエストを送らない |
| `state.messages` が空 | 出力ペインに `[ERROR] /compact: no conversation history` を表示し、リクエストを送らない |
| 上記以外 | 要約を生成する |

`/compact` 成功後は `state.messages` が空になるため、続けて `/compact` を実行すると `no conversation history` になる。新しい通常チャットを送ると `state.messages` が増えるため、再度 `/compact` できる。

### 要約の生成

- system は専用の `COMPACT_SYSTEM` を使う。`BASE_SYSTEM`（SEARCH/REPLACE 指示）、`CLAUDE.md`、persona、`/system`、workflow の notice は付けない。要約に不要な指示を混ぜないため。
- user メッセージは 1 件で、次の内容を並べたトランスクリプト。
  - `state.summary` があれば、`## これまでの会話の要約` とその本文。
  - `state.messages` の各メッセージを、`[user]` / `[assistant]` の見出しと本文で順に並べる。
- モデルは通常送信と同じ `current_model(opts)`（`state.session_model or opts.model`）。
- `run_request` に `{ model, system = COMPACT_SYSTEM, messages = { { role = "user", content = transcript } }, label_prefix = "compact: " }` を渡す。
- 出力ペインには、開始時に `--- compact: summarizing <n> messages ---`（`<n>` は `state.messages` の件数）を追記し、要約をストリーミング表示する。`**You**:` のトランスクリプトは表示しない。
- `on_done(text)`:
  - `text` が空または空白だけなら、状態を変更せず、出力ペインに `[ERROR] /compact: empty summary` を追記し、`vim.notify` でエラーを出す。
  - それ以外なら `state.summary = text`、`state.messages = {}`、`state.history_index = nil` にし、出力ペインに `--- compacted ---` を追記する。
- `on_error`: `run_request` が既存の `[ERROR]` 表示と `vim.notify` を行う。状態（`state.messages` / `state.summary`）は変更しない。部分的な要約は採用しない。
- usage は既存の `run_request` の表示に従う。`--- compacted ---` は要約本文の後の、既存の usage 表示順を変えない位置に追記する。

### 要約の利用

- 通常送信（`M.send`）の system は、次の順で組み立てる。
  1. `BASE_SYSTEM`
  2. `CLAUDE.md`
  3. `## これまでの会話の要約`（`state.summary` があるときだけ）
  4. persona（通常送信では空）
  5. `/system`（`state.system`）
  6. notice（通常送信では空）
- 実装では `build_system(user_system, persona, notice, summary)` のように要約を渡し、`build_system` が `state.summary` を直接読まない。workflow の呼び出しは要約を渡さない。
- 要約は送信のたびに読む。キャッシュしない。
- 要約は `/clear` または次の `/compact` 成功まで保持する。次の `/compact` は既存の要約と新しい `state.messages` を合わせて新しい要約を作り、置き換える。
- `/workflow` の step には要約を付けない。step は独立した `messages` で実行され、チャット履歴を参照しないため。

### `/clear` との関係

`handlers.clear`は次を行う。

- `state.messages = {}`
- `state.summary = nil`
- `state.workflow_edit_start = nil`
- 出力ペインに `--- cleared ---` を追記

要約も会話状態の一部として消す。`/clear` 後は `empty` に戻る（形式仕様 `clearScenario`）。

### 失敗・中断

| 状況 | 状態 | 表示 |
| --- | --- | --- |
| API エラー | `state.messages` / `state.summary` を変更しない | 既存 `run_request` の `[ERROR]` と `vim.notify` |
| ストリーム中断（`<C-c>`） | 状態を変更しない | 既存の中断動作（`on_error` / `on_exit`） |
| 空の要約 | 状態を変更しない | `[ERROR] /compact: empty summary` |
| 対象なし | 状態を変更しない | `[ERROR] /compact: no conversation history` |
| 引数あり | 状態を変更しない | `[ERROR] /compact takes no arguments` |

### 形式仕様との対応

| 形式仕様 | 対応 |
| --- | --- |
| `compactScenario` | `active` → `compacted`、要約あり、直近プロンプト 0 |
| `clearScenario` | `compacted` → `empty`、要約なし |
| `sendNew`（compacted） | 通常送信は要約を保持したまま続く |
| `invCompactHasSummary` | `/compact` 成功時は必ず `state.summary` を設定する |
| `invEmptyHasNoSummary` | `/clear` と新規セッション作成で `state.summary = nil`（非表示からの復元では保持） |

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/chat.lua` | `COMPACT_SYSTEM` を追加する。新規セッション作成時に `state.summary = nil` を初期化する（復元では保持）。`build_system` に要約を渡す経路を追加する。`M.compact(opts, full_rest)` を追加する。`build_cmd_ctx(opts)` に `compact` を追加する。 |
| `lua/ai-chat/commands.lua` | `handlers.compact` を追加し、`ctx.compact(full_rest)` に委譲する。`handlers.clear` で `state.summary = nil` を追加する。 |
| `lua/ai-chat/init.lua` | 変更なし（スラッシュコマンドとして到達する）。 |
| `plugin/ai-chat.lua` | 変更なし。 |

- `M.compact` は、引数検証 → 対象検証 → トランスクリプト作成 → `run_request` → 成功時の状態更新、の順に分ける。
- `M.send` の system 組み立ては、`build_system` に要約を渡す 1 箇所に集約する。workflow 側は要約を渡さない。
- 要約を `state.messages` のメッセージとして積む実装は行わない。

### テスト（実装時）

- `test/lua/commands_test.lua`: `/compact` が `ctx.compact(full_rest)` を呼ぶこと、`/clear` が `state.summary` を消すこと。
- chat 系テスト: `M.compact` の対象なし・引数あり・空要約・成功時の状態更新を、`run_request` をスタブ化して検証する。成功時に `state.messages` が空になり `state.summary` が設定されること、失敗時に両方が変わらないことを確認する。
- `build_system` のテスト: 要約があるとき `## これまでの会話の要約` が `CLAUDE.md` の後・`/system` の前に入ること、workflow の呼び出しでは入らないこと。
- 同一セッションで「送信 → `/compact` → 次の送信」を通し、次の送信の system に要約が入ることを確認する（存続するセッション状態の連続観測）。
- 実 API・UI は手動確認とする。

## 決定事項

- 要約は `state.summary` に保持し、次の通常チャットの system に `## これまでの会話の要約` として付与する。要約を合成 user / assistant メッセージとして `state.messages` に積む方式は採らない（履歴を文字通りの履歴に保つため）。
- 要約生成には専用の `COMPACT_SYSTEM` を使い、`BASE_SYSTEM` / `CLAUDE.md` / persona / `/system` を混ぜない。
- 要約は出力ペインにストリーミング表示し、完了時に `--- compacted ---` を追記する。要約を非表示にしない。
- `/compact` 成功時に `state.messages` を空にし、要約に置き換える。要約後の通常チャットは要約 + 新しい user で続く。
- `/clear` は `state.messages` と `state.summary` の両方を消す。
- `state.messages` が空のときは `/compact` しない（`no conversation history`）。成功直後の再実行も同じ。
- 要約生成の失敗・中断・空要約では状態を変更しない。
- workflow の step には要約を付けない。
- 自動 compact や履歴長の閾値は設けない（要求にない）。
- 要約の長さ上限・トランスクリプトの切り詰めは設けない（要求にない。必要になったら別仕様）。
- 要約は非表示にしても保持し、`/quit` によるセッション破棄で消える。`/compact` の完了は非表示完了通知の対象にしない（通常チャットの完了通知は `request_chat` の最終完了のみ）。
- 形式仕様の `conversation` / `summary` はモデル上の抽象状態であり、実装では `state.messages` と `state.summary` で表現する。
