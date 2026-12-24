# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## プロジェクト概要

Neovim 上で動作する AI チャットプラグイン。**Lua（UI／Neovim 連携）と Deno（Anthropic API 通信）を `jobstart()` で分離する 2 言語アーキテクチャ**が最大の特徴。外部 Neovim プラグイン依存は持たない（スタンドアロン）。

## ドキュメント構成

- `.claude/CLAUDE.md`（このファイル）：入口。概要・ドキュメント索引・開発コマンド。
- `.claude/rules/*.md`：常に守るルール。毎セッション読み込まれるので、増やしすぎない。
  - `architecture.md`：アーキテクチャの制約（プロセス分離・キー・system への渡し方・自動化の禁止）。
  - `design-rules.md`：守るべき設計ルール、依存とスコープ。
  - `workflow.md`：実装の進め方（spec 先行・先回り実装の禁止）。
  - `communication.md`：コミュニケーション方針。
- `.claude/docs/*.md`：仕様。該当機能を触るときだけ読む。**仕様の正典**。実装と食い違ったら、まず spec 側を更新するか、ズレた理由を明確にしてから着手すること。
- `README.md`：利用者向けの説明書。仕様ではない。

### 仕様の読み方

1. 機能に触れる前に、まず `docs/overview.md` の目次を見て、該当の節だけを読む（約 450 行あるので、丸ごと読まず `offset` / `limit` か Grep を使う）。
2. 次の機能を実装・修正するときは、`overview.md` に加えて、下の索引の対応する `*-spec.md` を**先に**読む（例：`/workflow` → `workflow-spec.md`、`@tree` / `@grep:` → `tree-grep-context-spec.md`）。
3. `overview.md` は全機能の要点、`*-spec.md` は設計判断・上限値・エッジケースを持つ。食い違いを見つけたら実装に合わせて spec を直し、ユーザーに伝える。
4. 本プラグインのチャットから使うときは tool use が無いので、AI は仕様を直接読めない。必要な spec は `@file:.claude/docs/<file>` の添付をユーザーに依頼する。

## ルール（`@import`）

本プラグイン（simple-ai-chat.nvim）の system に載せるため、`rules/` を `@import` する。Claude Code は `rules/` を自動で読み込むので、同じ内容が二重に入るが許容する。

@rules/architecture.md
@rules/design-rules.md
@rules/workflow.md
@rules/communication.md

## 仕様ファイル索引（`.claude/docs/`）

`overview.md` は確定仕様。個別の機能追加は、機能ごとの仕様ファイルを置く方式で進めている。

| ファイル | 内容 |
| --- | --- |
| `overview.md` | 全体仕様（UI・キーマップ・プロトコル・コンテキスト表・差分適用・スコープ外） |
| `deepseek-provider-spec.md` | モデル名に応じた接続先の切り替え（`providers`） |
| `cmd-context-spec.md` | `@cmd` コンテキスト（外部コマンド出力の添付） |
| `file-glob-spec.md` | `@file:` の glob 展開（ファイルのみ・パス昇順・`!` による除外・既定 20 ファイル／200KB 上限、`setup()` で変更可） |
| `async-context-spec.md` | `@cmd` / `@tree` / `@grep:` の非同期展開（実行順・送信時点の内容・`<C-c>` によるキャンセル・展開中のガード） |
| `tree-grep-context-spec.md` | `@tree` / `@tree:<dir>` / `@grep:<pattern>`（git 利用とフォールバック・上限・タイムアウト・出力ペイン表示） |
| `claude-md-import-spec.md` | CLAUDE.md の `@import` 展開と `~/.claude/CLAUDE.md` の読み込み |
| `workflow-spec.md` | `/workflow`（複数ペルソナによる plan → implement → review → fix のループ実行）。進捗 HUD・終了サマリ・適用候補の自動 diff・`R` による ABORT 後の再開も含む |
| `model-show-spec.md` | `/model` を引数なしで実行したときの現在モデル表示 |
| `retry-spec.md` | `/retry`（直近要求の再生成。`/retry <text>` で置き換え） |
| `compact-spec.md` | `/compact`（会話履歴の要約と system への引き継ぎ） |
| `hunk-apply-spec.md` | `gH`（SEARCH/REPLACE ペア単位の確認と適用） |
| `input-completion-spec.md` | 入力ペインの omnifunc 補完（`/` コマンド名、`@` トークン、`@file:` パス、`@tree:` ディレクトリ、`@skill:` 名。`@grep:` は候補なし） |
| `skills-spec.md` | `@skill:<name>` によるスキル本文の展開、通常チャットの system へのスキル索引、`/skills`、`@skill:` の omnifunc 補完 |
| `default-stickies-spec.md` | プロジェクト既定スティッキー（`<cwd>/.ai-chat/stickies.yaml` のサブセット YAML・トークン検証・trust・警告・セッション初期値） |
| `hooks-spec.md` | 通常チャットの `UserPromptSubmit` / `Stop` フック（`.claude/settings.json` の公式ネスト形式・trust・失敗時継続・`Stop` の 1 回再送） |
| `hide-restore-spec.md` | チャットの非表示（ウィンドウのみ閉じ、バッファ・セッション・実行中ジョブを保持）と復元（既存バッファを再アタッチ）、`/quit` による破棄、非表示中の完了通知 |
| `help-health-spec.md` | `:help ai-chat`（`doc/ai-chat.txt`）と `:checkhealth ai-chat`（Neovim / Deno のバージョン・`providers`・API キーの有無） |

## リポジトリ構成と開発コマンド

- ディレクトリ構成：`plugin/ai-chat.lua` / `lua/ai-chat/{init,chat,claude_md,commands,completion,context,diff,health,hooks,job,skills,stickies,workflow}.lua` / `deno/{main,api}.ts` / `doc/ai-chat.txt`（コマンドや設定項目を足したらここにも書く）。
- Deno 側のタスクは `deno/deno.json` に定義されている（`run` / `fmt` / `lint` / `test`）。
- Lua 側のテストは `test/lua/` の自前ランナーで実行する（リポジトリルートで `nvim --headless -u NONE -l test/lua/run.lua`。テストは `test/lua/*_test.lua`、外部プラグイン依存なし）。
- Lua 側のリントは未導入。導入する際はこの CLAUDE.md にも追記すること。
