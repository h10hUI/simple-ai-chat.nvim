# simple-ai-chat.nvim: 通常チャットの Claude Code フック仕様

## 目的

プロジェクトの `.claude/settings.json` に宣言された Claude Code 形式の `UserPromptSubmit` / `Stop` コマンドフックを、このプラグインの通常チャットで実行する。`UserPromptSubmit` で得た追加コンテキストをユーザーメッセージ末尾へ注入し、`Stop` が block を返したときは正常完了した応答を 1 回だけ差し戻して再送できるようにする。コマンド実行は Lua 側だけで行い、外部プラグイン依存や Deno 側の変更は追加しない。

## 変更不要な箇所

- `deno/`：プロトコル・API 通信は変更しない。
- `setup()`（`lua/ai-chat/init.lua`）と `.ai-chat/workflows.lua`：フック用の設定項目は追加しない。
- `/retry`（引数あり・なし）・`/workflow` の step・`/compact`：フック対象外のまま変更しない。
- AI の応答に含まれるコマンドの自動実行（tool use）：追加しない。
- 出力ペインの追記のみ・ストリーミング・`nomodifiable`、既存の送信・履歴・スティッキーの trust 契約：維持する。
- workflow の適用候補を自動適用しない制約と、`R` による再開の挙動：変更しない。

## 設計

### 対象設定と trust

- 読むのはプロジェクトルートの `<cwd>/.claude/settings.json` だけ。`settings.local.json` など他のファイルは読まない。
- 通常チャットの送信のたびに読み直す（キャッシュしない）。セッションを開き直さずにファイル変更や trust 付与後の次送信へ反映する（非表示・復元を挟んでも同じ）。
- ファイルを読む前に、既定スティッキーと同じ方式で存在確認と trust 確認を行う（`vim.fn.filereadable()` → `vim.secure.read()`）。
- 読み込み結果ごとの扱いは次のとおり。いずれも送信と応答は通常どおり継続する。

| 状態 | 出力ペインの通知 | フック実行 |
| --- | --- | --- |
| ファイル不在 | なし | しない |
| trust 拒否・読み込み失敗 | `[info] .claude/settings.json: not trusted (run :trust in the file to enable)` | しない |
| 不正な JSON / hooks の形式違反 | `[ERROR] .claude/settings.json: invalid hooks configuration` | しない |
| 有効 | なし | 宣言されたコマンドを実行 |

### 設定形式

- Claude Code 公式のネスト形式だけを受け付ける。

```json
{
  "hooks": {
    "UserPromptSubmit": [
      { "hooks": [{ "type": "command", "command": "...", "timeout": 10 }] }
    ],
    "Stop": [
      { "hooks": [{ "type": "command", "command": "..." }] }
    ]
  }
}
```

- 対象イベントは `hooks.UserPromptSubmit` と `hooks.Stop` だけ。他のイベントと他のトップレベルキーは無視する。
- `hooks` が無い場合は有効で、対象イベントは空として扱う。`hooks` がある場合はオブジェクトでなければならない。
- 対象イベントの値は配列、その各要素はオブジェクトで `hooks` 配列を持ち、`hooks` 配列の各要素はオブジェクトでなければならない。対象イベントにこの形式違反があれば設定全体を無効とする。
- `hooks` 配列の要素のうち `type` が `"command"` のものだけを実行する。それ以外の `type` はスキップする。`type` が `"command"` の要素は文字列の `command` を持つ必要があり、無い・文字列でない場合は形式違反とする。
- `matcher` の値は評価しない。
- `timeout` が数値ならその秒数を使い、数値でなければ 10 秒を使う。`timeout` は `math.max(0, math.floor(秒 * 1000))` ミリ秒として扱う。
- 実行順はイベント配列の要素順、各要素内の `hooks` 配列順（宣言順）とする。

### コマンド実行

- Lua 側で `sh -c <command>` を同期実行する。cwd はプロジェクトルート（`vim.fn.getcwd()`）、環境変数 `CLAUDE_PROJECT_DIR` にもプロジェクトルートを設定する。
- 引数は `jobstart()`、stdin は `chansend()` で書き込んで閉じ、`jobwait()` でタイムアウトまで待つ。非 0 終了・stdin への書き込み失敗・タイムアウト・標準出力が空でなく不正な JSON の場合はフックの失敗とする。stderr は失敗判定に使わない。
- 標準出力は JSON としてデコードする。`{}` や対象フィールドを含まない JSON（対象フィールドの型が違う場合や、デコード結果がオブジェクトでない場合を含む）は正常な応答として扱う。終了コード 0 で空・空白のみの出力は「何もしない」正常な応答として扱う（追加コンテキストなし・allow）。空でないがデコードできない出力は不正な JSON 出力の失敗とする。
- 1 件のコマンドが失敗しても、後続のコマンドは宣言順にすべて実行する。複数失敗した場合は最初の失敗理由を採用する。

