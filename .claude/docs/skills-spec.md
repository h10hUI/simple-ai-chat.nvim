# simple-ai-chat.nvim: スキル利用（`@skill:`）仕様

## 目的

Claude Code のスキル（`SKILL.md`）を、既存の `@` コンテキストと同じ「明示指定」方式で本プラグインから利用できるようにする。

- `@skill:<name>` を含むプロンプトを送ると、そのスキルの本文を `<context @skill:<name>>` ブロックとして展開する。
- 通常チャットの system プロンプトに、利用可能なスキルの一覧（名前・説明・`@skill:` の案内）を載せる。
- `/skills` でスキルの一覧と探索元（personal / project）を表示する。
- 入力ペインの omnifunc で `@skill:` の後ろにスキル名を補完する。

スキルの自動起動はしない。ユーザーが明示したときだけ本文を送る。

## 変更不要な箇所

- Deno / プロトコル（stdin の JSON、stdout の delta、`\n[DONE]\n`）。スキルは Lua 側で文字列に展開してから既存のメッセージに載せる。
- `@cmd:` の実行、`@buf` / `@bufs` / `@sel` / `@file:` / `@diag` の展開。
- スティッキーコンテキストの仕組み。`@skill:` を pin してもよいが、pin 用の特別扱いは追加しない。
- `/retry` の再送仕様（保存済み user content を再送し、`@` を再展開しない）。`@skill:` も同じ扱い。
- `/compact` の要約経路。要約生成の system にはスキル一覧を入れない。
- 差分適用（`ga` / `gA`）と `show_diff_for_block`。
- 探索対象は次の 2 つだけ。親ディレクトリ、入れ子、プラグインのスキル、`.claude/commands/` は探索しない。
  - personal: `~/.claude/skills/<name>/SKILL.md`
  - project: `<cwd>/.claude/skills/<name>/SKILL.md`

## 設計

### 探索と有効判定

- 各探索元の直下ディレクトリを名前順に走査し、`<dir>/SKILL.md` を持つものを候補にする。
- `SKILL.md` の先頭は `---` で囲まれた front matter とし、行頭の `key: value` だけを読む。
  - `name` と `description` の両方が空でないものだけを有効とする。
  - 値が `|` または `>`（`|-` `>-` `|+` `>+` も可）のブロックスカラーなら、直後のインデント行（途中の空行を含む）をその値として読み、各行の前後の空白を除いて空白 1 つで連結する（`|` と `>` の改行の違いは区別しない）。
  - 値の前後が対になった引用符（`"` / `'`）で囲まれていれば外して読む。
  - `SKILL.md` が無い、front matter が無い／閉じていない、`name` または `description` が無い、ブロックスカラー以外のインデント行（入れ子のマップや通常の継続行）は無効。
  - 無効なスキルは一覧・補完・system の索引から除外する。ただし `@skill:<name>` で明示された場合はエラーマーカーを返す。
- 探索元の `home`（`HOME`）が未設定・空のときは personal を探索せず、project だけを見る。ディレクトリの読み取りに失敗した項目は無視する。
- トークンのキーはディレクトリ名。`name` / `description` は表示にだけ使う。
- 名前は 1 階層のディレクトリ名のみ受け付ける。`..` や `/` を含む名前は未知として扱う。

### 同名スキルの優先

1. personal に有効な同名スキルがあれば、それを採用する（project は無視）。
2. personal が無い、または personal が無効で project に有効な同名スキルがあれば、project を採用する。
3. どちらも無ければ未知。

### 展開

- `@skill:<name>` を検出したら、スキルの本文（front matter を除いた部分）を次の形でフェンスする。

  ````text
  <context @skill:<name>>
  ```markdown:<SKILL.md のパス>
  <本文>
  ```
  ````

- 本文は原文のまま。front matter は含めない。
- 同一トークンの重複は 1 回だけ展開する（`@file:` と同じ）。
- `@skill:<name>` の `<name>` 末尾の句読点（`, . ; : ! ? )` `、` `。` `）`）は名前に含めない。
- 未知: `[Error: unknown skill: <name>]`
- 無効: `[Error: invalid skill: <name>: <理由>]`（personal・project の両方が無効なら `personal: …; project: …` の形で両方の理由を並べる）
- どちらも送信は止めず、プロンプト本文はそのまま残す。
- `/workflow` では、開始時のタスク本文の `@` 展開に乗る。展開は開始時に 1 回だけで、各 step には展開済みのタスクが渡る。

