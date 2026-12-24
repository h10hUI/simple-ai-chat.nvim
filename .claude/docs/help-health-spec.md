# simple-ai-chat.nvim: `:help` と `:checkhealth` 仕様

## 目的

- `:help ai-chat` で、Neovim から離れずに使い方を確認できるようにする。
- `:checkhealth ai-chat` で、動かない原因になりやすい環境の不足（Neovim / Deno のバージョン、API キー）を確認できるようにする。

## 変更不要な箇所

- 送信・ワークフロー・差分適用など、チャットの挙動。`:checkhealth` は状態を変更せず、API へも接続しない。
- Deno 側（`deno/main.ts` / `deno/api.ts`）とプロトコル。
- 送信時のキー未設定エラー（`job.lua` / `main.ts`）。`:checkhealth` は事前確認であり、置き換えない。

## 設計

### `:help`

- `doc/ai-chat.txt` を置く。README と同じく英語で書き、幅は 78 桁までにする。
- 対象：導入、コマンド、キーマップ、`@` トークン、スティッキー、スラッシュコマンド、設定項目、ワークフロー、スキル、フック、`:checkhealth`。設計判断は書かず、`.claude/docs/` に任せる。
- タグは `ai-chat` と `ai-chat-*`、ユーザーコマンドは `:AiChatOpen` の形にする。スラッシュコマンドは `ai-chat-/clear`、設定項目は `ai-chat-option-model` の形にする。
- `doc/tags` はプラグインマネージャが生成するため、`.gitignore` に入れてコミットしない。

### `:checkhealth ai-chat`

`lua/ai-chat/health.lua` の `check()` を Neovim が呼ぶ。

| 項目 | OK | それ以外 |
| --- | --- | --- |
| Neovim | 0.9 以上 | ERROR |
| Deno | `PATH` にあり 1.40 以上 | 無い・実行に失敗・1.40 未満は ERROR。バージョンを読み取れないときは WARN |
| `providers` 全体 | 抜けのないリスト（空も可） | ERROR。キー付きや途中に抜けのあるテーブルは、送信時に無視されて Anthropic に接続されるため |
| `providers` の各項目 | `match` / `base_url` / `api_key_env` が文字列で、`match` を既定モデル名と照合してもエラーにならない | ERROR（その項目のキーは確認しない） |
| API キー | 環境変数が設定済み | 既定モデル（`setup()` の `model`）が使うキーなら ERROR、それ以外は WARN |

- 確認するキーは `ANTHROPIC_API_KEY` と、`providers` の `api_key_env`。同じ環境変数は 1 回だけ確認する。
- 既定モデルが `providers` に一致する設定では、`ANTHROPIC_API_KEY` が無くても動くため WARN にする。
- 空文字は送信時と同じく未設定として扱う。
- **キーの値は表示しない**。環境変数の名前だけを出す。
- セッション中に `/model` で変えたモデルは見ない。`setup()` の値だけで判定する。

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `doc/ai-chat.txt` | ヘルプ本文を新規作成する。 |
| `lua/ai-chat/health.lua` | `collect(opts, deps)` が結果の一覧を返し、`check()` がそれを `vim.health` で表示する。0.9 の古い版に備え、`vim.health.start` などが無ければ `report_start` などを使う。 |
| `lua/ai-chat/job.lua` / `chat.lua` | モデル名から `providers` を選ぶ `resolve_provider` を `chat.lua` から `job.lua` へ移して公開し、送信と `:checkhealth` で同じ判定を使う。挙動は変えない。 |
| `test/lua/health_test.lua` | 上の表の各条件と、キーの値が結果に含まれないことを検証する。 |
| `test/lua/doc_test.lua` | ヘルプのタグが重複なく生成でき、ユーザーコマンド・スラッシュコマンド・設定項目がすべて載っていることを検証する。 |
| `.gitignore` | `/doc/tags` を追加する。 |

## 決定事項

- API へ実際に接続する確認はしない。課金と通信が発生するため。
- キーが有効かどうかは判定しない。設定の有無だけを見る。
- コマンドや設定項目を足すときは、`doc/ai-chat.txt` にも書く（`doc_test.lua` が漏れを検出する）。
