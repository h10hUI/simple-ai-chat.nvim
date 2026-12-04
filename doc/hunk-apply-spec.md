# simple-ai-chat.nvim: 差分の hunk（SEARCH/REPLACE ペア）単位適用仕様

## 目的

1 つのコードブロック内に複数の SEARCH/REPLACE ペアがあるとき、ペアを 1 つずつ差分で確認し、採用または却下できるようにする。

- 採用したペアだけを反映する。
- 却下したペアは反映しない。
- 既存の `ga`（カーソル下のブロック適用）と `gA`（全ブロック適用）の全体適用は壊さない。

ここで hunk は unified diff の hunk ではなく、1 つの `<<<<<<< SEARCH` / `=======` / `>>>>>>> REPLACE` の組を指す。

## 変更不要な箇所

- コードブロックの検出とヘッダ解釈: `lua/ai-chat/diff.lua:3` の `parse_header`、`diff.lua:11` の `parse_blocks`、`diff.lua:50` の `find_all_blocks`、`diff.lua:55` の `find_block_at_cursor`。ヘッダは ` ```<lang>:<path> `、パスが無い場合はチャットを開く直前にフォーカスしていた編集バッファ（`state.origin_win`）を対象にする。
- 対象解決: `diff.lua:83` の `resolve_target`、`diff.lua:160` の `read_target_lines`、`diff.lua:170` の `apply`。
- ペアの走査と適用: `diff.lua:104` の `scan_search_replace`、`diff.lua:140` の `parse_search_replace`、`diff.lua:146` の `apply_pairs`。
- 既存の `ga`: `chat.lua:600` の `apply_block_at_cursor` と `diff.lua:231` の `show_diff_for_block` の観測可能な挙動（vimdiff タブ、`<CR>` 適用、`q` キャンセル、`]]` / `[[`、`Applied: ...` 通知）は変えない。
- 既存の `gA`: `chat.lua:611` の `apply_all_blocks`、`state.diff_queue`、`state.workflow_edit_start` による範囲限定は変えない。
- 既存関数 `show_diff_for_block` / `apply_block_at_cursor` / `apply_all_blocks` の関数本体は変更しない。ペア単位の確認は新しい関数として追加する。
- 全文置換形式（SEARCH/REPLACE マーカーが無いブロック）の扱いは変えない。
- `@` コンテキストの 7 種類、入力ペインのキーマップ、Deno / プロトコル、出力ペインの仕様は変えない。

## 設計

### 入口

出力ペインの通常モードで `gH` を押す。対象はカーソルを含むコードブロック 1 つ。

| 条件 | 動作 |
| --- | --- |
| カーソルがコードブロック内にない | `vim.notify("No code block at cursor", WARN)` を出して終了（`ga` と同じ文言） |
| 対象ファイル / バッファを解決できない | `vim.notify("No target file or buffer for diff", ERROR)` を出して終了（`ga` と同じ文言） |
| ペアの構造にエラーがある（`errs` 非空） | 最初のエラーを `vim.notify("ai-chat diff: <error>", ERROR)` で出し、タブを開かずに終了。ペア数やフォールバックより先に判定する |
| SEARCH/REPLACE マーカーが 1 つも無い（ペア 0 かつ `errs` 空） | `ga` と同じ全文置換の差分にフォールバックする（`diff.show_diff_for_block` をそのまま使う） |
| ペアが 1 つ以上あり構造エラーが無い | ペア単位の確認を開始する |

表は上から順に評価し、各条件は排他とする。`errs` が非空の場合は、ペア数に関係なく構造エラーとして中止し、フォールバックしない。

### ペア単位の確認フロー

1. 対象から現在の内容を読む（`read_target_lines`）。これを作業用テキスト `working` とする。
2. ペアをブロック内の順に 1 つずつ処理する。ペア番号を `i`、総数を `t` とする。
3. ペア `i` を作業用テキストに適用した結果 `candidate` を作る（`apply_pairs(working, { pair_i })` と同じ規則）。
4. SEARCH が見つからない場合は、そのペアを却下として数え、`vim.notify("ai-chat diff: SEARCH block #<i> not found in target", ERROR)` を出して次へ進む。タブは開かない。
5. 見つかった場合は、`working` と `candidate` の vimdiff タブを開く。表示とキーは `ga` と同じ。
   - `<CR>`: 採用。右ペインのバッファ全体（ユーザーが編集していればその内容）を作業用テキスト `working` に採用する。採用数 `a` を 1 増やす。
   - `q`: 却下。`working` を変更しない。却下数 `r` を 1 増やす。
   - `]]` / `[[`: 差分 hunk の移動（表示のみ）。
6. タブを閉じたら次のペアを開く。タブの生成・クローズは `vim.schedule` で行い、連続するタブ操作でイベントループを壊さない。
7. 全ペアを決定した後（`a + r = t`）、`a > 0` なら `apply(target, working)` を 1 回だけ呼ぶ。`a = 0` なら書き込まない。
8. 結果を通知する。
   - `a > 0`: `vim.notify("ai-chat: applied <a>/<t> pairs (<r> rejected)", INFO)`
   - `a = 0`: `vim.notify("ai-chat: no pairs applied", INFO)`

`apply` は既存の通知（`Applied: <path>` / `Applied to buffer`）も出す。ペア単位の結果通知はその後に出す。

### 途中でタブを閉じた場合

`<CR>` / `q` 以外の方法（`:q`、`:tabclose`、ウィンドウを閉じる操作など）でタブを閉じた場合は、その時点で確認を中断する。`working` は書き込まず、結果通知も出さない。部分適用は残らない。

- これは「全ペア決定後に 1 回だけ書き込む」という不変条件を守るため。
- 再度 `gH` を押すと、対象ファイル / バッファの現在の内容からやり直す。

### 作業用テキストと順次適用

- `working` は最初は対象の現在の内容。採用したペアだけを反映していく。
- ペアの SEARCH は、それ以前に採用したペアを反映した `working` に対して探す（`apply_pairs` の逐次適用と同じ）。
- 却下したペアは `working` に影響しない。
- 右ペインを編集して `<CR>` した場合、その編集内容が `working` になる（`ga` の右ペイン編集と同じ）。却下（`q`）は編集内容も含めて反映しない。

### 結果表示と集計

| 項目 | 値 |
| --- | --- |
| 総数 `t` | ブロック内のペア数 |
| 採用 `a` | `<CR>` で採用したペア数 |
| 却下 `r` | `q` で却下したペア数 + SEARCH 不一致で却下したペア数 |
| 不変条件 | `a + r = t`、`a >= 0`、`r >= 0`（形式仕様 `invPairDecisions`） |

### 全体適用との関係

- `gH` はカーソル下の 1 ブロックだけを対象にする。全ブロックをペア単位で処理する機能は提供しない。全ブロックをまとめて適用したい場合は既存の `gA` を使う。
- `gH` は `state.diff_queue` を使わない。`gA` のキューと干渉しない。
- `gH` の確認状態は呼び出しごとのローカル変数に閉じる。チャットを閉じる・別のブロックを選ぶなどで状態は破棄される。
- `ga` / `gA` は従来どおり、SEARCH が 1 つでも見つからなければそのブロックの適用を中止する。`gH` だけが「そのペアを却下して続行」する。

### 形式仕様との対応

| 形式仕様 | 対応 |
| --- | --- |
| `pairReviewScenario` | 2 ペアのうち 1 つ採用・1 つ却下で `pairDecided = 2`、`pairApplied = 1`、`pairRejected = 1` |
| `invPairDecisions` | `a + r = t`、`a + r <= t`。`t <= 3` はモデル検査の有限化 |
| `loadDiffPairs` | `gH` の開始時に対象ブロックのペアを読み込む |

## 実装

| ファイル | 変更内容 |
| --- | --- |
| `lua/ai-chat/diff.lua` | ペア単位の確認を新しい関数として追加する。既存の `resolve_target` / `scan_search_replace` / `parse_search_replace` / `apply_pairs` / `read_target_lines` / `apply` を再利用する。既存の `show_diff_for_block` は変更しない。タブ UI は新規関数側で組み立てる。 |
| `lua/ai-chat/chat.lua` | `setup_output_keymaps` に `gH` を追加し、`require("ai-chat").review_block_pairs_at_cursor()` を呼ぶ。`M.review_block_pairs_at_cursor()` を追加する。既存の `ga` / `gA` のキーマップと関数は変更しない。 |
| `lua/ai-chat/init.lua` | `review_block_pairs_at_cursor` を公開する。 |
| `plugin/ai-chat.lua` | 変更なし。 |

- 新規の関数は、ブロック取得 → 対象解決 → ペア走査 → ペアごとの確認 → 最終書き込み、の順に分ける。
- 既存の `show_diff_for_block` / `apply_block_at_cursor` / `apply_all_blocks` は変更しない。`gH` 用のタブは新規関数側で開き、`<CR>` / `q` / `]]` / `[[` のキーと表示は既存の差分タブに合わせる。
- 対象が path の場合はファイルへ、バッファの場合はバッファへ書き込む（既存 `apply` の分岐）。
- 構造エラーの判定には `scan_search_replace` のエラー戻り値を使う。`parse_search_replace` はエラーを捨てるため、`gH` 用にペアとエラーの両方を返す入口を追加する。`errs` が非空なら、ペア数に関係なくフォールバックより先に構造エラーとして中止する。フォールバックは `pairs` が空かつ `errs` が空（マーカーなし）のときだけ行う。

### テスト（実装時）

- `test/lua/diff_test.lua`: ペアの走査、SEARCH 不一致の検出、`a + r = t` の集計、全文置換ブロックのフォールバック判定。
- ペアごとの採用 / 却下は UI を含むため、`show_diff_for_block` 相当をスタブ化した確認と、実際の vimdiff タブの手動確認を分ける。
- `ga` / `gA` の既存テストが通ることを確認する。
- 同一の対象ファイル / バッファに対して `gH` で 1 ペアだけ採用し、その後の読み取りで採用分だけが反映されていることを確認する（存続する対象の連続観測）。

## 決定事項

- キーは `gH`。既存の出力ペインのキー（`i`、`<C-c>`、`gp`、`ga`、`gA`、`gy`、`]]`、`[[`）と衝突しない。
- ペアごとにタブを 1 つ開き、`<CR>` 採用 / `q` 却下。1 つのタブで全ペアをまとめて確認する方式は採らない（既存の差分タブの操作感を再利用するため）。
- 書き込みは全ペア決定後の 1 回だけ。途中中断で部分適用を残さない。
- SEARCH 不一致はそのペアだけ却下扱いにして続行する。`gH` ではブロック全体を即中止しない。既存 `ga` / `gA` の即中止は変えない。
- ペアの構造エラー（マーカーの欠落・順序違い）は、ペア数に関係なく、フォールバックより先に通知して中止する。壊れたペアを個別に確認させない。
- 全文置換ブロック（SEARCH/REPLACE マーカーが 1 つも無いブロック）は `ga` にフォールバックする。ペアが無いものを hunk 単位で確認する意味がないため。既存 `ga` / `gA` のフォールバックは変えない。
- 右ペインの編集を `<CR>` で採用する挙動は `ga` と揃える。
- ペア数と選択の永続化は行わない。呼び出しごとのローカル状態に閉じる。
- 形式仕様の `pairTotal <= 3` はモデル検査の有限化。製品上のペア数上限は設けない。
