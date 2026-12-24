local M = {}
local context = require("ai-chat.context")

local function parse_header(info)
  if info == nil or info == "" then return "", nil end
  local lang, path = info:match("^([^:]*):(.+)$")
  if path then return lang, path end
  return info, nil
end

-- 行リストからコードブロックを集める。返り値: blocks, unclosed（閉じられないまま終わったブロック、無ければ nil）
local function parse_blocks(lines, start_line)
  local blocks = {}
  local in_block = false
  local current
  local open_len = 0
  for i, line in ipairs(lines) do
    if not in_block then
      -- 開きフェンス：3 個以上のバッククォート（CommonMark 同様、長いフェンスで入れ子を表現できる）
      local ticks, info = line:match("^(`+)(.*)$")
      if ticks and #ticks >= 3 then
        local lang, path = parse_header(info)
        current = {
          start_line = i,
          lang = lang,
          path = path,
          body_lines = {},
        }
        in_block = true
        open_len = #ticks
      end
    else
      -- 閉じフェンス：開きフェンス以上の長さのバッククォートのみの行
      local ticks = line:match("^(`+)%s*$")
      if ticks and #ticks >= open_len then
        current.end_line = i
        if not start_line or current.start_line >= start_line then
          table.insert(blocks, current)
        end
        current = nil
        in_block = false
      else
        table.insert(current.body_lines, line)
      end
    end
  end
  return blocks, current
end

-- start_line を渡すと、その行以降に始まるブロックだけを返す
function M.find_all_blocks(buf, start_line)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  return (parse_blocks(lines, start_line))
end

function M.find_block_at_cursor(buf, cursor_row)
  for _, b in ipairs(M.find_all_blocks(buf)) do
    if cursor_row >= b.start_line and cursor_row <= b.end_line then
      return b
    end
  end
  return nil
end

function M.find_next_block(buf, cursor_row)
  for _, b in ipairs(M.find_all_blocks(buf)) do
    if b.start_line > cursor_row then return b end
  end
  return nil
end

function M.find_prev_block(buf, cursor_row)
  local prev
  for _, b in ipairs(M.find_all_blocks(buf)) do
    if b.start_line < cursor_row then
      prev = b
    else
      break
    end
  end
  return prev
end

local function normalize_path(path)
  return vim.fn.resolve(vim.fn.fnamemodify(path, ":p"))
end

