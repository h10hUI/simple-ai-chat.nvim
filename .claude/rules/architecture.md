# アーキテクチャの制約

挙動の説明は `docs/overview.md`（と各 `*-spec.md`）が正典。ここには、実装時に破ってはいけない制約だけを置く。

## プロセスと責務の分離

- Deno プロセスはリクエスト毎に都度起動・終了する。常駐させない。会話履歴・要約・スティッキー・workflow の HUD / 再開状態などの状態は Lua 側の `state` だけが保持する。
- プロトコルは固定：stdin に JSON 一発、stdout に delta + 終端 `\n[DONE]\n`、エラーは stderr。変えるときは spec を先に更新する。
- Anthropic SDK は Deno 側でのみ使う。Lua 側から HTTP を直接叩かない。
- 外部コマンド（`@cmd` の `sh -c`、`@tree` / `@grep:` の git / grep）の実行は Lua 側だけで行う。AI の応答に含まれるコマンドの自動実行（tool use）はしない。必要なときは AI がユーザーに `@cmd` / `@tree` / `@grep:` の添付を依頼する（`BASE_SYSTEM` で指示）。

## API キーと接続先

- キーは Deno プロセス側で `ANTHROPIC_API_KEY` から読む。`providers` にマッチしたモデルでは、Lua 側が `api_key_env` の値を `ANTHROPIC_API_KEY` として渡し、`--allow-net` もその host に絞る。
- provider のキーが未設定のときは、Anthropic のキーにフォールバックせずエラーにする。

## system に何を渡すか

- 要約（`state.summary`）とスキル索引は通常チャット（と `/retry`）の system にだけ入れる。`/workflow` の step には渡さない。`/compact` の要約生成は専用の `COMPACT_SYSTEM` を使い、CLAUDE.md・persona・スキル索引・`/system` を混ぜない。
- workflow の各 step の system 末尾には notice（`workflow.M.NOTICE`）を付け、AI が `@cmd` / `@tree` / `@grep:` の実行・展開を依頼しないようにする。必要な情報は開始時に展開したタスク本文へ含める。

## 再実行・自動化の禁止

- `/retry`（引数なし）と workflow の再開（`R`）は、`@` の再展開・`@cmd` の再実行・workflow 定義の再読込をしない。保存済みの内容・状態から再開する。
- workflow の適用候補は `state.workflow_edit_start` 以降のブロックだけ。diff を開くところまでで、**自動適用は決してしない**。
- 通常チャットの一部として、ユーザーが `.claude/settings.json` の `hooks` に明示的に宣言した `UserPromptSubmit` / `Stop` コマンドの実行と、`Stop` による 1 応答につき 1 回の再送は許可する。フックは Lua 側で実行し、AI の応答に含まれるコマンドを自動実行するものではない。
- `/retry`・`/workflow` の step・`/compact` はフック対象外とし、設定の読み込み・通知・コマンド実行・再送を行わない。
- `Stop` の再送は保存済み履歴に `reason` を追加して同じ設定で再送し、`@` の再展開・`@cmd` の再実行・設定の再読込・`UserPromptSubmit` の再実行をしない。再送は 1 応答につき 1 回までとする。
- `/retry` と `/compact` は実行中ジョブや `@` の展開（`state.job_id` / `state.workflow` / `state.expansion`）がある間は何もしない。
