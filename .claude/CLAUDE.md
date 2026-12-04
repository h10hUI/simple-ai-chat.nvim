# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## プロジェクト概要

Neovim 上で動作する AI チャットプラグイン。**Lua（UI／Neovim 連携）と Deno（Anthropic API 通信）を `jobstart()` で分離する 2 言語アーキテクチャ**が最大の特徴。外部 Neovim プラグイン依存は持たない（スタンドアロン）。

完全な仕様は `doc/spec.md` に集約されている。実装方針・UI 挙動・キーマップ・プロトコル詳細はすべて spec.md が正典。実装と spec.md が食い違ったら、まず spec.md 側を更新するか、ズレた理由を明確にしてから着手すること。

## 現在のリポジトリ状態

- `doc/spec.md` の Step 1〜5 はすべて実装済み。以降は個別の機能追加として、機能ごとの仕様ファイルを `doc/` に置く方式で進めている。
  - `doc/deepseek-provider-spec.md`：モデル名に応じた接続先の切り替え（`providers`）。
  - `doc/cmd-context-spec.md`：`@cmd` コンテキスト（外部コマンド出力の添付）。
  - `doc/file-glob-spec.md`：`@file:` の glob 展開（ファイルのみ・パス昇順・20 ファイル／200KB 上限）。
  - `doc/tree-grep-context-spec.md`：`@tree` / `@tree:<dir>` / `@grep:<pattern>` コンテキスト（git 利用とフォールバック・上限・タイムアウト・出力ペイン表示）。
  - `doc/claude-md-import-spec.md`：CLAUDE.md の `@import` 展開と `~/.claude/CLAUDE.md` の読み込み。
  - `doc/workflow-spec.md`：`/workflow`（複数ペルソナによる plan → implement → review → fix のループ実行）。進捗 HUD（出力ペイン winbar）・終了サマリ・適用候補の自動 diff・`R` による ABORT 後の再開も含む。
  - `doc/model-show-spec.md`：`/model` を引数なしで実行したときの現在モデル表示。
  - `doc/retry-spec.md`：`/retry`（直近要求の再生成。`/retry <text>` で置き換え）。
  - `doc/compact-spec.md`：`/compact`（会話履歴の要約と system への引き継ぎ）。
  - `doc/hunk-apply-spec.md`：`gH`（SEARCH/REPLACE ペア単位の確認と適用）。
  - `doc/input-completion-spec.md`：入力ペインの omnifunc 補完（`/` コマンド名、`@` トークン、`@file:` パス、`@tree:` ディレクトリ、`@skill:` 名。`@grep:` は候補なし）。
  - `doc/skills-spec.md`：`@skill:<name>` によるスキル本文の展開、通常チャットの system へのスキル索引、`/skills`、`@skill:` の omnifunc 補完。
- ディレクトリ構成：`plugin/ai-chat.lua` / `lua/ai-chat/{init,chat,claude_md,commands,completion,context,diff,job,skills,workflow}.lua` / `deno/{main,api}.ts`。
- Deno 側のタスクは `deno/deno.json` に定義されている（`run` / `fmt` / `lint` / `test`）。Lua 側のテストは `test/lua/` の自前ランナーで実行する（リポジトリルートで `nvim --headless -u NONE -l test/lua/run.lua`。テストは `test/lua/*_test.lua`、外部プラグイン依存なし）。Lua 側のリントは未導入。導入する際はこの CLAUDE.md にも追記すること。

## アーキテクチャの肝