-- パスに対応するロード済みバッファを返す。未ロードのバッファはディスク扱いに残す。
local function find_loaded_buffer(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(b)
      and vim.api.nvim_buf_is_loaded(b)
      and vim.bo[b].buftype == ""
      and vim.bo[b].modifiable
    then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" and normalize_path(name) == path then
        return b
      end
    end
  end
  return nil
end

-- 相対パスの基準。workflow の適用候補は、途中で cwd が変わっても開始時の cwd で解決し、
-- 別プロジェクトの同名ファイルを変更しないようにする。それ以外は現在の cwd を使う。
-- start_line の無いブロック（step 直後の検証）は、実行中の workflow の出力として扱う。
local function base_dir(block, state)
  local start = state and state.workflow_edit_start
  if start and state.workflow_cwd and (not block.start_line or block.start_line >= start) then
    return state.workflow_cwd
  end
  return vim.fn.getcwd()
end

local function resolve_target(block, state)
  if block.path and block.path ~= "" then
    local path = normalize_path(context.absolute_path(vim.fn.expand(block.path), base_dir(block, state)))
    local buf = find_loaded_buffer(path)
    if buf then
      return {
        kind = "buf",
        buf = buf,
        path = path,
      }
    end
    return {
      kind = "path",
      path = path,
    }
  end
  if state and state.origin_win and vim.api.nvim_win_is_valid(state.origin_win) then
    local buf = vim.api.nvim_win_get_buf(state.origin_win)
    if vim.api.nvim_buf_is_valid(buf) then
      return {
        kind = "buf",
        buf = buf,
        path = vim.api.nvim_buf_get_name(buf),
      }
    end
  end
  return nil
end

-- SEARCH/REPLACE ブロックを走査する。返り値: pairs_list, errs（構造の不整合の説明）
local function scan_search_replace(body_lines)
  local pairs_list, errs = {}, {}
  local mode = "outside"
  local cur_search, cur_replace
  for _, line in ipairs(body_lines) do
    if mode == "outside" and line:match("^<<<<<<<%s*SEARCH") then
      mode = "search"
      cur_search = {}
      cur_replace = {}
    elseif mode == "search" and line:match("^=======%s*$") then
      mode = "replace"
    elseif mode == "replace" and line:match("^>>>>>>>%s*REPLACE") then
      table.insert(pairs_list, { search = cur_search, replace = cur_replace })
      mode = "outside"
    elseif mode == "search" then
      if line:match("^<<<<<<<%s*SEARCH") or line:match("^>>>>>>>%s*REPLACE") then
        table.insert(errs, "SEARCH ブロック内に区切り行 `=======` がないまま次のマーカーが現れた")
      end
      table.insert(cur_search, line)
    elseif mode == "replace" then
      if line:match("^<<<<<<<%s*SEARCH") then
        table.insert(errs, "REPLACE の終端 `>>>>>>> REPLACE` がないまま次の `<<<<<<< SEARCH` が現れた")
      end
      table.insert(cur_replace, line)
    elseif line:match("^=======%s*$") or line:match("^>>>>>>>%s*REPLACE") then
      table.insert(errs, "`<<<<<<< SEARCH` に対応しないマーカー行 `" .. line .. "` がある")
    end
  end
  if mode == "search" then
    table.insert(errs, "最後の SEARCH ブロックに `=======` も `>>>>>>> REPLACE` もない")
  elseif mode == "replace" then
    table.insert(errs, "最後の SEARCH/REPLACE ブロックに終端 `>>>>>>> REPLACE` がない")
  end
  return pairs_list, errs
end

local function parse_search_replace(body_lines)
  local pairs_list = scan_search_replace(body_lines)
  if #pairs_list == 0 then return nil end
  return pairs_list
end

-- needle が text に一致する開始位置の数を数える。1 文字ずつずらして重なりも数える。
local function count_matches(text, needle)
  local count = 0
  local pos = 1
  while true do
    local s = text:find(needle, pos, true)
    if not s then break end
    count = count + 1
    pos = s + 1
  end
  return count
end

-- base_index は pairs_list 先頭ペアの通し番号。エラー文言のペア番号に使う。
local function apply_pairs(current_lines, pairs_list, base_index)
  base_index = base_index or 1
  local text = table.concat(current_lines, "\n")
  for i, pair in ipairs(pairs_list) do
    local block_index = base_index + i - 1
    local search_text = table.concat(pair.search, "\n")
    local replace_text = table.concat(pair.replace, "\n")
    -- 空の SEARCH は新規ファイル作成用なので一意性検査の対象外とする。
    if search_text ~= "" then
      local matches = count_matches(text, search_text)
      if matches >= 2 then
        return nil, string.format(
          "SEARCH block #%d matched %d places in target; add surrounding context to make the SEARCH unique",
          block_index, matches)
      end
    end
    local s, e = text:find(search_text, 1, true)
    if not s then
      return nil, string.format("SEARCH block #%d not found in target", block_index)
    end
    text = text:sub(1, s - 1) .. replace_text .. text:sub(e + 1)
  end
  return vim.split(text, "\n", { plain = true }), nil
end

local function read_target_lines(target)
  if target.kind == "path" then
    if vim.fn.filereadable(target.path) == 1 then
      return vim.fn.readfile(target.path)
    end
    return {}
  end
  return vim.api.nvim_buf_get_lines(target.buf, 0, -1, false)
end

local function apply(target, new_lines)
  if target.kind == "path" then
    local dir = vim.fn.fnamemodify(target.path, ":h")
    if dir ~= "" and vim.fn.isdirectory(dir) == 0 then
      vim.fn.mkdir(dir, "p")
    end
    vim.fn.writefile(new_lines, target.path)
    -- ロード済みバッファは resolve_target が kind="buf" にするので、ここに来るのは未ロードのみ。
    -- 未ロードのバッファは次回ロード時にディスクから読み直されるので触らない。
    vim.notify("Applied: " .. target.path, vim.log.levels.INFO, { title = "ai-chat" })
  else
    vim.api.nvim_buf_set_lines(target.buf, 0, -1, false, new_lines)
    vim.notify("Applied to buffer", vim.log.levels.INFO, { title = "ai-chat" })
  end
end

-- AI が出した変更（Markdown テキスト）の整合性を機械的に検査する。
-- read_target(path) は対象ファイルの行リストを返す（path が nil のときは出力ペイン外の既定の対象、
-- 取得できなければ nil で、その場合 SEARCH の存在確認は行わない）。
-- 返り値: 問題の説明のリスト（問題なしなら空）
function M.validate_edit(text, read_target)
  local problems = {}
  local blocks, unclosed = parse_blocks(vim.split(text, "\n", { plain = true }))
  if unclosed then
    table.insert(problems, string.format(
      "コードブロックのフェンスが閉じていない（行 %d: `%s`）",
      unclosed.start_line, (unclosed.lang or "") .. (unclosed.path and (":" .. unclosed.path) or "")
    ))
  end
  if #blocks == 0 and not unclosed then
    table.insert(problems, "コードブロックが見つからない")
  end
  for _, block in ipairs(blocks) do
    local label = string.format("行 %d のブロック(%s)", block.start_line, block.path or "パス指定なし")
    local pairs_list, errs = scan_search_replace(block.body_lines)
    for _, e in ipairs(errs) do
      table.insert(problems, label .. ": " .. e)
    end
    if #pairs_list > 0 and #errs == 0 then
      local lines = read_target(block.path)
      if lines then
        local _, err = apply_pairs(lines, pairs_list)
        if err then table.insert(problems, label .. ": " .. err) end
      end
    end
  end
  return problems
end

-- ga / gA と同じ対象解決（パス指定 or 直前の編集バッファ）で validate_edit を呼ぶ
function M.validate_edit_for_state(text, state)
  return M.validate_edit(text, function(path)
    local target = resolve_target({ path = path }, state)
    return target and read_target_lines(target) or nil
  end)
end

function M.show_diff_for_block(block, state, on_done)
  local target = resolve_target(block, state)
  if not target then
    vim.notify("No target file or buffer for diff", vim.log.levels.ERROR, { title = "ai-chat" })
    if on_done then on_done() end
    return
  end

  local current_lines = read_target_lines(target)
  local pairs_list = parse_search_replace(block.body_lines)
  local new_lines
  if pairs_list then
    local result, err = apply_pairs(current_lines, pairs_list)
    if err then
      vim.notify("ai-chat diff: " .. err, vim.log.levels.ERROR, { title = "ai-chat" })
      if on_done then vim.schedule(on_done) end
      return
    end
    new_lines = result
  else
    new_lines = vim.deepcopy(block.body_lines)
  end

  vim.cmd("tabnew")
  local tabpage = vim.api.nvim_get_current_tabpage()

  local left_win = vim.api.nvim_get_current_win()
  local left_buf = vim.api.nvim_get_current_buf()
  vim.bo[left_buf].buftype = "nofile"
  vim.bo[left_buf].bufhidden = "wipe"
  vim.bo[left_buf].swapfile = false
  vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, current_lines)
  local label_target = (target.path ~= "" and target.path) or "[buffer]"
  pcall(vim.api.nvim_buf_set_name, left_buf, "[ai-chat current] " .. label_target)
  if block.lang and block.lang ~= "" then
    pcall(function() vim.bo[left_buf].filetype = block.lang end)
  end
  vim.cmd("diffthis")
  vim.wo[left_win].foldenable = false

  vim.cmd("rightbelow vnew")
  local right_win = vim.api.nvim_get_current_win()
  local right_buf = vim.api.nvim_get_current_buf()
  vim.bo[right_buf].buftype = "nofile"
  vim.bo[right_buf].bufhidden = "wipe"
  vim.bo[right_buf].swapfile = false
  vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, new_lines)
  pcall(vim.api.nvim_buf_set_name, right_buf, "[ai-chat new] " .. label_target)
  if block.lang and block.lang ~= "" then
    pcall(function() vim.bo[right_buf].filetype = block.lang end)
  end
  vim.cmd("diffthis")
  vim.wo[right_win].foldenable = false

  local closed = false
  local function close_and_done(do_apply)
    if closed then return end
    closed = true
    if do_apply then
      local final_lines = (vim.api.nvim_buf_is_valid(right_buf)
        and vim.api.nvim_buf_get_lines(right_buf, 0, -1, false))
        or new_lines
      apply(target, final_lines)
    end
    if vim.api.nvim_tabpage_is_valid(tabpage) then
      local nr = vim.api.nvim_tabpage_get_number(tabpage)
      pcall(vim.cmd, "tabclose " .. nr)
    end
    if on_done then
      vim.schedule(on_done)
    end
  end

  for _, b in ipairs({ left_buf, right_buf }) do
    vim.keymap.set("n", "<CR>", function() close_and_done(true) end,
      { buffer = b, silent = true, desc = "ai-chat: apply diff" })
    vim.keymap.set("n", "q", function() close_and_done(false) end,
      { buffer = b, silent = true, desc = "ai-chat: cancel diff" })
    vim.keymap.set("n", "]]", function() vim.cmd("normal! ]c") end,
      { buffer = b, silent = true, desc = "ai-chat: next diff hunk" })
    vim.keymap.set("n", "[[", function() vim.cmd("normal! [c") end,
      { buffer = b, silent = true, desc = "ai-chat: prev diff hunk" })
  end
