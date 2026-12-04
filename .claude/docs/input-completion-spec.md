# simple-ai-chat.nvim: 入力ペインの補完（`/` コマンド / `@` トークン）仕様

## 目的

入力ペインで `/` コマンドと `@` トークンの候補を出し、入力を補助する。

- `/` で始まる行では、ビルトインのスラッシュコマンド名を補完する。
- `@` トークンでは、9 種類（`@buf` / `@bufs` / `@sel` / `@file:` / `@tree` / `@grep:` / `@diag` / `@cmd:` / `@skill:`）を補完する。
- `@file:` の後ろでは、cwd のファイルパスを補完する（glob 記号を含む入力もそのまま補完対象）。
- `@tree:` の後ろでは、cwd のディレクトリパスを補完する。単独の `@tree` はトークン候補として出す。
- `@grep:` の後ろでは候補を出さない（検索パターンの入力のため）。
- `@skill:` の後ろでは、有効なスキルの名前を補完する。
- 候補がないときはポップアップを出さない。

## 変更不要な箇所

- 入力ペインの既存キーマップ（`chat.lua:209` の `setup_input_keymaps`）: `<CR>` / `<C-CR>` 送信、`<C-c>` 停止、`<Esc>` / `<C-j>` フォーカス、`<Up>` / `<Down>` 履歴。新しいキーマップは、下記の `<C-x><C-o>` のバッファローカル固定だけを追加する。
- 送信経路（`M.send`）とスラッシュコマンドの解析（`commands.lua:68` の `M.handle` の `^/(%S+)%s*(.*)$`）。
- `@` トークンの解析（`context.lua` の `extract_tokens`、`build_user_content`）。補完は解析結果を変更しない（トークン種別の追加は `.claude/docs/file-glob-spec.md` / `.claude/docs/tree-grep-context-spec.md` の範囲）。
- `@` トークンの 9 種類と意味（`@buf` / `@bufs` / `@sel` / `@file:<path>` / `@tree` / `@tree:<dir>` / `@grep:<pattern>` / `@diag` / `` @cmd:`<command>` `` / `@skill:<name>`）。
- 差分適用（`ga` / `gA`）と `show_diff_for_block` は変えない。補完は入力ペインだけに閉じる。
- 出力ペインの仕様、Deno / プロトコル。
- プラグイン依存なし（Neovim 標準の `omnifunc` と `getcompletion` だけを使う）。

## 設計

### 起動方法

- 入力バッファ（`filetype=ai-chat-input`）の `omnifunc` を設定する。
- 挿入モードで `<C-x><C-o>` を押すと、`omnifunc` が呼ばれ、候補があれば Vim 標準の補完ポップアップが出る。
- ユーザーのグローバルな挿入モードマップ（fzf-complete など）に `<C-x><C-o>` を奪われないよう、入力バッファに限り `<C-x><C-o>` → `<C-x><C-o>`（`noremap`、バッファローカル）をマップして組み込みの omni 補完に固定する。それ以外のキーマップ、自動ポップアップ、インサートモード以外の起動は追加しない。
- `omnifunc` の設定はバッファローカル（例: `vim.bo[buf].omnifunc = "v:lua.require'ai-chat.completion'.omnifunc"`）。

補完の表示状態は Neovim が管理する。プラグインは `completionOpen` / `completionContext` のような独自状態を持たない。形式仕様の `completionOpen = true` はポップアップ表示中、`closeCompletion` は `<Esc>` / `<C-e>` などでポップアップが閉じた状態に対応する。

### 文脈の分類

カーソル前の文字列（現在行の先頭からカーソルまで）を次の 4 種類に分類する。