- **Deno プロセスはリクエスト毎に都度起動・終了する**。常駐プロセスではない。会話履歴などの状態は Lua 側だけが保持する。
- Lua → Deno：stdin に JSON 一発（`model`, `system`, `messages`, `max_tokens`）。
- Deno → Lua：stdout にストリーミング delta をテキストで逐次書き出し、終端に `\n[DONE]\n` を出力。Lua 側はこの `[DONE]` を区切りとしてストリーム完了を判定する。
- エラーは stderr へ。Lua 側 `on_stderr` でチャットウィンドウに表示する。
- Anthropic SDK (`@anthropic-ai/sdk`) は Deno 側でのみ使う。Lua 側から HTTP を直接叩かない。
- API キーは環境変数 `ANTHROPIC_API_KEY`（Deno プロセス側で読む）。`providers` にマッチしたモデル（例: DeepSeek）では、Lua 側が `api_key_env` の値を `ANTHROPIC_API_KEY` として Deno に渡し、`--allow-net` もその host に絞る。キー未設定時は Anthropic のキーにフォールバックせずエラーにする。
- 外部コマンドの実行は Lua 側だけで行う（`@cmd` の `sh -c`、`@tree` / `@grep:` の git / grep）。AI の応答に含まれるコマンドの自動実行（tool use）はしない。必要なときは AI がユーザーに `` @cmd:`...` `` / `@tree` / `@grep:<pattern>` の添付を依頼する（`BASE_SYSTEM` で指示）。
- `@tree` は git 管理下なら `git -c core.quotePath=false ls-files -co --exclude-standard`、管理外なら `readdir` の再帰走査（`.git` / `node_modules` を除外、エントリ単位で期限確認）でファイル一覧を作る。`@grep:<pattern>` は git 管理下なら `git -c core.quotePath=false grep`、失敗時は `grep -rnE` にフォールバックする。どちらも 10 秒で打ち切り、結果を出力ペインに表示し、スティッキーに指定できる。

- 要約（`/compact`）も Lua 側の状態として保持する（`state.summary`）。通常チャットと `/retry` の system にだけ `## これまでの会話の要約` として挿入し、`/workflow` の step には渡さない。要約生成自体は専用の `COMPACT_SYSTEM` を使い、CLAUDE.md・persona・`/system` を混ぜない。
- スキル索引は通常チャットの送信時だけ system に挿入し、workflow の step system と `/compact` の要約生成には渡さない。`@skill:<name>` は workflow のタスク本文で開始時に 1 回だけ展開され、展開済みのタスクが全 step に渡る。同名スキルは personal 優先（`~/.claude/skills/<name>/SKILL.md`）で、personal が無効なら有効な project（`<cwd>/.claude/skills/<name>/SKILL.md`）へフォールバックする。
- workflow の各 step の system 末尾には、AI が `@cmd` / `@tree` / `@grep:` の実行・展開をユーザーへ依頼しない旨の notice（`workflow.M.NOTICE`）を付ける。必要な情報は開始時に展開したタスク本文へ含める。
- workflow の HUD / 再開状態も Lua 側の `state` だけが保持する（`state.hud` / `state.resume` / `state.resume_pending`）。HUD は `state.hud` の写像として出力ペインの winbar に出す。`R`（出力ペイン限定）は直近の workflow が ABORT のときだけ有効で、`@` の再展開・`@cmd` の再実行・workflow 定義の再読込はしない。`max_steps` 超過での ABORT は上限をユーザー入力で決めて次の未実行 step から、それ以外は失敗した step を同じ `count` で再実行する。`/clear`・チャットを開き直す・新規 `/workflow` で再開状態は破棄される。
- workflow 終了時の適用候補は `state.workflow_edit_start` 以降の SEARCH/REPLACE ブロックのみ（`nil` なら候補なし）。候補があるとき、チャットペインにフォーカスしていれば既存の `gA` キュー経路で diff を開く。**自動適用は決してしない**。
- `/retry` は引数なしだと保存済みの user content を再送する（`@` の再展開・`@cmd` の再実行はしない）。古い assistant 応答は置き換え、user を二重に積まない。`/retry` と `/compact` は実行中ジョブ（`state.job_id` / `state.workflow`）がある間は何もしない。

## 守るべき設計ルール