end

-- gH の入口。ブロック内の SEARCH/REPLACE ペアと構造エラーを返す。
function M.scan_pairs(block)
  return scan_search_replace(block.body_lines)
end

-- gH 用の vimdiff タブを 1 ペア分開き、決定を cb(decision, adopted_lines) で返す。
-- decision は "adopt" / "reject" / "abort"。タブを <CR> / q 以外で閉じた場合は "abort"。
local function review_pair_tab(block, target, current_lines, candidate_lines, cb)
  local label_target = (target.path ~= "" and target.path) or "[buffer]"

  vim.cmd("tabnew")
  local tabpage = vim.api.nvim_get_current_tabpage()

  local left_win = vim.api.nvim_get_current_win()
  local left_buf = vim.api.nvim_get_current_buf()
  vim.bo[left_buf].buftype = "nofile"
  vim.bo[left_buf].bufhidden = "wipe"
  vim.bo[left_buf].swapfile = false
  vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, current_lines)
  pcall(vim.api.nvim_buf_set_name, left_buf, "[ai-chat current] " .. label_target)
  if block.lang and block.lang ~= "" then
    pcall(function() vim.bo[left_buf].filetype = block.lang end)
  end
  vim.cmd("diffthis")
  vim.wo[left_win].foldenable = false

  vim.cmd("rightbelow vnew")
  local right_win = vim.api.nvim_get_current_win()
  local right_buf = vim.api.nvim_get_current_buf()
  vim.bo[right_buf].buftype = "nofile"
  vim.bo[right_buf].bufhidden = "wipe"
  vim.bo[right_buf].swapfile = false
  vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, candidate_lines)
  pcall(vim.api.nvim_buf_set_name, right_buf, "[ai-chat new] " .. label_target)
  if block.lang and block.lang ~= "" then
    pcall(function() vim.bo[right_buf].filetype = block.lang end)
  end
  vim.cmd("diffthis")
  vim.wo[right_win].foldenable = false

  local decided = false
  local group = vim.api.nvim_create_augroup("ai-chat-hunk-review-" .. tabpage, { clear = true })

  local function close_tab()
    if vim.api.nvim_tabpage_is_valid(tabpage) then
      local nr = vim.api.nvim_tabpage_get_number(tabpage)
      pcall(vim.cmd, "tabclose " .. nr)
    end
    pcall(vim.api.nvim_del_augroup_by_id, group)
  end

  local function decide(decision)
    if decided then return end
    decided = true
    local adopted_lines
    if decision == "adopt" and vim.api.nvim_buf_is_valid(right_buf) then
      adopted_lines = vim.api.nvim_buf_get_lines(right_buf, 0, -1, false)
    end
    close_tab()
    vim.schedule(function() cb(decision, adopted_lines) end)
  end

  -- キー以外（:q / :tabclose など）で閉じられたら中断する。
  local function on_closed()
    if decided then return end
    decided = true
    pcall(vim.api.nvim_del_augroup_by_id, group)
    -- 片方のウィンドウだけ閉じられても、残りのレビュー用タブを残さない。
    vim.schedule(function()
      close_tab()
      cb("abort")
    end)
  end
  vim.api.nvim_create_autocmd("WinClosed", { group = group, pattern = tostring(left_win), callback = on_closed })
  vim.api.nvim_create_autocmd("WinClosed", { group = group, pattern = tostring(right_win), callback = on_closed })

  for _, b in ipairs({ left_buf, right_buf }) do
    vim.keymap.set("n", "<CR>", function() decide("adopt") end,
      { buffer = b, silent = true, desc = "ai-chat: adopt pair" })
    vim.keymap.set("n", "q", function() decide("reject") end,
      { buffer = b, silent = true, desc = "ai-chat: reject pair" })
    vim.keymap.set("n", "]]", function() vim.cmd("normal! ]c") end,
      { buffer = b, silent = true, desc = "ai-chat: next diff hunk" })
    vim.keymap.set("n", "[[", function() vim.cmd("normal! [c") end,
      { buffer = b, silent = true, desc = "ai-chat: prev diff hunk" })
  end