| 文脈 | 条件 | 補完の開始位置 | 候補 |
| --- | --- | --- | --- |
| command | バッファの 1 行目で、カーソル前が `^%s*/%S*$` に一致する | `/` の直後 | コマンド名（`/` なし） |
| file | カーソル前の末尾の単語が `@file:...` に一致する | `@file:` の直後 | cwd のファイルパス |
| tree | カーソル前の末尾の単語が `@tree:...` に一致する | `@tree:` の直後 | cwd のディレクトリパス |
| grep | カーソル前の末尾の単語が `@grep:` で始まる | — | 候補なし（`findstart` で `-3`） |
| skill | カーソル前の末尾の単語が `@skill:...` に一致する | `@skill:` の直後 | 有効なスキルのディレクトリ名 |
| token | カーソル前の末尾のトークンが `@buf` / `@bufs` / `@sel` / `@diag` / `@file:` / `@tree` / `@grep:` / `@cmd:` / `@skill:` のいずれかの接頭辞である（例: `@bu` は `@buf` / `@bufs` の接頭辞。`@` が行頭または空白の直後） | `@` の位置 | `@` を含む 9 種類のトークン |
| none | 上記以外 | — | 候補なし（`findstart` で `-3`） |

- command は 1 行目だけを対象にする。`M.send` はプロンプト全体の先頭の空白を trim してから `commands.handle` に渡すため、行頭に空白があっても `/` コマンドとして扱われる。補完も同じく先頭の空白を許す。
- token / file は複数行のどこでも対象にする。`extract_tokens` はプロンプト全体を走査するため。
- `@` が単語の途中（例: `foo@bar`）にある場合は token としない。補完は行頭または空白の直後の `@` だけを対象にする。
- file・tree・grep・skill は token より先に判定する。`@tree:` は tree、`@grep:` は none として扱い、token の候補を出さない。
- `@cmd:` の後ろ（バッククォート形式のコマンド本文）は補完しない。外部コマンド名の一覧をプラグインは持たないため。`@cmd:` より長い入力（例: `@cmd:g`）は 9 種の接頭辞ではないため token ではなく none にする。
- `@tree`（コロンなし）は token として `@tree` を候補に出す。`@tree:` になった時点でディレクトリ補完に切り替わる。
- `@grep:` は検索パターン入力のため、コロンの後ろでは候補を出さない（`findstart` が `-3`）。`@gre` は token として `@grep:` を候補に出す。

分類の例:

| カーソル前 | 文脈 | 開始位置 | 候補の例 |
| --- | --- | --- | --- |
| `/` | command | 1 | `clear`, `compact`, `model`, ... |
| `/re` | command | 1 | `retry` |
| `@` | token | 0 | `@buf`, `@bufs`, `@sel`, `@diag`, `@file:`, `@tree`, `@grep:`, `@cmd:`, `@skill:` |
| `@bu` | token | 0 | `@buf`, `@bufs` |
| `@fi` | token | 0 | `@file:` |
| `@tr` | token | 0 | `@tree` |
| `@gr` | token | 0 | `@grep:` |
| `@sk` | token | 0 | `@skill:` |
| `@file:` | file | 6 | cwd のファイル / ディレクトリ |
| `@file:lua/ai-` | file | 6 | `lua/ai-chat/` など |
| `@file:lua/*.lua` | file | 6 | glob 入力もそのままファイル補完の対象 |
| `@tree:` | tree | 6 | cwd のディレクトリ |
| `@tree:lu` | tree | 6 | `lua/` |
| `@grep:` | none | — | なし |
| `@grep:foo` | none | — | なし |
| `@skill:` | skill | 7 | `pdf`, `deploy` など（有効なスキル名） |
| `@skill:pd` | skill | 7 | `pdf` |
| `@cmd:` | token | 0 | `@cmd:` |
| `@cmd:g` | none | — | なし |
| `foo @bu` | token | 4 | `@buf`, `@bufs` |
| `foo@bu` | none | — | なし |

開始位置は 0 始まりのバイト位置（Vim の `findstart` の戻り値）。

### 候補の生成

#### コマンド

