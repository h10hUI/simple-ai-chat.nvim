local M = {}
local job = require("ai-chat.job")
local context = require("ai-chat.context")
local commands = require("ai-chat.commands")
local diff = require("ai-chat.diff")
local workflow = require("ai-chat.workflow")
local claude_md_loader = require("ai-chat.claude_md")
local skills = require("ai-chat.skills")
local stickies = require("ai-chat.stickies")
local hooks = require("ai-chat.hooks")

local BASE_SYSTEM = [[
ファイルを修正するときは、必ず次の SEARCH/REPLACE 形式のコードブロックで変更部分のみを返してください。ファイル全文を返す必要はありません。

```<lang>:<path>
<<<<<<< SEARCH
<変更前のコード。既存ファイルの内容と完全一致する必要があります（空白・インデントを含む）>
=======
<変更後のコード>
>>>>>>> REPLACE
```

- 1 ファイルに複数の変更がある場合は、SEARCH/REPLACE ブロックを 1 つのコードブロック内に複数並べてください。
- SEARCH 部分はファイル内で一意に特定できる十分な context（前後数行）を含めてください。
- 新規ファイル作成の場合は SEARCH を空にして REPLACE のみ書いてください。
- 変更内容自体にコードフェンス（```）が含まれる場合（Markdown ファイルなど）は、外側のコードブロックのフェンスをそれより長く（````  など）してください。
- ファイル全文を書き換える必要がある場合のみ、SEARCH/REPLACE を使わずに通常のコードブロックでファイル全文を返してください。

コマンドの実行結果（git diff、テスト結果、ログなど）が回答に必要なときは、自分で実行しようとせず、ユーザーに実行を依頼してください。依頼するときは、次の形式でコマンドを示してください。

  @cmd:`<command>`

ユーザーがこれをプロンプトに含めて送信すると、実行結果があなたに渡されます。

ファイル一覧や検索結果が回答に必要なときも、自分で探索しようとせず、ユーザーに次のトークンをプロンプトへ含めるよう依頼してください。

  @tree            （作業ディレクトリ全体のファイル一覧）
  @tree:<dir>      （サブディレクトリ配下のファイル一覧）
  @grep:<pattern>  （POSIX 拡張正規表現での検索。空白を含む検索は @cmd: を使う）

ユーザーがこれらをプロンプトに含めて送信すると、展開結果があなたに渡されます。
]]

-- /compact の要約生成にだけ使う system。BASE_SYSTEM / CLAUDE.md / persona / /system は混ぜない。
local COMPACT_SYSTEM = [[
これまでの会話を、以降の会話に引き継ぐための要約に圧縮してください。目的・制約・決定事項・未解決の課題・変更したファイル・重要な事実を含め、要約本文だけを返してください。
要約は必ず会話で使われている言語（日本語の会話なら日本語）で書き、中国語など他の言語に切り替えないでください。
]]

-- BASE_SYSTEM + CLAUDE.md + 要約 + スキル一覧 + persona + /system + notice の順に連結する。
-- 要約とスキル一覧は通常チャットだけが渡す（workflow は渡さない）。persona / notice は workflow 用。
local function build_system(cwd, user_system, persona, notice, summary, skill_index)
  local parts = { BASE_SYSTEM }
  local claude_md = claude_md_loader.read(cwd)
  if claude_md and claude_md ~= "" then
    table.insert(parts, claude_md)
  end
  if summary and summary ~= "" then
    table.insert(parts, "## これまでの会話の要約\n\n" .. summary)
  end
  if skill_index and skill_index ~= "" then
    table.insert(parts, skill_index)
  end
  if persona and persona ~= "" then
    table.insert(parts, persona)
  end
  if user_system and user_system ~= "" then
    table.insert(parts, user_system)
  end
  if notice and notice ~= "" then
    table.insert(parts, notice)
  end
  return table.concat(parts, "\n\n")
end

local state = {}
local session_generation = 0

local function reset_state()
  session_generation = session_generation + 1
  state = {}
end

local function with_modifiable(buf, fn)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
  vim.bo[buf].modifiable = true
  local ok, err = pcall(fn)
  vim.bo[buf].modifiable = false
  if not ok then error(err) end
end

local function append_lines(buf, lines)
  with_modifiable(buf, function()
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, lines)
  end)
end

local function append_text(buf, text)
  with_modifiable(buf, function()
    local new_lines = vim.split(text, "\n", { plain = true })
    local last = vim.api.nvim_buf_get_lines(buf, -2, -1, false)[1] or ""
    new_lines[1] = last .. new_lines[1]
    vim.api.nvim_buf_set_lines(buf, -2, -1, false, new_lines)
  end)
end

local function scroll_to_bottom(win, buf)
  if not (win and vim.api.nvim_win_is_valid(win)) then return end
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
  local line_count = vim.api.nvim_buf_line_count(buf)
  pcall(vim.api.nvim_win_set_cursor, win, { line_count, 0 })
end

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local spinner_ns = vim.api.nvim_create_namespace("ai-chat-spinner")

local function spinner_stop()
  local timer = state.spinner_timer
  if timer then
    state.spinner_timer = nil
    timer:stop()
    timer:close()
  end
  if state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf) then
    vim.api.nvim_buf_clear_namespace(state.output_buf, spinner_ns, 0, -1)
  end
end

local function spinner_start(label)
  spinner_stop()
  state.spinner_label = label
  local timer = (vim.uv or vim.loop).new_timer()
  state.spinner_timer = timer
  local i = 0
  timer:start(0, 100, vim.schedule_wrap(function()
    local buf = state.output_buf
    if state.spinner_timer ~= timer then return end
    if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
    i = i % #SPINNER_FRAMES + 1
    vim.api.nvim_buf_clear_namespace(buf, spinner_ns, 0, -1)
    local last = vim.api.nvim_buf_line_count(buf) - 1
    -- 最終行の下の仮想行は、出力がウィンドウを埋めると画面外に出て見えなくなる。
    -- 最終行は常に表示範囲内なので、その行末に出す。
    local text = SPINNER_FRAMES[i] .. " " .. state.spinner_label
    if vim.api.nvim_buf_get_lines(buf, last, last + 1, false)[1] ~= "" then
      text = " " .. text
    end
    vim.api.nvim_buf_set_extmark(buf, spinner_ns, last, 0, {
      virt_text = { { text, "Comment" } },
      virt_text_pos = "eol",
    })
  end))
end

local function is_visible()
  return state.output_win and vim.api.nvim_win_is_valid(state.output_win)
    and state.input_win and vim.api.nvim_win_is_valid(state.input_win)
end

local function has_session()
  return state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf)
    and state.input_buf and vim.api.nvim_buf_is_valid(state.input_buf)
end

-- リクエスト・workflow・`@` の展開のいずれかが進行中か。
local function is_busy()
  return state.job_id ~= nil or state.workflow ~= nil or state.expansion ~= nil
end

local function cancel_expansion()
  if not state.expansion then return false end
  state.expansion.cancel()
  state.expansion = nil
  return true
end

local function notify_hidden_completion(message)
  if is_visible() then return end
  vim.notify(message, vim.log.levels.INFO, { title = "ai-chat" })
end

local function close_windows()
  if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
    pcall(vim.api.nvim_win_close, state.input_win, true)
  end
  if state.output_win and vim.api.nvim_win_is_valid(state.output_win) then
    pcall(vim.api.nvim_win_close, state.output_win, true)
  end
  state.input_win = nil
  state.output_win = nil
end

local function destroy_session()
  spinner_stop()
  cancel_expansion()
  if state.job_id then
    job.stop(state.job_id)
    state.job_id = nil
  end
  close_windows()
  if state.input_buf and vim.api.nvim_buf_is_valid(state.input_buf) then
    pcall(vim.api.nvim_buf_delete, state.input_buf, { force = true })
  end
  if state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf) then
    pcall(vim.api.nvim_buf_delete, state.output_buf, { force = true })
  end
  if state.hud_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, state.hud_augroup)
  end
  reset_state()
end

local function focus_input()
  if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
    vim.api.nvim_set_current_win(state.input_win)
  end
end

local function focus_output()
  if state.output_win and vim.api.nvim_win_is_valid(state.output_win) then
    vim.api.nvim_set_current_win(state.output_win)
  end
end

local function build_winbar(stickies)
  if not stickies or #stickies == 0 then
    return "📌 (none)"
  end
  return "📌 " .. table.concat(stickies, " ")
end

local function update_winbar()
  if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
    vim.wo[state.input_win].winbar = build_winbar(state.stickies)
  end
end

-- 出力ペインの winbar に HUD を出す。真実は state.hud で、表示はその写像。
-- 出力 buf を表示している全ウィンドウに設定する（非表示中は何もしない）。
local function update_output_winbar()
  local buf = state.output_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
  local text = workflow.hud_text(state.hud):gsub("%%", "%%%%")
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      vim.wo[win].winbar = text
    end
  end
end

-- 出力バッファ後半の適用候補。件数・対象ファイル・ブロックをまとめる。
local function collect_candidates()
  if not (state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf)) then
    return { count = 0, files = {}, blocks = {} }
  end
  -- この run で編集開始が記録されていないなら適用候補は無い。
  -- find_all_blocks の nil は gA 用に全ブロックを返すため、候補定義には流用しない。
  if state.workflow_edit_start == nil then
    return { count = 0, files = {}, blocks = {} }
  end
  local blocks = diff.find_all_blocks(state.output_buf, state.workflow_edit_start)
  local files, seen = {}, {}
  for _, block in ipairs(blocks) do
    local path = block.path or "(no path)"
    if not seen[path] then
      seen[path] = true
      table.insert(files, path)
    end
  end
  return { count = #blocks, files = files, blocks = blocks }
end

-- 既存の gA キューを開く。自動 diff もこの経路を使う（自動適用は決してしない）。
local function open_diff_queue(blocks)
  if not blocks or #blocks == 0 then return end
  state.diff_queue = blocks
  local function next_one()
    if not state.diff_queue or #state.diff_queue == 0 then
      state.diff_queue = nil
      return
    end
    local b = table.remove(state.diff_queue, 1)
    diff.show_diff_for_block(b, state, next_one)
  end
  next_one()
end

local function output_append(lines)
  if not (state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf)) then return end
  append_lines(state.output_buf, lines)
  scroll_to_bottom(state.output_win, state.output_buf)
end

-- 送信・workflow・/model 表示で実際に使われるモデル。判定式はここに集約する。
-- opts.model は init.lua の既定値で必ず入る。
local function current_model(opts)
  return state.session_model or opts.model
end

local function build_cmd_ctx(opts)
  return {
    append_output_lines = output_append,
    update_winbar = update_winbar,
    update_output_winbar = update_output_winbar,
    destroy = function() destroy_session() end,
    run_workflow = function(full_rest) M.run_workflow(opts, full_rest) end,
    current_model = function() return current_model(opts) end,
    retry = function(full_rest) M.retry(opts, full_rest) end,
    compact = function(full_rest) M.compact(opts, full_rest) end,
    list_skills = function() return skills.summary_lines(vim.fn.getcwd()) end,
  }
end

local function bufmap(buf, mode, lhs, rhs, desc)
  vim.keymap.set(mode, lhs, rhs, { buffer = buf, silent = true, desc = desc })
end

-- 末尾の日本語句読点だけをコードポイント単位で除去する。
-- Lua の文字クラスはバイト単位のため、そのまま gsub すると末尾の「あ」なども壊れる。
local TRAILING_JP_PUNCT = {
  ["、"] = true, ["。"] = true, ["，"] = true, ["．"] = true,
  ["）"] = true, ["」"] = true, ["】"] = true,
}

local function strip_trailing_jp_punct(token)
  while #token > 0 do
    local start = #token
    while start > 1 do
      local byte = token:byte(start)
      if byte < 0x80 or byte >= 0xC0 then break end
      start = start - 1
    end
    local last = token:sub(start)
    if not TRAILING_JP_PUNCT[last] then break end
    token = token:sub(1, start - 1)
  end
  return token
end

local function setup_output_keymaps(buf)
  bufmap(buf, "n", "i", focus_input, "ai-chat: focus input")
  bufmap(buf, "n", "<C-c>", function() M.stop_job() end, "ai-chat: stop streaming")
  bufmap(buf, "n", "gp", function()
    local word = vim.fn.expand("<cWORD>")
    local cleaned
    -- @grep: は正規表現記号・日本語を含む任意パターンを保持し、末尾の日本語句読点だけ落とす。
    local grep_token = word:match("^(@grep:%S*)")
    if grep_token then
      cleaned = strip_trailing_jp_punct(grep_token)
    elseif vim.startswith(word, "@file:") then
      -- @file: だけは除外指定の `!` と `[^a]` の `^` も含める。文末の感嘆符と区別できない末尾の `!` は落とす。
      cleaned = word:match("^(@[%w:/._%-%*%?%[%]{}~,$!^]+)"):gsub("!+$", "")
    else
      -- それ以外はパス・glob 文字だけで切り出し、後続の本文を取り込まない。
      -- `,` は {a,b} glob、`$` は $ENV を欠かさないために含める。
      cleaned = word:match("^(@[%w:/._%-%*%?%[%]{}~,$]+)")
    end
    if cleaned and #cleaned > 1 then
      require("ai-chat").pin(cleaned)
    end
  end, "ai-chat: pin context under cursor")
  bufmap(buf, "n", "ga", function() require("ai-chat").apply_block_at_cursor() end, "ai-chat: apply diff at cursor")
  bufmap(buf, "n", "gA", function() require("ai-chat").apply_all_blocks() end, "ai-chat: apply all diffs")
  bufmap(buf, "n", "gH", function() require("ai-chat").review_block_pairs_at_cursor() end, "ai-chat: review diff pairs at cursor")
  bufmap(buf, "n", "gy", function() require("ai-chat").yank_block_at_cursor() end, "ai-chat: yank code block")
  bufmap(buf, "n", "]]", function() require("ai-chat").next_block() end, "ai-chat: next code block")
  bufmap(buf, "n", "[[", function() require("ai-chat").prev_block() end, "ai-chat: prev code block")
  bufmap(buf, "n", "R", function() require("ai-chat").resume_workflow() end, "ai-chat: resume aborted workflow")
end

local function setup_input_keymaps(buf)
  bufmap(buf, "n", "<CR>", function() require("ai-chat").send() end, "ai-chat: send")
  bufmap(buf, "i", "<C-CR>", function()
    vim.cmd("stopinsert")
    require("ai-chat").send()
  end, "ai-chat: send")
  bufmap(buf, { "n", "i" }, "<C-c>", function() M.stop_job() end, "ai-chat: stop streaming")
  bufmap(buf, "n", "<Esc>", focus_output, "ai-chat: focus output")
  bufmap(buf, "n", "<C-j>", focus_output, "ai-chat: focus output")
  bufmap(buf, "n", "<Up>", function() M.history_prev() end, "ai-chat: history prev")
  bufmap(buf, "n", "<Down>", function() M.history_next() end, "ai-chat: history next")
end

local function create_output_window(opts)
  vim.cmd("topleft vsplit")
  state.output_win = vim.api.nvim_get_current_win()
  vim.cmd("vertical resize " .. math.floor(vim.o.columns * opts.window.width))
  vim.wo[state.output_win].number = false
  vim.wo[state.output_win].relativenumber = false
end

local function create_input_window(opts)
  vim.cmd("rightbelow split")
  state.input_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_height(state.input_win, opts.window.input_height)
  -- 他のウィンドウの開閉や `<C-w>=` による自動調整で、設定した高さが変わらないようにする。
  vim.wo[state.input_win].winfixheight = true
  vim.wo[state.input_win].number = false
  vim.wo[state.input_win].relativenumber = false
  vim.wo[state.input_win].signcolumn = "no"
end

local function restore_session(opts)
  close_windows()
  -- 元のウィンドウが閉じられた・別タブにある場合は、今フォーカスしている編集ウィンドウを対象にする。
  if not (state.origin_win and vim.api.nvim_win_is_valid(state.origin_win)
      and vim.api.nvim_win_get_tabpage(state.origin_win) == vim.api.nvim_get_current_tabpage()) then
    state.origin_win = vim.api.nvim_get_current_win()
  end
  create_output_window(opts)
  create_input_window(opts)
  vim.api.nvim_win_set_buf(state.output_win, state.output_buf)
  vim.api.nvim_win_set_buf(state.input_win, state.input_buf)

  update_winbar()
  update_output_winbar()
  scroll_to_bottom(state.output_win, state.output_buf)
  focus_input()
end

local function create_fresh_session(opts, has_sel)
  state.origin_win = vim.api.nvim_get_current_win()
  state.messages = {}
  state.prompt_history = {}
  state.history_index = nil
  state.stickies = {}
  state.system = ""
  state.session_model = nil
  state.summary = nil
  state.hud = nil
  state.resume = nil
  state.resume_pending = nil

  -- プロジェクト既定スティッキーを初期値にする。読み込みは新規セッション作成時だけ。
  -- trust 確認のプロンプトが出うるので、ウィンドウ構築の前に読む。
  -- 存在しない・trust 拒否・サブセット外でもチャットは通常どおり開き、警告だけ出す。
  local loaded = stickies.load(vim.fn.getcwd())
  state.stickies = loaded.tokens

  create_output_window(opts)
  state.output_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[state.output_buf].buftype = "nofile"
  vim.bo[state.output_buf].bufhidden = "hide"
  vim.bo[state.output_buf].swapfile = false
  vim.bo[state.output_buf].filetype = "ai-chat"
  vim.api.nvim_win_set_buf(state.output_win, state.output_buf)
  vim.api.nvim_buf_call(state.output_buf, function()
    vim.cmd("setlocal syntax=markdown")
  end)
  vim.bo[state.output_buf].modifiable = false

  -- 出力ペインを再表示したとき、保持している state.hud から winbar を復元する。
  state.hud_augroup = vim.api.nvim_create_augroup("ai-chat-output-winbar", { clear = true })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = state.hud_augroup,
    buffer = state.output_buf,
    callback = function() update_output_winbar() end,
  })

  create_input_window(opts)
  state.input_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[state.input_buf].buftype = "nofile"
  vim.bo[state.input_buf].bufhidden = "hide"
  vim.bo[state.input_buf].swapfile = false
  vim.bo[state.input_buf].filetype = "ai-chat-input"
  vim.bo[state.input_buf].modifiable = true
  -- <C-x><C-o> で / コマンド・@ トークン・@file: パスを補完する。
  -- ユーザーのグローバルな挿入モードマップ（fzf-complete 等）に奪われないよう、入力バッファに限り
  -- バッファローカルの noremap で <C-x><C-o> を組み込みの omni 補完に固定する。
  vim.bo[state.input_buf].omnifunc = "v:lua.require'ai-chat.completion'.omnifunc"
  vim.keymap.set("i", "<C-x><C-o>", "<C-x><C-o>", {
    buffer = state.input_buf, noremap = true, silent = true, desc = "ai-chat: omni completion",
  })
  vim.api.nvim_win_set_buf(state.input_win, state.input_buf)

  local notices = stickies.notice_lines(loaded.notices)
  if not has_sel and vim.tbl_contains(state.stickies, "@sel") then
    table.insert(notices, stickies.SEL_WARNING)
  end
  if #notices > 0 then
    local block = { "" }
    vim.list_extend(block, notices)
    table.insert(block, "")
    output_append(block)
  end

  update_winbar()
  update_output_winbar()

  setup_output_keymaps(state.output_buf)
  setup_input_keymaps(state.input_buf)

  focus_input()
end

function M.open(opts, has_sel)
  if is_visible() then
    focus_input()
    return
  end
  if has_session() then
    restore_session(opts)
    return
  end
  destroy_session()
  create_fresh_session(opts, has_sel)
end

function M.close()
  -- 片方のウィンドウだけ残っている場合も閉じる。
  local function valid(win) return win and vim.api.nvim_win_is_valid(win) end
  if not (valid(state.output_win) or valid(state.input_win)) then return end
  close_windows()
end

function M.toggle_focus(opts)
  if not is_visible() then
    M.open(opts)
    return
  end
  local cur = vim.api.nvim_get_current_win()
  if cur == state.output_win then
    focus_input()
  elseif cur == state.input_win then
    focus_output()
  else
    focus_input()
  end
end

function M.open_with_sel(opts, sel)
  local just_opened = not is_visible()
  if just_opened then
    M.open(opts, true)
  end
  state.sel = sel
  if state.input_buf and vim.api.nvim_buf_is_valid(state.input_buf) then
    local first_line = vim.api.nvim_buf_get_lines(state.input_buf, 0, 1, false)[1] or ""
    if not first_line:match("@sel") then
      local new_first = "@sel " .. first_line
      vim.api.nvim_buf_set_lines(state.input_buf, 0, 1, false, { new_first })
      if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
        pcall(vim.api.nvim_win_set_cursor, state.input_win, { 1, #new_first })
      end
    end
  end
  focus_input()
end

function M.stop_job()
  spinner_stop()
  if cancel_expansion() then output_append({ "[cancelled]", "" }) end
  if state.workflow then state.workflow.cancelled = true end
  if state.job_id then
    job.stop(state.job_id)
    state.job_id = nil
  end
end

function M.pin(token)
  if not commands.is_pinnable(token) then return end
  if not state.stickies then state.stickies = {} end
  for _, s in ipairs(state.stickies) do
    if s == token then return end
  end
  table.insert(state.stickies, token)
  update_winbar()
end

-- スティッキーを先頭に付与したプロンプトを返す（本文に既出のものは除外）
local function apply_stickies(prompt)
  if not state.stickies or #state.stickies == 0 then return prompt end
  local in_prompt = context.extract_token_keys(prompt)
  local additions = {}
  for _, t in ipairs(state.stickies) do
    if not in_prompt[t] then table.insert(additions, t) end
  end
  if #additions == 0 then return prompt end
  return table.concat(additions, " ") .. " " .. prompt
end

-- 出力 buf に表示するユーザー発言の原文。
-- suffix はヘッダのラベルで、nil なら `**You**:`、"(retry)" なら `**You** (retry):`。
local function user_lines(prompt, suffix)
  local lines = { "**You**" .. (suffix or "") .. ":", "" }
  vim.list_extend(lines, vim.split(prompt, "\n", { plain = true }))
  table.insert(lines, "")
  return lines
end

-- @cmd / @tree / @grep の展開結果。model を渡すと、応答の見出しを続ける。
local function result_lines(display_blocks, model)
  local lines = {}
  for _, block in ipairs(display_blocks) do
    vim.list_extend(lines, vim.split(block, "\n", { plain = true }))
    table.insert(lines, "")
  end
  if model then vim.list_extend(lines, { "**" .. model .. "**:", "" }) end
  return lines
end

-- スティッキーを付与した prompt の @ を展開し、on_done(content, display_blocks) に渡す。
-- 待ちが発生する間は state.expansion を持ち、送信などを受け付けない。
local function expand_context(opts, prompt, on_done)
  local gen = session_generation
  local finished = false
  local handle = context.build_user_content(apply_stickies(prompt), state, nil, opts.context,
    function(content, display_blocks)
      finished = true
      if gen ~= session_generation then return end
      if state.expansion then
        state.expansion = nil
        spinner_stop()
      end
      -- 展開中にバッファが消されたら、破棄されたセッションとして送信しない。
      if not has_session() then return end
      on_done(content, display_blocks)
    end)
  if not finished then
    state.expansion = handle
    spinner_start("コンテキスト展開中...")
  end
end

-- 1 回のリクエストを実行し、応答を出力 buf にストリーミング表示する。
-- req: { model, system, messages, label_prefix }
-- cb:  on_done(text)      ストリーム完了時（usage 表示より前に呼ばれうる）
--      on_complete(text)  Deno プロセスの正常終了後（usage 表示まで済んだ後）
--      on_error(msg)
--      on_abort(msg)      中断または異常終了で on_complete に至らなかったとき（on_error の後にも呼ばれうる）
local function run_request(opts, req, cb)
  local gen = session_generation
  local prefix = req.label_prefix or ""
  local job_id
  local function release_job()
    if state.job_id == job_id then state.job_id = nil end
  end
  spinner_start(prefix .. "応答待ち...")
  state.assistant_acc = ""

  local function on_text(text)
    vim.schedule(function()
      if gen ~= session_generation then return end
      if not state.output_buf then return end
      state.spinner_label = prefix .. "生成中..."
      state.assistant_acc = (state.assistant_acc or "") .. text
      append_text(state.output_buf, text)
      scroll_to_bottom(state.output_win, state.output_buf)
    end)
  end

  local done_completed = false
  local final_text = ""
  local pending_usage = nil

  local function emit_usage(json)
    local ok, usage = pcall(vim.json.decode, json)
    if not ok or type(usage) ~= "table" then return end
    local parts = {}
    table.insert(parts, "input=" .. (usage.input_tokens or 0))
    if usage.cache_read_input_tokens and usage.cache_read_input_tokens > 0 then
      table.insert(parts, "cached_read=" .. usage.cache_read_input_tokens)
    end
    if usage.cache_creation_input_tokens and usage.cache_creation_input_tokens > 0 then
      table.insert(parts, "cached_write=" .. usage.cache_creation_input_tokens)
    end
    table.insert(parts, "output=" .. (usage.output_tokens or 0))
    local line = "--- usage: " .. table.concat(parts, " ") .. " ---"
    if state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf) then
      append_lines(state.output_buf, { line, "" })
      scroll_to_bottom(state.output_win, state.output_buf)
    end
    if cb.on_usage then cb.on_usage(usage) end
  end

  local function on_done()
    vim.schedule(function()
      if gen ~= session_generation then return end
      spinner_stop()
      final_text = state.assistant_acc or ""
      if cb.on_done then cb.on_done(final_text) end
      if state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf) then
        append_lines(state.output_buf, { "", "" })
        scroll_to_bottom(state.output_win, state.output_buf)
      end
      -- on_complete（Stop フックの再送など）がある場合は、その判断が済む on_exit まで
      -- 実行中として扱い、間に別の送信が割り込まないようにする。
      if not cb.on_complete then release_job() end
      state.assistant_acc = nil
      done_completed = true
      if pending_usage then
        emit_usage(pending_usage)
        pending_usage = nil
      end
    end)
  end

  local function on_error(msg)
    vim.schedule(function()
      if gen ~= session_generation then return end
      spinner_stop()
      -- ユーザーによる workflow 中断は、エラー表示なしで呼び出し側に伝える
      local cancelled = state.workflow and state.workflow.cancelled
      if not cancelled then
        if state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf) then
          append_lines(state.output_buf, { "", "[ERROR] " .. msg, "" })
          scroll_to_bottom(state.output_win, state.output_buf)
        end
        vim.notify(msg, vim.log.levels.ERROR, { title = "ai-chat" })
      end
      -- 起動済みなら、エラー表示の後もプロセスは動いていることがある。on_exit まで解除しない。
      if job_id <= 0 then release_job() end
      state.assistant_acc = nil
      if cb.on_error then cb.on_error(msg) end
    end)
  end

  local function on_usage(json)
    vim.schedule(function()
      if gen ~= session_generation then return end
      if done_completed then
        emit_usage(json)
      else
        pending_usage = json
      end
    end)
  end

  local function on_exit(code)
    vim.schedule(function()
      if gen ~= session_generation then return end
      -- stop_job は state.job_id を消すので、残っていなければ中断された要求。
      local cancelled = state.job_id ~= job_id
      release_job()
      if code == 0 and done_completed and not cancelled then
        if cb.on_complete then cb.on_complete(final_text) end
      elseif cb.on_abort then
        cb.on_abort("deno exited with code " .. code)
      end
    end)
  end

  job_id = job.start({
    deno_script = opts.deno_script,
    provider = job.resolve_provider(opts.providers, req.model),
    payload = {
      model = req.model,
      system = req.system,
      messages = vim.deepcopy(req.messages),
      max_tokens = opts.max_tokens,
    },
    on_text = on_text,
    on_done = on_done,
    on_error = on_error,
    on_usage = on_usage,
    on_exit = on_exit,
  })
  state.job_id = job_id
end

-- 通常チャット（と /retry）の system。展開中に cwd が変わっても影響しないよう、展開の前に組み立てる。
local function build_chat_system()
  local cwd = vim.fn.getcwd()
  local ok, index = pcall(skills.prompt_index, cwd)
  if not ok then index = nil end
  return build_system(cwd, state.system, nil, nil, state.summary, index)
end

-- 通常チャット要求を送信し、応答を state.messages に積む。
-- /send と /retry が同じ送信経路（system の要約付与を含む）を使うために共通化する。
-- hook_ctx は通常チャット送信だけが渡す。nil（/retry）では Stop フックを実行しない。
local function request_chat(opts, model, system, hook_ctx, on_fail)
  local gen = session_generation
  run_request(opts, {
    model = model,
    system = system,
    messages = state.messages,
  }, {
    on_done = function(text)
      if #text > 0 then
        table.insert(state.messages, { role = "assistant", content = text })
      end
    end,
    on_error = on_fail,
    on_complete = function()
      if gen ~= session_generation then return end
      local resend_started = false
      if hook_ctx then
        local events = hook_ctx.settings and hook_ctx.settings.events
        if events then
          local result = hooks.run_stop(
            events.Stop or {},
            state.messages,
            hook_ctx.stop_hook_active,
            hook_ctx.cwd,
            hook_ctx.deps
          )
          if result.status == "failure" then
            output_append({ "", "[ERROR] hook Stop: " .. result.reason, "" })
          elseif result.decision == "block" and hook_ctx.resend_count == 0 then
            resend_started = true
            hook_ctx.resend_count = 1
            hook_ctx.stop_hook_active = true
            local marker_lines = vim.split(
              "[HOOK] Stop: " .. result.reason .. ", retrying",
              "\n",
              { plain = true }
            )
            table.insert(marker_lines, "")
            output_append(marker_lines)
            local reason_msg = { role = "user", content = result.reason }
            table.insert(state.messages, reason_msg)
            request_chat(opts, model, system, hook_ctx, function()
              -- 再送が失敗したら、user が連続しないよう追加した reason を取り除く
              for i = #state.messages, 1, -1 do
                if state.messages[i] == reason_msg then
                  table.remove(state.messages, i)
                  break
                end
              end
            end)
          end
        end
      end
      if not resend_started then
        notify_hidden_completion("Response complete (chat hidden)")
      end
    end,
  })
end

-- workflow 終了時の後処理。HUD を確定し、復帰状態を更新し、必要なら自動 diff を開く。
local function apply_workflow_finish(info)
  local gen = session_generation
  state.hud = info.hud
  update_output_winbar()
  -- resume が無い終了（COMPLETE や不正な再開位置の ABORT など）で古い再開状態を残さない
  state.resume = info.result ~= "COMPLETE" and info.resume or nil

  local candidates = info.candidates or { count = 0, blocks = {} }
  local visible = is_visible()
  local function notify_candidates()
    vim.notify(
      ("Workflow %s: %d candidate block(s). Use gA in the output pane."):format(info.result, candidates.count),
      vim.log.levels.INFO,
      { title = "ai-chat" }
    )
  end

  if candidates.count < 1 then
    if not visible then
      notify_hidden_completion(("Workflow %s finished (chat hidden)"):format(info.result))
    end
    return
  end

  if not visible then
    notify_candidates()
    return
  end

  local cur = vim.api.nvim_get_current_win()
  local on_chat = cur == state.input_win
    or (state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf)
      and vim.api.nvim_win_get_buf(cur) == state.output_buf)
  if on_chat then
    -- on_end が state.workflow を解除した後に開く（実行中扱いのまま diff UI を出さない）
    vim.schedule(function()
      if gen ~= session_generation then return end
      if not is_visible() then return end
      open_diff_queue(candidates.blocks)
    end)
  else
    notify_candidates()
  end
end

-- workflow 実行用の env。新規実行と復帰の両方が同じ経路を使う。
local function make_workflow_env(opts, run, session_model)
  local gen = session_generation
  return {
    model_for = function(step)
      return step.model or session_model
    end,
    request = function(step, user_text, cb)
      if gen ~= session_generation or state.workflow ~= run then return end
      run_request(opts, {
        model = step.model or session_model,
        system = build_system(run.cwd, state.system, step.persona, workflow.NOTICE),
        messages = { { role = "user", content = user_text } },
        label_prefix = step.name .. ": ",
      }, vim.tbl_extend("force", cb, { on_abort = cb.on_error }))
    end,
    print = function(lines)
      if gen ~= session_generation then return end
      output_append(lines)
    end,
    mark_edit_start = function()
      if gen ~= session_generation then return end
      if state.output_buf and vim.api.nvim_buf_is_valid(state.output_buf) then
        state.workflow_edit_start = vim.api.nvim_buf_line_count(state.output_buf)
        state.workflow_cwd = run.cwd
      end
    end,
    check_edit = function(text)
      if gen ~= session_generation then return {} end
      return diff.validate_edit_for_state(text, state)
    end,
    is_cancelled = function()
      return run.cancelled
    end,
    hud = function(snapshot)
      if gen ~= session_generation then return end
      state.hud = snapshot
      update_output_winbar()
    end,
    finish = function(info)
      if gen ~= session_generation then return end
      if info.resume then info.resume.cwd = run.cwd end
      apply_workflow_finish(info)
    end,
    candidates = function()
      if gen ~= session_generation then return { count = 0, files = {}, blocks = {} } end
      return collect_candidates()
    end,
    now = os.time,
    on_end = function()
      if state.workflow == run then state.workflow = nil end
    end,
  }
end

function M.send(opts)
  if is_busy() then return end
  if not is_visible() then return end

  local lines = vim.api.nvim_buf_get_lines(state.input_buf, 0, -1, false)
  local prompt = table.concat(lines, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
  if #prompt == 0 then return end

  -- 入力 buf をクリア（コマンド処理で state がリセットされる前に先に行う）
  vim.api.nvim_buf_set_lines(state.input_buf, 0, -1, false, { "" })

  -- スラッシュコマンド
  if commands.handle(prompt, state, build_cmd_ctx(opts)) then
    return
  end

  table.insert(state.prompt_history, prompt)
  state.history_index = nil

  local cwd = vim.fn.getcwd()
  local hook_deps = hooks.default_deps()
  local loaded = hooks.load(cwd, hook_deps)
  local notice_lines = hooks.notice_lines(loaded.status)
  if #notice_lines > 0 then
    output_append(notice_lines)
  end

  local model = current_model(opts)
  local system = build_chat_system()
  output_append(user_lines(prompt))

  expand_context(opts, prompt, function(user_content, display_blocks)
    local hook_display = nil
    if loaded.status == "valid" then
      local result = hooks.run_prompt(loaded.events.UserPromptSubmit or {}, prompt, cwd, hook_deps)
      if result.status == "failure" then
        hook_display = "[ERROR] hook UserPromptSubmit: " .. result.reason
      elseif result.context then
        user_content = user_content .. "\n\n" .. result.context
        hook_display = "[HOOK] UserPromptSubmit: " .. result.context
      end
    end

    output_append(result_lines(display_blocks, model))

    if hook_display then
      local display_lines = vim.split(hook_display, "\n", { plain = true })
      table.insert(display_lines, "")
      output_append(display_lines)
    end

    state.workflow_edit_start = nil
    state.last_prompt = prompt
    table.insert(state.messages, { role = "user", content = user_content })

    local hook_ctx = nil
    if loaded.status == "valid" then
      hook_ctx = {
        settings = loaded,
        resend_count = 0,
        stop_hook_active = false,
        cwd = cwd,
        deps = hook_deps,
      }
    end
    request_chat(opts, model, system, hook_ctx)
  end)
end

-- 直近の user 要求を履歴重複なしで再生成する。
-- full_rest が空なら保存済みの user content を再送し、非空ならその内容で user を置き換える。
function M.retry(opts, full_rest)
  if is_busy() then return end
  if not has_session() then return end

  -- 対象 user の検証は状態を変更する前に行う。
  local target_idx
  for i = #state.messages, 1, -1 do
    if state.messages[i].role == "user" then
      target_idx = i
      break
    end
  end
  if not target_idx then
    output_append({ "", "[ERROR] /retry: no previous request", "" })
    return
  end

  local text = (full_rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local edited = #text > 0
  local model = current_model(opts)

  local system = build_chat_system()

  state.history_index = nil

  -- 古い assistant 応答を履歴から取り除く（置換のため残さない）。
  local function drop_reply()
    if #state.messages > 0 and state.messages[#state.messages].role == "assistant" then
      table.remove(state.messages)
    end
  end

  if not edited then
    -- 保存済みの user content をそのまま再送する。@cmd の再実行や @ の再展開はしない。
    drop_reply()
    state.workflow_edit_start = nil
    output_append(user_lines(state.last_prompt or "(previous request)", " (retry)"))
    output_append(result_lines({}, model))
    request_chat(opts, model, system)
    return
  end

  table.insert(state.prompt_history, text)
  output_append(user_lines(text, " (retry, edited)"))
  -- 履歴の置き換えは展開後に行い、展開をキャンセルしたときは元の会話を残す。
  expand_context(opts, text, function(user_content, display_blocks)
    drop_reply()
    -- 直近の 1 往復のうち user を取り除き、編集内容で置き換える。
    if #state.messages > 0 and state.messages[#state.messages].role == "user" then
      table.remove(state.messages)
    end
    state.workflow_edit_start = nil
    state.last_prompt = text
    table.insert(state.messages, { role = "user", content = user_content })
    output_append(result_lines(display_blocks, model))
    request_chat(opts, model, system)
  end)
end

-- 会話履歴を要約し、以降の通常チャットの system に引き継ぐ。
function M.compact(opts, full_rest)
  if is_busy() then return end
  if not has_session() then return end

  if ((full_rest or ""):gsub("^%s+", ""):gsub("%s+$", "")) ~= "" then
    output_append({ "", "[ERROR] /compact takes no arguments", "" })
    return
  end
  if not state.messages or #state.messages == 0 then
    output_append({ "", "[ERROR] /compact: no conversation history", "" })
    return
  end

  local n = #state.messages
  local parts = {}
  if state.summary and state.summary ~= "" then
    table.insert(parts, "## これまでの会話の要約\n\n" .. state.summary)
  end
  for _, m in ipairs(state.messages) do
    local label = m.role == "user" and "[user]" or "[assistant]"
    local content = m.content
    if type(content) ~= "string" then content = vim.json.encode(content) end
    table.insert(parts, label .. "\n" .. content)
  end
  local transcript = table.concat(parts, "\n\n")

  output_append({ "", "--- compact: summarizing " .. n .. " messages ---", "" })

  run_request(opts, {
    model = current_model(opts),
    system = COMPACT_SYSTEM,
    messages = { { role = "user", content = transcript } },
    label_prefix = "compact: ",
  }, {
    on_done = function(text)
      if not text or text:match("^%s*$") then
        output_append({ "", "[ERROR] /compact: empty summary", "" })
        vim.notify("/compact: empty summary", vim.log.levels.ERROR, { title = "ai-chat" })
        return
      end
      state.summary = text
      state.last_prompt = nil
      state.messages = {}
      state.history_index = nil
      output_append({ "", "--- compacted ---", "" })
    end,
  })
end

-- /workflow の実行。full_rest はコマンド名以降の全文（複数行を含む）。
function M.run_workflow(opts, full_rest)
  if is_busy() then return end

  local map, load_err = workflow.resolve(opts)
  if load_err then
    output_append({ "", "[ERROR] .ai-chat/workflows.lua: " .. load_err, "" })
  end

  local name, task = workflow.parse_args(full_rest, map)
  if not name then
    output_append(workflow.list_lines(map))
    return
  end
  if task == "" then
    output_append({ "", "[ERROR] /workflow requires a task", "" })
    return
  end

  local def = map[name].def
  local verr = workflow.validate(def)
  if verr then
    output_append({ "", "[ERROR] workflow '" .. name .. "': " .. verr, "" })
    return
  end

  local session_model = current_model(opts)
  -- 展開中に cwd が変わっても、タスクと同じプロジェクトの CLAUDE.md を全 step で使う。
  local cwd = vim.fn.getcwd()
  output_append(user_lines(task))
  -- @ コンテキスト（@cmd / @tree / @grep を含む）とスティッキーは開始時に 1 回だけ展開する
  expand_context(opts, task, function(task_content, display_blocks)
    output_append(result_lines(display_blocks))

    local run = { cancelled = false, cwd = cwd }
    -- 新規実行は前回の復帰待ち状態を破棄する（解決・検証・展開で終わった場合は破棄しない）。
    state.resume = nil
    state.workflow = run
    state.workflow_edit_start = nil

    workflow.run(def, name, task_content, make_workflow_env(opts, run, session_model))
  end)
end

-- R: ABORT した workflow を保持状態から再開する。@ の再展開や def の再読込・再検証はしない。
function M.resume_workflow(opts)
  if is_busy() or state.resume_pending or not has_session() then return end
  local resume = state.resume
  if not resume then
    vim.notify("No aborted workflow to resume", vim.log.levels.INFO, { title = "ai-chat" })
    return
  end

  local function start(max_steps)
    if state.resume ~= resume or is_busy() then return end
    state.resume = nil
    local run = { cancelled = false, cwd = resume.cwd }
    state.workflow = run
    local hud = state.hud
    workflow.run(resume.def, resume.name, resume.task, make_workflow_env(opts, run, current_model(opts)), {
      start_index = resume.index,
      is_retry = resume.reason_kind ~= "maxSteps",
      count = resume.count,
      max_steps = max_steps or resume.max_steps,
      vars = resume.vars,
      elapsed_base = hud and hud.elapsed or 0,
      usage_base = hud and hud.usage or nil,
    })
  end

  -- max_steps だけは上限をユーザー入力で決めてから、未実行の次 step を新規実行扱いで再開する。
  if resume.reason_kind ~= "maxSteps" then
    start(nil)
    return
  end

  state.resume_pending = true
  local gen = session_generation
  vim.ui.input({
    prompt = ("New max steps for workflow '%s' (current %d): "):format(resume.name, resume.max_steps),
    default = tostring(resume.max_steps + 10),
  }, function(input)
    if gen ~= session_generation then return end
    state.resume_pending = nil
    if state.resume ~= resume or is_busy() then return end
    local trimmed = vim.trim(input or "")
    if trimmed == "" then return end
    local value = tonumber(trimmed)
    if not value or value ~= math.floor(value) or value <= resume.count then
      vim.notify("Invalid max steps; resume cancelled", vim.log.levels.WARN, { title = "ai-chat" })
      return
    end
    start(value)
  end)
end

function M.apply_block_at_cursor()
  if not (state.output_buf and state.output_win and vim.api.nvim_win_is_valid(state.output_win)) then return end
  local row = vim.api.nvim_win_get_cursor(state.output_win)[1]
  local block = diff.find_block_at_cursor(state.output_buf, row)
  if not block then
    vim.notify("No code block at cursor", vim.log.levels.WARN, { title = "ai-chat" })
    return
  end
  diff.show_diff_for_block(block, state, nil)
end

function M.apply_all_blocks()
  if not state.output_buf then return end
  local blocks = diff.find_all_blocks(state.output_buf, state.workflow_edit_start)
  if #blocks == 0 then
    vim.notify("No code blocks in chat", vim.log.levels.WARN, { title = "ai-chat" })
    return
  end
  open_diff_queue(blocks)
end

-- gH: カーソル下の 1 ブロックの SEARCH/REPLACE ペアを 1 つずつ確認して適用する。
function M.review_block_pairs_at_cursor()
  if not (state.output_buf and state.output_win and vim.api.nvim_win_is_valid(state.output_win)) then return end
  local row = vim.api.nvim_win_get_cursor(state.output_win)[1]
  local block = diff.find_block_at_cursor(state.output_buf, row)
  if not block then
    vim.notify("No code block at cursor", vim.log.levels.WARN, { title = "ai-chat" })
    return
  end
  diff.review_block_pairs(block, state, nil)
end

function M.yank_block_at_cursor()
  if not (state.output_buf and state.output_win and vim.api.nvim_win_is_valid(state.output_win)) then return end
  local row = vim.api.nvim_win_get_cursor(state.output_win)[1]
  local block = diff.find_block_at_cursor(state.output_buf, row)
  if not block then
    vim.notify("No code block at cursor", vim.log.levels.WARN, { title = "ai-chat" })
    return
  end
  local body = table.concat(block.body_lines, "\n")
  vim.fn.setreg("+", body)
  vim.fn.setreg('"', body)
  vim.notify("Yanked code block (" .. #block.body_lines .. " lines)", vim.log.levels.INFO, { title = "ai-chat" })
end

function M.jump_to_block(direction)
  if not (state.output_buf and state.output_win and vim.api.nvim_win_is_valid(state.output_win)) then return end
  local row = vim.api.nvim_win_get_cursor(state.output_win)[1]
  local target = direction > 0
    and diff.find_next_block(state.output_buf, row)
    or diff.find_prev_block(state.output_buf, row)
  if target then
    vim.api.nvim_win_set_cursor(state.output_win, { target.start_line, 0 })
  end
end

local function set_input_lines(text)
  if not (state.input_buf and vim.api.nvim_buf_is_valid(state.input_buf)) then return end
  vim.api.nvim_buf_set_lines(state.input_buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
end

function M.history_prev()
  if not state.prompt_history or #state.prompt_history == 0 then return end
  if state.history_index == nil then
    state.history_index = #state.prompt_history
  elseif state.history_index > 1 then
    state.history_index = state.history_index - 1
  end
  local prompt = state.prompt_history[state.history_index]
  if prompt then set_input_lines(prompt) end
end

function M.history_next()
  if not state.prompt_history or state.history_index == nil then return end
  if state.history_index < #state.prompt_history then
    state.history_index = state.history_index + 1
    set_input_lines(state.prompt_history[state.history_index])
  else
    state.history_index = nil
    set_input_lines("")
  end
end

return M