- **コンテキストは `@` プレフィックスで明示指定する方式のみ**。自動挿入はしない。対応タイプは `@buf` / `@bufs` / `@sel` / `@file:<path>`（`*` `?` `[...]` `{...}` を含む場合は glob 展開） / `@tree` / `@tree:<dir>` / `@grep:<pattern>` / `@diag` / `` @cmd:`<command>` `` / `@skill:<name>` の 9 種。新しいタイプを足す際は spec.md の表を更新する。
- `@cmd` はスティッキー非対応（送信のたびに再実行されるため）。`@tree` / `@grep:` はスティッキー可能。`@cmd` / `@tree` / `@grep:` の展開結果はチャット出力ペインにも表示する。
- スティッキーコンテキストは**セッションスコープ**（チャットを閉じたらリセット）。プロンプト送信時に先頭へ自動付与するが、ユーザーが本文中で明示指定したものと重複させない。
- **差分適用のコードブロックヘッダは ` ```<lang>:<path> ` 形式**でファイルパスを指定する規約（例: ` ```lua:lua/ai-chat/chat.lua `）。ヘッダにパスが無い場合は、チャットを開く直前にフォーカスしていた編集バッファを対象とする。AI への指示プロンプトにもこの規約を含める想定。
- `gH` は `state.diff_queue` を使わず、ペアを 1 つずつ確認して**全決定後に 1 回だけ**書き込む。確認中にターゲットが変更されていたら、何も適用せず警告する。
- 入力補完は入力バッファの `omnifunc`（`<C-x><C-o>`）だけで提供する。ユーザーのグローバルな挿入モードマップ（fzf-complete 等）と衝突しないよう、入力バッファ限定で `<C-x><C-o>` をバッファローカル noremap で固定している。それ以外の専用キーマップや自動ポップアップは足さない。`@` の補完候補は 9 種で、`@file:` は glob 入力も維持し、`@tree:` の後はディレクトリ、`@grep:` の後は候補なし。
- チャット出力ペインは `filetype=ai-chat` / Markdown シンタックス / `nomodifiable`。出力は追記のみ。入力ペインは別バッファとして 2 ペイン構成。

## 実装の進め方

基本ステップ（`doc/spec.md` の Step 1 → 5）は完了済み。新機能は次の手順で進める。

1. 機能ごとの仕様ファイルを `doc/` に作る（`doc/deepseek-provider-spec.md` と同じ形式：目的／変更不要な箇所／設計／実装／決定事項）。
2. ユーザーが「実装して」と言うまで `lua/` や `deno/` は編集しない。仕様の合意が先。
3. 実装後、`doc/spec.md`・`README.md`・この CLAUDE.md に影響する箇所を更新する。

先回り実装はしないこと。実装と spec にズレが生じたら spec を先に更新する。

## 依存とスコープ

- Neovim >= 0.9 / Deno >= 1.40（PATH 必須）/ `ANTHROPIC_API_KEY`。
- **Neovim プラグイン依存は追加しない**（plenary 等を含めて）。スタンドアロンであることが設計上の制約。
- spec.md「未対応（スコープ外）」に挙がっている項目は実装しないこと：マルチプロバイダー対応、telescope / fzf-lua 連携、セッション保存・復元、ビジュアルモードでのインライン編集。スコープ拡張が必要になったら、まず spec.md を更新して合意を取ってから。

## コミュニケーション

- ユーザー向けの応答は日本語で行う。
- **ユーザーの環境は正しい前提で動く**。「ファイルが本当にあるか」「パスが正しいか」「カレントディレクトリは合っているか」のような切り分け質問を重ねない。ユーザーが既に伝えた事実（cwd、エラー内容、設定状況）を疑い直さない。
- **エラーが起きたら、まず自分（Claude）の直近の変更・指示・コード生成を疑う**。実装側のバグ、コマンドの組み立てミス、プロトコル/プロセス設計のズレ、前提の取り違えを優先的に確認する。
- 過剰な選択肢提示・段階的切り分け・確認質問の連発をしない。一度で済む解決策を出す。同じトラブルで 2 ターン以上やり取りが続いたら、それは自分の出力が冗長か的外れな兆候。