#### `UserPromptSubmit`

- 送信リクエストを出す前に、対象コマンドを宣言順にすべて実行する。
- stdin には `{"prompt": <ユーザーが入力したプロンプト>}` を渡す。`prompt` はスティッキー付与・`@` 展開前の送信本文とする。
- 成功したコマンドの `hookSpecificOutput.additionalContext`（空でない文字列）を宣言順に集め、`"\n\n"` で連結する。
- 1 件でも失敗があれば、その送信の `UserPromptSubmit` は失敗とする。追加コンテキストは使わず、`[ERROR] hook UserPromptSubmit: <理由>` を出力ペインに表示し、元のプロンプトで送信を継続する。
- 成功して追加コンテキストがある場合は、user メッセージ本文の末尾に `"\n\n"` 区切りで追記し、その内容を会話履歴（`state.messages`）に保存する。追加コンテキストは system には入れない。出力ペインに `[HOOK] UserPromptSubmit: <追加コンテキスト>` を表示する。
- 追加コンテキストがない場合は user メッセージを変更せず、フックによる追加表示も行わない。

#### `Stop`

- 応答が正常に完了したときだけ実行する。中断・エラー終了では実行しない。
- 実行前に、現在の会話履歴（`state.messages`）から一時 jsonl を生成して `transcript_path` として渡し、実行後に削除する。削除は成功・失敗・タイムアウト・起動失敗・一時ファイル書き込み失敗の全終了経路で行う。
- jsonl のレコード形式は次のとおり。
  - user: `{"type":"user","message":{"content":"..."}}`
  - assistant: `{"type":"assistant","message":{"content":[{"type":"text","text":"..."}]}}`
- stdin には `{"transcript_path": <一時ファイルパス>, "stop_hook_active": <真偽値>}` を渡す。通常は `false` で、`Stop` による再送後の実行時だけ `true` にする。
- コマンドが 1 件も無い場合は、一時ファイルを作らず allow として終了する。
- 対象コマンドを宣言順にすべて実行する。結果の集約は次の優先順位とする。
  1. 1 件でも失敗があれば失敗（最初の失敗理由）とし、block としては扱わない。
  2. 失敗がなく、いずれかのコマンドが `{"decision":"block","reason":"..."}` を返した場合は、最初に block を返したコマンドの `reason` を採用する。`reason` が文字列でなければ空文字とする。
  3. それ以外は allow。
- allow のときは応答をそのまま完了し、再送もマーカー表示も行わない。
- 失敗のときは `[ERROR] hook Stop: <理由>` を表示し、block とは扱わずに応答を完了する。
- block のときは 1 応答につき 1 回だけ次を行う。
  - 最初の応答は出力ペインと会話履歴に残す。
  - 出力ペインに `[HOOK] Stop: <reason>, retrying` を追記する。
  - `reason` を user メッセージとして会話履歴に追加する。
  - 同じ設定のまま応答を再送する。再送では `.claude/settings.json` の再読込と `UserPromptSubmit` の再実行は行わない。
  - 再送後の `Stop` には `stop_hook_active: true` を渡す。再送後にもう一度 block が返っても、それ以上再送せず応答を完了する。
- 非表示中の応答完了・`Stop` 再送は、送信時に保存した同じ `hook_ctx`（設定・依存）・`state.messages`・バッファを使って同じセッションのままウィンドウを開かずに動作する。設定の再読込・`UserPromptSubmit` の再実行・`@` の再展開はしない。非表示中の最終完了時に限り `vim.notify`（INFO・title `ai-chat`、文言 `Response complete (chat hidden)`）を 1 回出す。再送を開始する中間完了では通知しない。

### 表示と出力ペイン