- `commands.names()` が返すコマンド名（`/` を含まない）を昇順に並べ、`prefix` で前方一致するものを返す。
- `commands.names()` は `handlers` のキーを昇順に返す。新しいコマンド（`retry` / `compact`）を追加すると自動的に候補へ入る。候補をハードコードしない。
- 開始位置は `/` の直後。候補はコマンド名だけを返す（`/` は入力済みのため）。

#### `@` トークン

- 9 種類を固定の順で返す: `@buf`、`@bufs`、`@sel`、`@diag`、`@file:`、`@tree`、`@grep:`、`@cmd:`、`@skill:`。
- `prefix` で前方一致するものだけを返す。
- 開始位置は `@` の位置。候補は `@` を含む。

#### `@file:` のパス

- `prefix`（`@file:` の後ろ）を `vim.fn.getcompletion(prefix, "file")` に渡す。
- 返ってきた候補から、空白を含むものと空文字を除外する（`extract_tokens` が `@file:(%S+)` で解析するため）。
- ディレクトリは `getcompletion` が返す末尾 `/` 付きの形をそのまま使う。
- 候補は `@file:` の後ろを置き換える形で返す（開始位置は `@file:` の直後）。
- cwd は Neovim のカレントディレクトリ。`wildignore` などの既存設定は変更しない。

#### `@tree:` のディレクトリ

- `prefix`（`@tree:` の後ろ）を `vim.fn.getcompletion(prefix, "dir")` に渡す。
- 返ってきた候補から、空白を含むものと空文字を除外する（`extract_tokens` が `@tree:(%S+)` で解析するため）。
- ディレクトリは `getcompletion` が返す末尾 `/` 付きの形をそのまま使う。
- 開始位置は `@tree:` の直後。

#### `@grep:` のパターン

- 候補を出さない。検索パターンは自由入力で、補完すべき語彙をプラグインが持たないため。
- `findstart` の段階で none を返し、`-3` でポップアップを中止する。

#### `@skill:` の名前

- `skills.valid_names(cwd)` が返す有効なスキルのディレクトリ名を、`prefix`（`@skill:` の後ろ）で前方一致するものだけ返す。
- 空白を含む名前と空文字は除外する（`extract_tokens` が `@skill:(%S+)` で解析するため）。
- 開始位置は `@skill:` の直後。順序は `skills.scan` の名前順。

### 候補がない場合

- `findstart` の段階で文脈が none なら `-3` を返す。`-3` は補完を中止し、ポップアップもメッセージも出さない。
- 候補の段階で候補が 0 件なら空リスト `{}` を返す。ポップアップは出ないが、Neovim は既定の `shortmess`（`c` を含まない）では `Pattern not found` を表示する。プラグイン自身は `vim.notify` などのメッセージを出さず、`shortmess` も変更しない。
- 候補段階で `-3` を返してメッセージを抑制する方式は採らない。`-3` がメッセージを抑制するのは `findstart` の段階だけのため。

### 既存の解析との整合

- 補完する `@` トークンは `extract_tokens` が認識する 9 種類と一致させる。補完側だけにトークン種別を追加しない。
- 補完で挿入されたトークンは、送信時に `extract_tokens` が同じ意味で解析できる形にする（`@file:` の後ろに空白を入れない、`@cmd:` の後ろにバッククォートを自動挿入しない）。
- `/` コマンドは `commands.handle` が解析する `^/(%S+)` の形に一致させる。
- 補完は入力バッファのテキストを置き換えるだけで、送信内容の組み立て（スティッキー、`@` 展開）は変更しない。

### キー競合

- `<C-x><C-o>` は挿入モードの標準の omni 補完キー。既存の入力ペインのキーマップ（`<CR>`、`<C-CR>`、`<C-c>`、`<Esc>`、`<C-j>`、`<Up>`、`<Down>`）と衝突しない。
- ノーマルモードのキーマップは変更しない。

### 形式仕様との対応