end

-- gH: カーソル下のブロックのペアを 1 つずつ確認し、採用分だけを全決定後に 1 回書き込む。
-- deps は { confirm, notify, show_diff, apply }。テストで差し替える。
function M.review_block_pairs(block, state, deps)
  deps = deps or {}
  local notify = deps.notify or function(msg, level)
    vim.notify(msg, level, { title = "ai-chat" })
  end
  local show_diff = deps.show_diff or M.show_diff_for_block
  local apply_fn = deps.apply or apply

  local target = resolve_target(block, state)
  if not target then
    notify("No target file or buffer for diff", vim.log.levels.ERROR)
    return
  end

  local pairs_list, errs = scan_search_replace(block.body_lines)
  -- 構造エラーはペア数やフォールバックより先に中止する。
  if #errs > 0 then
    notify("ai-chat diff: " .. errs[1], vim.log.levels.ERROR)
    return
  end
  -- マーカーが 1 つも無いブロックは既存の全文置換差分にフォールバックする。
  if #pairs_list == 0 then
    show_diff(block, state, nil)
    return
  end

  local confirm = deps.confirm or function(current_lines, candidate_lines, _, cb)
    review_pair_tab(block, target, current_lines, candidate_lines, cb)
  end

  local working = read_target_lines(target)
  local base = vim.deepcopy(working)
  local total = #pairs_list
  local adopted, rejected = 0, 0
  local i = 1
  local aborted = false

  local function finish()
    if adopted > 0 then
      -- レビュー中にターゲットが編集されていたら、古い内容での上書きを避けて中止する。
      if not vim.deep_equal(read_target_lines(target), base) then
        notify("ai-chat: target changed during review; nothing applied", vim.log.levels.WARN)
        return
      end
      apply_fn(target, working)
      notify(string.format("ai-chat: applied %d/%d pairs (%d rejected)", adopted, total, rejected),
        vim.log.levels.INFO)
    else
      notify("ai-chat: no pairs applied", vim.log.levels.INFO)
    end
  end

  local step
  step = function()
    if aborted then return end
    if i > total then
      finish()
      return
    end
    local pair = pairs_list[i]
    local index = i
    i = i + 1
    local candidate, err = apply_pairs(working, { pair }, index)
    if err then
      -- SEARCH が見つからない、または複数一致するペアは却下として数え、残りの確認を続行する。
      notify("ai-chat diff: " .. err, vim.log.levels.ERROR)
      rejected = rejected + 1
      vim.schedule(step)
      return
    end
    confirm(working, candidate, index, function(decision, adopted_lines)
      if decision == "adopt" then
        working = adopted_lines or candidate
        adopted = adopted + 1
        vim.schedule(step)
      elseif decision == "reject" then
        rejected = rejected + 1
        vim.schedule(step)
      else
        -- 中断: 書き込みも結果通知もしない。
        aborted = true
      end
    end)
  end

  step()
end

return M