- 追加コンテキスト・通知・`Stop` のマーカーは既存の追記（`output_append`）だけで出力ペインに出す。出力ペインは追記のみ・ストリーミング維持のままとする。
- 通知行は `**You**:` より前、フック表示は送信ヘッダの後に出す。

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/hooks.lua`（新規） | 設定の解析（`parse`）、trust 確認付き読み込み（`load` / `notice_lines` / `default_deps`）、コマンド実行（`run_command`）、`UserPromptSubmit` 処理（`run_prompt`）、一時 jsonl 付き `Stop` 処理（`run_stop`）を追加する。 |
| `lua/ai-chat/chat.lua` | `M.send` の通常送信経路で毎回設定を読み込み、通知・`UserPromptSubmit` の実行・追加コンテキストの付与・`[HOOK]`/`[ERROR]` 表示を行う。`request_chat` に送信ローカルの `hook_ctx` を渡し、`on_complete` で `Stop` を実行して 1 回だけ再送する。`/retry`・`/workflow`・`/compact` の経路は変更しない（フックなし）。 |
| `test/lua/hooks_test.lua`（新規） | 設定解析・trust・コマンド実行（cwd / `CLAUDE_PROJECT_DIR` / stdin / 終了コード / タイムアウト）・stdout 解釈・失敗継続・集約・一時 jsonl の形式と削除の単体テスト。 |
| `test/lua/chat_test.lua` | 通常送信のフック実行順・`additionalContext` の付与と表示・trust/形式不正/不在の通知と継続・毎送信再読込・`Stop` block 再送と 2 回目無視・allow・失敗・中断/エラー時の未実行・`/retry`・`/workflow`・`/compact` の対象外。 |
| `test/lua/fixtures/hooks-settings/.claude/settings.json`（新規） | 公式ネスト形式の簡易フィクスチャ（`matcher` 付きグループ、`type` が command 以外の要素、`timeout` 指定、対象外イベントを含む）。 |

## 決定事項

- 複数の `UserPromptSubmit` コマンドの `additionalContext` は宣言順に `"\n\n"` で連結する。1 件でも失敗があれば失敗を基準結果とし、追加コンテキストなし・`[ERROR]` 表示で送信を継続する。
- 複数の `Stop` コマンドは全件実行してから集約する。失敗が 1 件でもあれば失敗を基準結果とし（block 扱いしない）、失敗がなければ最初に block を返したコマンドの `reason` を採用し、無ければ allow とする。
- コマンドが失敗しても後続コマンドは止めない（「記載順にすべて実行する」と「失敗時も継続」に合わせる）。採用する理由は宣言順で最初の失敗。
- 標準出力が空・空白のみなら正常（何もしない）、デコード成功で対象フィールドを持たないものも正常とする。空でないデコード不能の出力だけを不正な JSON 出力の失敗とする。
- `timeout` は数値のときだけ秒として扱い、`math.max(1, math.floor(秒 * 1000))` ミリ秒。正の有限数以外（0・負数・NaN・inf・数値以外）は 10 秒（10000 ms）。
- 表示文言は、trust `[info] .claude/settings.json: not trusted (run :trust in the file to enable)`、形式不正 `[ERROR] .claude/settings.json: invalid hooks configuration`、失敗 `[ERROR] hook <Event>: <理由>`（理由は `timeout` / `exit code N` / `stdin write failed` / `invalid JSON output` / `failed to start` / `failed to write transcript`）、追加 `[HOOK] UserPromptSubmit: <context>`、Stop block `[HOOK] Stop: <reason>, retrying`。
- `Stop` の理由が空文字のときも `[HOOK] Stop: , retrying` と表示し、空の user メッセージを追加して再送する。
- `Stop` の一時 jsonl は `Stop` イベント 1 回の所有とし、成功・失敗・タイムアウト・起動失敗・書き込み失敗の全経路で削除する。
- `UserPromptSubmit` の stdin `prompt` は送信本文（trim 後、スティッキー付与・`@` 展開前）を渡す。
- JSON の配列 / オブジェクト判定は `vim.islist` / `vim.tbl_islist` に依存せず、非空テーブルは 1..n の連番キー、空テーブルは `vim.empty_dict()` 由来のメタテーブル有無で判定する（Neovim 0.9 と 0.13 の両対応）。
- 設定・`Stop` 再送状態は送信ごとのローカル文脈で保持し、`state` には保存しない。再送は送信時に読み込んだ同一設定・同一 `hook_ctx` を使い、設定再読込・`UserPromptSubmit` 再実行を行わない。