| 形式仕様 | 対応 |
| --- | --- |
| `requestCommandCompletion` | command 文脈で `<C-x><C-o>` |
| `requestTokenCompletion` | token 文脈で `<C-x><C-o>` |
| `requestFileCompletion` | file 文脈で `<C-x><C-o>` |
| `closeCompletion` | `<Esc>` / `<C-e>` などでポップアップを閉じる（Neovim の標準動作） |
| `invCompletionHasContext` | 候補を返すのは command / token / file / tree / skill のいずれかの文脈だけ（grep は none） |

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/completion.lua`（新規） | `classify(before, is_first_line)`、`candidates(kind, prefix, deps)`、`omnifunc(findstart, base)` を追加する。`deps` は `command_names` / `file_complete` / `dir_complete` / `skill_names` を受け取り、テストで差し替えられるようにする。 |
| `lua/ai-chat/commands.lua` | `M.names()` を追加する（`handlers` のキーを昇順で返す）。 |
| `lua/ai-chat/chat.lua` | `M.open` で入力バッファの `omnifunc` と、`<C-x><C-o>` のバッファローカル noremap を設定する。既存のキーマップは変更しない。 |
| `lua/ai-chat/init.lua` | 変更なし（`omnifunc` はモジュールパスで参照する）。 |
| `plugin/ai-chat.lua` | 変更なし。 |

- `classify` は Neovim API に依存しない純粋関数にし、`before` と `is_first_line` だけを受け取る。
- `candidates` は候補の列挙だけを行い、`getcompletion` と `commands.names()` は `deps` 経由で渡す。
- `omnifunc` は `getline('.')` と `col('.')` から `before` を作り、1 行目かどうかを `line('.') == 1` で判定する。
- 補完の開始位置は 0 始まりのバイト位置で返す。マルチバイト文字を含む行では、Vim の `col()` はバイト単位なので、そのまま使う。

### テスト（実装時）

- `test/lua/completion_test.lua`（新規）: `classify` の command / token / file / tree / skill / none の分類と開始位置（`@cmd:g` と `@grep:foo` が none、`@fi` / `@tr` / `@gr` が token、`@tree:` が tree になることを含む）、`candidates` のコマンド・トークン・ファイル・ディレクトリ候補のフィルタ、空白を含む候補の除外、候補なしの判定（`findstart` の none が `-3`、候補列挙 0 件が `{}`）。
- `test/lua/commands_test.lua`: `commands.names()` が全ハンドラを昇順で返し、`retry` / `compact` を含むこと。
- `omnifunc` の実際のポップアップは手動確認とする。

## 決定事項

- 起動は `omnifunc` + `<C-x><C-o>`。`<C-x><C-o>` のバッファローカル固定以外の独自キーマップ、自動ポップアップ、インサートモード以外の起動は追加しない。
- コマンド候補は `commands.names()` から生成する。ハードコードしない（新しいコマンドが自動的に候補へ入る）。
- `@` 候補は 9 種類だけ（`@tree` / `@grep:` を含む）。あいまい一致、説明文の表示、引数候補は提供しない。
- `@file:` のパス補完は `getcompletion(prefix, "file")` を使い、空白を含むパスを除外する。`@file:(%S+)` の解析と整合させるため。glob 記号を含む入力も同じ経路で補完する。
- `@tree:` のディレクトリ補完は `getcompletion(prefix, "dir")` を使う。`@grep:` の後ろは候補なし（パターンの自由入力）。
- 候補がないときは、`findstart` の none は `-3`、候補列挙 0 件は `{}` を返し、ポップアップを出さない。候補段階の 0 件では Neovim が既定の `shortmess` に従って `Pattern not found` を表示する。プラグイン自身はメッセージを出さず、`shortmess` も変更しない。
- 補完の表示状態は Neovim が管理し、プラグインは独自の補完状態を持たない。
- 補完は入力バッファのテキストを置き換えるだけ。送信内容の組み立てや `@` 展開は変更しない。
- 形式仕様の `completionOpen` / `completionContext` はモデル上の抽象状態であり、実装では Neovim のポップアップと再計算した文脈で表現する。