### system プロンプトのスキル索引

- 有効なスキルが 1 件以上あるときだけ、通常チャットの system に次を挿入する。
  - 見出し `## 利用可能なスキル`
  - ユーザーに `@skill:<name>` の送信を依頼する旨の案内
  - `- <表示名>: <説明>（@skill:<キー>）` の一覧（改行・連続空白は 1 つの空白にまとめ、表示名は 80 文字、説明は 300 文字で切る）
- 索引の生成に失敗した場合は、索引なしで送信を続ける。
- 挿入位置は `BASE_SYSTEM` → CLAUDE.md → 要約 → スキル索引 → persona → `/system` → notice の順。
- workflow の step の system には挿入しない。`/compact` の要約生成 system にも挿入しない。
- 有効なスキルが 0 件なら何も挿入しない。

### `/skills`

- 有効なスキルを名前順、personal → project の順で表示する。
- 表示は `- <name> (<source>): <description>`。同名が両方に有効な場合は personal 側に `same name in project`、project 側に `shadowed by personal` を付ける。キーが表示名と異なる場合は `@skill:<key>` を付ける。
- 1 件も無ければ `(none)`。

### 補完

- `@skill:` の後ろでは、有効なスキルのディレクトリ名を前方一致で補完する。
- `@sk` のような入力では、既存の `@` トークン候補として `@skill:` を出す。
- 空白を含む名前・空文字は候補に出さない（`extract_tokens` の `@skill:(%S+)` と整合させる）。

### キャッシュ

- スキル一覧はキャッシュしない。送信時・`/skills`・補完のたびにディスクを読む（スキルは少数で、追加・編集を即座に反映するため）。

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/skills.lua`（新規） | `collect` / `scan` / `resolve` / `prompt_index` / `valid_names` / `list` / `summary_lines` を追加する。探索元は `home`（省略時 `vim.env.HOME`）と `cwd` を受け取る。 |
| `lua/ai-chat/context.lua` | `@skill:(%S+)` をトークンとして抽出し、`context_skill` で本文をフェンスする。未知・無効はエラーマーカーにする。 |
| `lua/ai-chat/chat.lua` | 通常チャットの `build_system` にスキル索引を渡す。workflow の system には渡さない。`/skills` 用に `list_skills` を ctx へ追加する。 |
| `lua/ai-chat/commands.lua` | `/skills` ハンドラを追加する。 |
| `lua/ai-chat/completion.lua` | `@skill:` トークン、skill 文脈の分類、スキル名候補、`default_deps.skill_names` を追加する。 |
| `test/lua/skills_test.lua`（新規） | 探索・有効判定・優先・解決・索引・一覧の単体テスト。 |
| `test/lua/context_test.lua` | `@skill:` の抽出・重複・展開・エラーマーカー。 |
| `test/lua/completion_test.lua` | `@skill:` の分類と候補。 |
| `test/lua/commands_test.lua` | `/skills` の委譲と `names()`。 |
| `test/lua/chat_test.lua` | 通常チャットの索引、workflow での非挿入、`@skill:` 展開、エラー時の継続、タスクの伝播。 |

## 決定事項

- 探索は personal / project の 2 箇所だけ。親ディレクトリ・入れ子・プラグイン・`.claude/commands/` は見ない。
- トークンのキーはディレクトリ名。front matter の `name` は表示名として扱う。
- personal に有効な同名があれば personal を優先する。personal が無効な場合は project の有効な同名にフォールバックする。
- 無効・未知でも送信は止めない。`@file:` の読み取り失敗と同じく、エラーマーカーを本文に残す。
- 展開本文は front matter を含めない。
- 同一トークンの重複は 1 回だけ展開する。
- スキル索引は通常チャットの system だけに入れる。workflow と要約生成には入れない。
- スキルの自動起動（tool use）はしない。AI は必要ならユーザーに `@skill:<name>` の送信を依頼する。
- 一覧はキャッシュしない。
- front matter は簡易パーサ（`---` フェンスと行頭 `key: value`、`|` / `>` のブロックスカラー）で読む。YAML パーサ依存は追加しない。
