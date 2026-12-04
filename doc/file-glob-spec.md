# simple-ai-chat.nvim: `@file:` の glob 展開仕様

## 目的

`@file:<path>` で glob 記号を指定したとき、一致する複数ファイルをまとめて 1 つのコンテキストとして送れるようにする。

- 単一パスの `@file:` は従来どおり（展開も上限も変更しない）。
- glob はシェルに渡さず、Neovim の `glob()` で展開する。
- 一致ファイルの内容を、パス付きフェンスで連結して 1 つの `<context @file:...>` ブロックにする。

## 変更不要な箇所

- 単一パスの `@file:` の読み込み・エラーマーカー（`[Error reading file: <path>]`）・フェンス形式。
- `@file:` の入力補完（`getcompletion(prefix, "file")`）。glob 記号を含む入力も同じ経路で補完するため、補完側の変更は不要。
- `@cmd` / `@skill` / `@buf` などの他のコンテキスト。
- Deno / プロトコル、差分適用、workflow の実行方式。
- `.gitignore` の独自解釈、パス中の空白、適用確認 UI（スコープ外）。

## 設計

### glob の判定

- `@file:` に続くパス（`extract_tokens` の `@file:(%S+)`）が `*` / `?` / `[...]` / `{...}` のいずれかを含むときだけ glob として扱う。
- glob 記号を含まないパスは、既存の `context_file`（`vim.fn.expand` + `readfile`）をそのまま通す。
- `~` と `$ENV` は `vim.fn.glob(pattern, false, true)` が展開する。`glob()` に渡すのは生のパターンで、`expand()` で先に 1 本の文字列へ潰さない（glob が失われるため）。

### 展開と整形

- `vim.fn.glob(pattern, false, true)` の結果からディレクトリ（`vim.fn.isdirectory(path) == 1`）を除外し、ファイルだけをパス昇順に並べる。
- 各ファイルを `readfile` で読み、ファイルタイプ付きのフェンス（` ```<lang>:<path>` ... ` ``` `）にする。読み込みに失敗したファイルは `[Error reading file: <path>]` を 1 要素として扱う。
- 要素を空行区切りで連結し、全体を 1 つの `<context @file:<pattern>>` ブロックに入れる。

### 上限

- 最大 20 ファイル、内容の合計 200 KB（200,000 バイト）。
- パス昇順に見て、上限に収まるファイルだけを丸ごと採用する。途中で切れたファイルは出力に含めない。
- 最初に収まらなくなったファイル以降を省略し、末尾に `[truncated: N file(s) omitted]` を付ける（N は省略したファイル数）。
- 1 ファイルだけで上限を超える場合も、そのファイルは出力せず、残件数をマーカーに出す。

### 一致なし

- 一致ファイルが 0 件なら `[Error: no files match: <pattern>]`。

### 出力ペイン

- 従来の `@file:` と同じく、glob 展開結果は入力ペインの原文表示だけに留め、展開本文の追加表示は行わない（`@tree` / `@grep:` のような display ブロックは出さない）。

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/context.lua` | `has_glob_chars`、`context_file_glob` を追加し、`build_user_content` の `file` 分岐で glob の有無を切り替える。上限値（20 ファイル / 200 KB）を定数化する。 |
| `lua/ai-chat/completion.lua` | 変更なし。`@file:` の補完は従来のまま。 |
| `test/lua/context_test.lua` | glob のソート・ディレクトリ除外・一致なし・件数上限・バイト上限・単一パス維持を検証する。 |

- glob の展開はプロンプト送信時（`build_user_content` 内）に同期的に行う。
- 上限値と記号はこの仕様を正とし、実装では定数にする。

### テスト

- 一致ファイルがパス昇順で並び、ディレクトリが含まれないこと。
- 一致なしで `[Error: no files match: <pattern>]` になること。
- 21 ファイルで `[truncated: 1 file(s) omitted]` になり、21 番目が含まれないこと。
- 合計 200 KB を超える 2 ファイルで、1 つ目だけが含まれ `[truncated: 1 file(s) omitted]` になること。
- glob 記号を含まない単一パスは従来の `[Error reading file: ...]` になること。

## 決定事項

- glob はシェルではなく `vim.fn.glob` を使う。外部コマンドを起動しない。
- 対象はファイルのみ。ディレクトリは一致しても除外する。
- 並び順はパス昇順。入力順や更新時刻は使わない。
- 上限はファイル単位で丸ごと。1 ファイルの途中で切ることはしない。
- 最初に上限を超えたファイル以降をまとめて省略し、`N` は省略件数とする。
- glob 記号を含まないパスは、上限も含めて従来動作を一切変えない。
