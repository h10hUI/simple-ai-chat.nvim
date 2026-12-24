local M = {}

local skills = require("ai-chat.skills")

local SEVERITY_NAME = { "ERROR", "WARN", "INFO", "HINT" }

-- 探索系トークンの上限。Gherkin の値を正とする。
-- glob の上限は setup() の context.file_glob で変更できる。ここは未指定時の既定値。
local FILE_GLOB_MAX_FILES = 20
local FILE_GLOB_MAX_BYTES = 200000
local TREE_MAX_ENTRIES = 2000
local TREE_MAX_BYTES = 100000
local GREP_MAX_LINES = 500
local GREP_MAX_BYTES = 100000
-- @grep: の収集上限。出力上限に打ち切り判定用の 1 行と `./` 正規化分の余裕を足し、
-- 返却に使わない全一致行を無制限に保持しない。
local GREP_COLLECT_MAX_LINES = GREP_MAX_LINES + 1
local GREP_COLLECT_MAX_BYTES = GREP_MAX_BYTES + 4096
local SEARCH_TIMEOUT_MS = 10000
local WALK_SLICE_MS = 20
local MAX_PENDING_SCANS = 2

-- 相対パスを cwd 基準の絶対パスにする。
function M.absolute_path(path, cwd)
  if path:sub(1, 1) == "/" then return path end
  if vim.fn.has("win32") == 1 and (path:sub(1, 1) == "\\" or path:match("^%a:[/\\]")) then return path end
  return cwd .. "/" .. path
end

local function buf_path(buf)
  local path = vim.api.nvim_buf_get_name(buf)
  if path == "" then path = ("[No Name #%d]"):format(buf) end
  return path
end

local function buf_lang(buf)
  return vim.bo[buf].filetype or ""
end

local function get_buf_content(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  return table.concat(lines, "\n")
end

local function fence(lang, header, body)
  local info = lang or ""
  if header and header ~= "" then
    info = info .. ":" .. header
  end
  -- 本文中の最長バッククォート列より長いフェンスを使い、入れ子（md ファイル等）で壊れないようにする
  local longest = 0
  for run in body:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  local ticks = string.rep("`", math.max(3, longest + 1))
  return ticks .. info .. "\n" .. body .. "\n" .. ticks
end

local function file_lang(path)
  local detected
  local ok, ft = pcall(vim.filetype.match, { filename = path })
  if ok then detected = ft end
  return detected or ""
end

local function file_fence(path, body)
  return fence(file_lang(path), path, body)
end

local function origin_buf(state)
  if not (state.origin_win and vim.api.nvim_win_is_valid(state.origin_win)) then
    return nil
  end
  local buf = vim.api.nvim_win_get_buf(state.origin_win)
  if not vim.api.nvim_buf_is_valid(buf) then return nil end
  return buf
end

local function context_buf(state)
  local buf = origin_buf(state)
  if not buf then return nil end
  return fence(buf_lang(buf), buf_path(buf), get_buf_content(buf))
end

local function is_regular_buffer(buf)
  return vim.api.nvim_buf_is_valid(buf)
    and vim.bo[buf].buftype == ""
    and vim.bo[buf].filetype ~= "ai-chat"
    and vim.bo[buf].filetype ~= "ai-chat-input"
end

local function context_bufs(state)
  local blocks = {}
  local seen = {}

  local function add(buf)
    if buf and not seen[buf] and is_regular_buffer(buf) then
      seen[buf] = true
      table.insert(blocks, fence(buf_lang(buf), buf_path(buf), get_buf_content(buf)))
    end
  end

  add(origin_buf(state))

  for _, win in ipairs(vim.api.nvim_list_wins()) do
    add(vim.api.nvim_win_get_buf(win))
  end

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].buflisted then
      if vim.api.nvim_buf_is_loaded(buf) then
        add(buf)
      elseif not seen[buf] and is_regular_buffer(buf) then
        -- 未ロードの listed バッファ（セッション復元・:badd 等）はバッファ内容が空なのでディスクから読む
        local path = vim.api.nvim_buf_get_name(buf)
        if path ~= "" and vim.fn.filereadable(path) == 1 then
          seen[buf] = true
          local ft = vim.filetype.match({ filename = path }) or ""
          table.insert(blocks, fence(ft, path, table.concat(vim.fn.readfile(path), "\n")))
        end
      end
    end
  end

  if #blocks == 0 then return nil end
  return table.concat(blocks, "\n\n")
end

local function context_sel(state)
  if not state.sel then return nil end
  local header = state.sel.path or ""
  if state.sel.range then header = header .. ":" .. state.sel.range end
  return fence(state.sel.ft or "", header, state.sel.body or "")
end

-- スキルは名前で解決し、本文だけをフェンスする。未知・不正は送信を止めずエラーマーカーにする。
local function context_skill(name)
  local result = skills.resolve(name, vim.fn.getcwd())
  if result.skill then
    return fence("markdown", result.skill.path, result.skill.body)
  end
  if result.error == "invalid" then
    return "[Error: invalid skill: " .. name .. ": " .. (result.reason or "invalid SKILL.md") .. "]"
  end
  return "[Error: unknown skill: " .. name .. "]"
end

local function context_file(path)
  local expanded = vim.fn.expand(path)
  local ok, lines = pcall(vim.fn.readfile, expanded)
  if not ok or type(lines) ~= "table" then
    return "[Error reading file: " .. expanded .. "]"
  end
  return file_fence(expanded, table.concat(lines, "\n"))
end

-- glob 記号を含むときだけ glob 展開する。単一パスは従来の context_file を維持する。
local function has_glob_chars(path)
  return path:find("[*?%[%]{}]") ~= nil
end

-- `<glob>!<除外>!<除外>...` を分ける。`[!]` のような文字クラス内の `!` では分けない。
local function split_excludes(arg)
  local parts = {}
  local start, i = 1, 1
  while i <= #arg do
    local char = arg:sub(i, i)
    if char == "[" then
      -- `[` 直後の `]` / `!]` は文字クラスの中身なので、閉じ括弧は 2 文字先から探す。
      local close = arg:find("]", i + 2, true)
      if close and not arg:sub(i, close):find("/", 1, true) then i = close end
    elseif char == "!" then
      table.insert(parts, arg:sub(start, i - 1))
      start = i + 1
    end
    i = i + 1
  end
  table.insert(parts, arg:sub(start))
  local include = table.remove(parts, 1)
  return include, vim.tbl_filter(function(part) return part ~= "" end, parts)
end

-- 除外パターンの判定関数を返す。解釈できないパターンがあれば nil とそのパターンを返す。
local function build_excluder(excludes)
  local matchers = {}
  for _, exclude in ipairs(excludes) do
    local ok, regex = pcall(function()
      -- `\C`: ユーザーの ignorecase 設定に左右されないようにする。
      return vim.regex("\\C" .. vim.fn.glob2regpat(exclude))
    end)
    if not ok then return nil, exclude end
    table.insert(matchers, { regex = regex, full_path = exclude:find("/", 1, true) ~= nil })
  end
  return function(path)
    for _, m in ipairs(matchers) do
      if m.full_path then
        -- 先頭に `/` を足した形も試し、`*/dir/*` を相対パスの先頭の dir にも効かせる。
        if m.regex:match_str(path) or m.regex:match_str("/" .. path) then return true end
      elseif m.regex:match_str(vim.fn.fnamemodify(path, ":t")) then
        return true
      end
    end
    return false
  end
end

-- `{` の閉じ忘れなどで expand() がエラーになるパターンは、実在しないものとして扱う。
local function is_existing_file(path)
  local ok, expanded = pcall(vim.fn.expand, path)
  return ok and vim.fn.filereadable(expanded) == 1
end

local function context_file_glob(pattern, limits)
  limits = limits or {}
  local max_files = limits.max_files or FILE_GLOB_MAX_FILES
  local max_bytes = limits.max_bytes or FILE_GLOB_MAX_BYTES
  local include, excludes = split_excludes(pattern)
  local is_excluded, invalid = build_excluder(excludes)
  if not is_excluded then
    return "[Error: invalid exclude pattern: " .. invalid .. "]"
  end
  -- `~` と `$ENV` は vim.fn.glob が展開する。シェルは使わない。
  local matches = vim.fn.glob(include, false, true)
  local files = {}
  for _, path in ipairs(matches) do
    if vim.fn.isdirectory(path) == 0 and not is_excluded(path) then
      table.insert(files, path)
    end
  end
  table.sort(files)

  if #files == 0 then
    return "[Error: no files match: " .. pattern .. "]"
  end

  local blocks = {}
  local total = 0
  local included = 0
  local omitted = 0
  for _, path in ipairs(files) do
    local ok, lines = pcall(vim.fn.readfile, path)
    local body
    if not ok or type(lines) ~= "table" then
      body = "[Error reading file: " .. path .. "]"
    else
      body = table.concat(lines, "\n")
    end
    local size = #body
    if included + 1 <= max_files and total + size <= max_bytes then
      table.insert(blocks, file_fence(path, body))
      total = total + size
      included = included + 1
    else
      omitted = #files - included
      break
    end
  end

  local out = table.concat(blocks, "\n\n")
  if omitted > 0 then
    local marker = "[truncated: " .. omitted .. " file(s) omitted]"
    if out == "" then
      out = marker
    else
      out = out .. "\n\n" .. marker
    end
  end
  return out
end

local CMD_TIMEOUT_MS = 10000
local CMD_MAX_BYTES = 100000

local function close_timer(timer)
  if not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

-- argv を非同期で実行し、プロセスが終了したら on_finish(code, timed_out) を 1 回だけ呼ぶ。
-- stop() は出力を捨てて停止させ、終了を待ってから on_finish(-1, false) を呼ぶ。
-- cancel() は on_finish を呼ばずに停止させる。起動できなければ nil を返す。
local function run_process(argv, opts)
  local stopped, timed_out, cancelled = false, false, false
  local job_id, timer

  local function forward(callback)
    return function(_, data)
      if not stopped and data then callback(data) end
    end
  end

  local ok, id = pcall(vim.fn.jobstart, argv, {
    cwd = opts.cwd,
    on_stdout = forward(opts.on_stdout),
    on_stderr = forward(opts.on_stderr or function() end),
    on_exit = function(_, code)
      close_timer(timer)
      if not cancelled then opts.on_finish(stopped and -1 or code, timed_out) end
    end,
  })
  if not ok or id <= 0 then return nil end
  job_id = id

  local function stop()
    if stopped then return end
    stopped = true
    pcall(vim.fn.jobstop, job_id)
  end
  timer = vim.defer_fn(function()
    if stopped then return end
    timed_out = true
    stop()
  end, opts.timeout_ms)
  return {
    stop = stop,
    cancel = function()
      cancelled = true
      stop()
    end,
  }
end

-- 以下の await_* はコルーチン内で呼ぶ。中断関数を yield し、完了時に resume で再開される。
-- （run_async が resume を渡し、キャンセル時に中断関数を呼ぶ）
local function run_async(fn, on_done)
  local co = coroutine.create(fn)
  local cancelled = false
  local abort = nil

  local function resume(...)
    if cancelled then return end
    abort = nil
    local ok, value, extra = coroutine.resume(co, ...)
    if not ok then
      on_done(false, value)
    elseif coroutine.status(co) == "dead" then
      on_done(true, value, extra)
    else
      abort = value(resume)
    end
  end
  resume()

  return function()
    if cancelled then return end
    cancelled = true
    if abort then abort() end
  end
end

-- Lua だけの長い処理の途中で、イベントループに処理を譲る。
local function await_tick()
  coroutine.yield(function(resume)
    local timer = vim.defer_fn(resume, 1)
    return function() close_timer(timer) end
  end)
end

-- ディレクトリの内容を別スレッドで読み、{ name, kind } をファイル名順に返す。読めなければ空。
-- 応答しないマウントなどで timeout_ms を過ぎたら、待つのをやめて nil を返す。
-- 実行中の読み取りは取り消せないため、応答しないマウントで繰り返しても、共有のワーカー
-- スレッドを使い切らないよう、返ってこない読み取りが MAX_PENDING_SCANS 件あれば始めない。
local pending_scans = 0
local function await_scandir(path, timeout_ms)
  if pending_scans >= MAX_PENDING_SCANS then return nil end
  local uv = vim.uv or vim.loop
  local handle, timed_out = coroutine.yield(function(resume)
    local req, timer
    local settled = false
    local function settle(...)
      if settled then return end
      settled = true
      close_timer(timer)
      if req then req:cancel() end
      if select("#", ...) > 0 then resume(...) end
    end
    timer = vim.defer_fn(function() settle(nil, true) end, math.max(0, math.floor(timeout_ms)))
    pending_scans = pending_scans + 1
    local deliver = vim.schedule_wrap(function(result) settle(result, false) end)
    req = uv.fs_scandir(path, function(_, result)
      pending_scans = pending_scans - 1
      deliver(result)
    end)
    return function() settle() end
  end)
  if timed_out then return nil end
  local entries = {}
  while handle do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then break end
    table.insert(entries, { name = name, kind = kind })
  end
  table.sort(entries, function(a, b) return a.name < b.name end)
  return entries
end

-- 先頭 max バイトまでを保持する収集器。超えたかどうかを呼び出し側が判定できるよう 1 バイト余分に持つ。
local function byte_collector(max)
  local chunks, size = {}, 0
  return {
    push = function(data)
      if size > max then return end
      local text = table.concat(data, "\n"):sub(1, max + 1 - size)
      size = size + #text
      table.insert(chunks, text)
    end,
    text = function() return table.concat(chunks) end,
  }
end

local function context_cmd(command, cwd)
  local stdout = byte_collector(CMD_MAX_BYTES)
  local stderr = byte_collector(CMD_MAX_BYTES)
  local on_finish
  local process = run_process({ "sh", "-c", command }, {
    cwd = cwd,
    timeout_ms = CMD_TIMEOUT_MS,
    on_stdout = stdout.push,
    on_stderr = stderr.push,
    on_finish = function(...) on_finish(...) end,
  })
  if not process then
    return "[Error running command: " .. command .. "]"
  end

  local code, timed_out = coroutine.yield(function(resume)
    on_finish = resume
    return process.cancel
  end)
  local notes = {}
  if timed_out then
    table.insert(notes, "[timeout after " .. (CMD_TIMEOUT_MS / 1000) .. "s]")
  elseif code ~= 0 then
    table.insert(notes, "[exit code: " .. code .. "]")
  end

  local out = stdout.text() .. stderr.text()
  if #out > CMD_MAX_BYTES then
    out = out:sub(1, CMD_MAX_BYTES)
    table.insert(notes, 1, "[truncated]")
  end
  out = out:gsub("\n+$", "")
  if #notes > 0 then out = out .. "\n" .. table.concat(notes, "\n") end
  return fence("sh", command, out), "─── $ " .. command .. "\n" .. out .. "\n───"
end

local function format_native_diags(diags)
  local lines = {}
  for _, d in ipairs(diags) do
    table.insert(lines, string.format(
      "[%s] L%d:%d %s",
      SEVERITY_NAME[d.severity] or "?",
      (d.lnum or 0) + 1,
      (d.col or 0) + 1,
      d.message or ""
    ))
  end
  return lines
end

local function get_coc_diags(buf)
  if vim.fn.exists("*CocAction") == 0 then return nil end
  local ok, list = pcall(vim.fn.CocAction, "diagnosticList")
  if not ok or type(list) ~= "table" or #list == 0 then return nil end
  local target = vim.api.nvim_buf_get_name(buf)
  local target_real = vim.fn.resolve(target)
  local filtered = {}
  for _, d in ipairs(list) do
    local p = d.file or ""
    if p == target or vim.fn.resolve(p) == target_real then
      table.insert(filtered, d)
    end
  end
  return filtered
end

local function format_coc_diags(diags)
  local lines = {}
  for _, d in ipairs(diags) do
    table.insert(lines, string.format(
      "[%s] L%d:%d %s",
      d.severity or "?",
      d.lnum or 0,
      d.col or 0,
      d.message or ""
    ))
  end
  return lines
end

local function context_diag(state)
  local buf = origin_buf(state)
  if not buf then return nil end

  local native = vim.diagnostic.get(buf)
  if #native > 0 then
    return fence("diagnostics", buf_path(buf), table.concat(format_native_diags(native), "\n"))
  end

  local coc = get_coc_diags(buf)
  if coc and #coc > 0 then
    return fence("diagnostics", buf_path(buf), table.concat(format_coc_diags(coc), "\n"))
  end

  return fence("diagnostics", buf_path(buf), "(no diagnostics)")
end

local function now_ms()
  return (vim.uv or vim.loop).hrtime() / 1e6
end

-- argv を実行して行単位の stdout を返す。完了まで待つため、コルーチン内で呼ぶ。タイムアウト時は部分結果を保持する。
-- limit = { max_lines, max_bytes } が指定されたら、収集が上限に達した時点で
-- truncated を立ててジョブを停止し、残余の部分行は捨てる（タイムアウトとは区別する）。
local function default_run(argv, timeout_ms, limit, cwd)
  local lines = {}
  local bytes = 0
  local partial = nil
  local truncated = false
  local process = nil
  local on_finish

  -- 完成行と未完成行の保持を同じ上限条件で判定する。+1 は行末の改行分。
  local function over_limit(len)
    if not limit then return false end
    return #lines + 1 > limit.max_lines or bytes + len + 1 > limit.max_bytes
  end

  local function stop_collection()
    truncated = true
    partial = nil
    process.stop()
  end

  local function push_line(line)
    if truncated then return end
    if over_limit(#line) then
      stop_collection()
      return
    end
    table.insert(lines, line)
    bytes = bytes + #line + 1
  end

  local function retain_partial(value)
    if truncated then return end
    if over_limit(#value) then
      stop_collection()
      return
    end
    partial = value
  end

  local function on_data(data)
    if truncated then return end
    -- data[1] は直前チャンクの未完行の続き。data[#data] が空でなければ未完行。
    local first = data[1] or ""
    if partial ~= nil then
      -- 上限を超える連結を行う前に打ち切り、巨大な一時文字列を作らない。
      if over_limit(#partial + #first) then
        stop_collection()
        return
      end
      first = partial .. first
      partial = nil
    end
    if #data == 1 then
      retain_partial(first)
      return
    end
    push_line(first)
    if truncated then return end
    for i = 2, #data - 1 do
      push_line(data[i])
      if truncated then return end
    end
    local last = data[#data]
    if last == "" then
      partial = nil
    else
      retain_partial(last)
    end
  end

  process = run_process(argv, {
    cwd = cwd,
    timeout_ms = timeout_ms,
    on_stdout = on_data,
    on_finish = function(...) on_finish(...) end,
  })
  if not process then
    return { failed = true, lines = {} }
  end

  local code, timed_out = coroutine.yield(function(resume)
    on_finish = resume
    return process.cancel
  end)
  if not truncated and partial ~= nil and partial ~= "" then
    table.insert(lines, partial)
  end
  return { code = code, lines = lines, timed_out = timed_out, truncated = truncated, failed = false }
end

function M.default_deps()
  return {
    run = default_run,
    now_ms = now_ms,
  }
end

local function remaining_ms(deps, deadline)
  return math.floor(deadline - deps.now_ms())
end

local function run_with_deadline(deps, argv, deadline, limit)
  local remaining = remaining_ms(deps, deadline)
  if remaining <= 0 then
    return { timed_out = true, lines = {}, failed = false }
  end
  return deps.run(argv, remaining, limit, deps.cwd)
end

-- git 管理下かどうか。検出に失敗したら false、検出がタイムアウトしたら timeout を返す。
local function detect_git(deps, deadline)
  local result = run_with_deadline(deps, { "git", "rev-parse", "--is-inside-work-tree" }, deadline)
  if result.timed_out then return false, true end
  if result.failed or result.code ~= 0 then return false, false end
  return (result.lines[1] or "") == "true", false
end

local function excluded_path(path)
  for comp in path:gmatch("[^/]+") do
    if comp == ".git" or comp == "node_modules" then return true end
  end
  return false
end

-- Lua のディレクトリ走査フォールバック。`.git` と `node_modules` を除外し、
-- ディレクトリ・エントリ単位で期限を確認して、超過したら部分結果を返す。
-- WALK_SLICE_MS ごとにイベントループへ処理を譲る。読めないディレクトリは飛ばす。
local function walk_files(dir, deadline, deps)
  local root = dir or "."
  local out = {}
  local timed_out = false
  local slice_start = nil

  local function absolute(path) return M.absolute_path(path, deps.cwd) end

  local function walk(path)
    local entries = await_scandir(absolute(path), deadline - deps.now_ms())
    if not entries then
      timed_out = true
      return
    end
    for _, entry in ipairs(entries) do
      local name = entry.name
      local now = deps.now_ms()
      if now > deadline then
        timed_out = true
        return
      end
      slice_start = slice_start or now
      if now - slice_start > WALK_SLICE_MS then
        await_tick()
        slice_start = nil
      end
      if not excluded_path(name) then
        local child = path .. "/" .. name
        local is_dir = entry.kind == "directory"
        -- シンボリックリンクと、種類を返さないファイルシステムは個別に調べる。
        if entry.kind == "link" or entry.kind == "unknown" or not entry.kind then
          is_dir = vim.fn.isdirectory(absolute(child)) == 1
        end
        if is_dir then
          walk(child)
          if timed_out then return end
        else
          table.insert(out, (child:gsub("^%./", "")))
        end
      end
    end
  end

  walk(root)
  return { lines = out, timed_out = timed_out }
end

local function normalize_paths(lines)
  local seen = {}
  local out = {}
  for _, line in ipairs(lines or {}) do
    local norm = line:gsub("^%./", "")
    if norm ~= "" and not seen[norm] then
      seen[norm] = true
      table.insert(out, norm)
    end
  end
  table.sort(out)
  return out
end

local function append_marker(body, marker)
  if body == "" then return marker end
  return body .. "\n" .. marker
end

local function format_tree(result)
  local paths = normalize_paths(result.lines)
  local out = {}
  local total = 0
  for _, path in ipairs(paths) do
    local size = #path + 1
    if #out < TREE_MAX_ENTRIES and total + size <= TREE_MAX_BYTES then
      table.insert(out, path)
      total = total + size
    else
      break
    end
  end

  local omitted = #paths - #out
  local body = table.concat(out, "\n")
  if omitted > 0 then
    body = append_marker(body, "[truncated: " .. omitted .. " entries omitted]")
  end
  if result.timed_out then
    body = append_marker(body, "[timeout after 10s]")
  end
  if body == "" and not result.timed_out then
    body = "(no files)"
  end
  return body
end

local function context_tree(dir, deps)
  local deadline = deps.now_ms() + SEARCH_TIMEOUT_MS
  local is_git, detect_timeout = detect_git(deps, deadline)
  if detect_timeout then
    return format_tree({ lines = {}, timed_out = true })
  end

  local result
  if is_git then
    local target = dir or "."
    result = run_with_deadline(
      deps, { "git", "-c", "core.quotePath=false", "ls-files", "-co", "--exclude-standard", "--", target },
      deadline)
    if not result.timed_out and (result.failed or result.code ~= 0) then
      result = walk_files(dir, deadline, deps)
    end
  else
    result = walk_files(dir, deadline, deps)
  end
  -- Lua 走査の最終エントリ後の超過も、終了時点で判定してマーカーを付ける。
  if not result.timed_out and deps.now_ms() > deadline then
    result.timed_out = true
  end
  return format_tree(result)
end

local function format_grep(pattern, result)
  if result.error then
    return "[Error running search: " .. pattern .. "]"
  end

  local out = {}
  local total = 0
  local omitted = false
  for _, line in ipairs(result.lines or {}) do
    local norm = line:gsub("^%./", "")
    local size = #norm + 1
    if #out < GREP_MAX_LINES and total + size <= GREP_MAX_BYTES then
      table.insert(out, norm)
      total = total + size
    else
      omitted = true
      break
    end
  end

  local body = table.concat(out, "\n")
  if omitted or result.truncated then
    body = append_marker(body, "[truncated: output limit reached]")
  end
  if result.timed_out then
    body = append_marker(body, "[timeout after 10s]")
  end
  if body == "" and not result.timed_out then
    body = "(no matches)"
  end
  return body
end

local function context_grep(pattern, deps)
  local deadline = deps.now_ms() + SEARCH_TIMEOUT_MS
  local is_git, detect_timeout = detect_git(deps, deadline)
  if detect_timeout then
    return format_grep(pattern, { lines = {}, timed_out = true })
  end

  local limit = { max_lines = GREP_COLLECT_MAX_LINES, max_bytes = GREP_COLLECT_MAX_BYTES }
  if is_git then
    local result = run_with_deadline(
      deps, { "git", "-c", "core.quotePath=false", "grep", "-n", "--no-color", "-E", "-e", pattern, "--", "." },
      deadline, limit)
    if result.truncated then
      return format_grep(pattern, result)
    end
    if result.timed_out then
      return format_grep(pattern, result)
    end
    if not result.failed then
      if result.code == 0 then return format_grep(pattern, result) end
      if result.code == 1 then return format_grep(pattern, { lines = {} }) end
    end
  end

  local result = run_with_deadline(
    deps, { "grep", "-rnE", "-I", "--exclude-dir=.git", "--exclude-dir=node_modules", "-e", pattern, "." },
    deadline, limit)
  if result.truncated then
    return format_grep(pattern, result)
  end
  if result.timed_out then
    return format_grep(pattern, result)
  end
  if result.failed then
    return format_grep(pattern, { error = true })
  end
  if result.code == 0 then return format_grep(pattern, result) end
  if result.code == 1 then return format_grep(pattern, { lines = {} }) end
  return format_grep(pattern, { error = true })
end

local function extract_tokens(prompt)
  local seen = {}
  local order = {}

  local function add(token)
    if not seen[token.key] then
      seen[token.key] = true
      table.insert(order, token)
    end
  end

  for command in prompt:gmatch("@cmd:`([^`]+)`") do
    add({ kind = "cmd", arg = command, key = "@cmd:`" .. command .. "`" })
  end
  for word in prompt:gmatch("@cmd:([^%s`]%S*)") do
    add({ kind = "cmd", arg = word, key = "@cmd:" .. word })
  end
  for path in prompt:gmatch("@file:(%S+)") do
    add({ kind = "file", arg = path, key = "@file:" .. path })
  end
  -- @tree:<dir> と単独 @tree を 1 回の走査で初出順に扱う。
  for pos in prompt:gmatch("()@tree") do
    local after = prompt:sub(pos + 5)
    if after:sub(1, 1) == ":" then
      local dir = after:sub(2):match("^([^%s]+)")
      if dir and dir ~= "" then
        add({ kind = "tree", arg = dir, key = "@tree:" .. dir })
      else
        add({ kind = "tree", arg = nil, key = "@tree" })
      end
    elseif not after:sub(1, 1):match("[%w_./:-]") then
      add({ kind = "tree", arg = nil, key = "@tree" })
    end
  end
  for pattern in prompt:gmatch("@grep:([^%s]+)") do
    add({ kind = "grep", arg = pattern, key = "@grep:" .. pattern })
  end
  for name in prompt:gmatch("@skill:(%S+)") do
    name = name:gsub("[,.;:!?)%]、。）]+$", "")
    if name ~= "" then
      add({ kind = "skill", arg = name, key = "@skill:" .. name })
    end
  end
  for token in prompt:gmatch("@(%w+)") do
    if token == "bufs" or token == "buf" or token == "sel" or token == "diag" then
      add({ kind = token, key = "@" .. token })
    end
  end
  return order
end

local function display_block(key, body)
  return "─── " .. key .. "\n" .. body .. "\n───"
end

-- 外部コマンドを使わず、その場で終わる展開。
local function expand_sync(t, state, context_opts)
  if t.kind == "buf" then return context_buf(state) end
  if t.kind == "bufs" then return context_bufs(state) end
  if t.kind == "sel" then return context_sel(state) end
  if t.kind == "diag" then return context_diag(state) end
  if t.kind == "skill" then return context_skill(t.arg) end
  -- `[id].tsx` のように glob 文字を含む実在パスは単一ファイルとして読む。
  if has_glob_chars(t.arg) and not is_existing_file(t.arg) then
    return context_file_glob(t.arg, context_opts and context_opts.file_glob)
  end
  return context_file(t.arg)
end

-- 外部コマンドやディレクトリ走査を伴う展開。本文と、出力ペインに出すブロックを返す。
local ASYNC_EXPANDERS = {
  cmd = function(t, deps) return context_cmd(t.arg, deps.cwd) end,
  tree = function(t, deps)
    local body = context_tree(t.arg, deps)
    return body, display_block(t.key, body)
  end,
  grep = function(t, deps)
    local body = context_grep(t.arg, deps)
    return body, display_block(t.key, body)
  end,
}

local function expand_error(t, err)
  return "[Error expanding " .. t.key .. ": " .. tostring(err) .. "]"
end

-- プロンプト中の @ トークンを展開し、on_done(content, display_blocks) を 1 回だけ呼ぶ。
-- @cmd / @tree / @grep: が無ければ、この呼び出しの中で on_done まで済ませる。
-- 戻り値の cancel() を呼ぶと実行中のジョブを止め、on_done を呼ばない。
-- context_opts は setup() の context（省略時は既定の上限を使う）。
function M.build_user_content(prompt, state, deps, context_opts, on_done)
  local tokens = extract_tokens(prompt)
  -- 途中で cwd が変わっても（autochdir など）、開始時の cwd で最後まで実行する。
  local async_deps = setmetatable({ cwd = vim.fn.getcwd() }, { __index = deps or M.default_deps() })

  -- 待っている間に編集されても送信時点の内容を使えるよう、先に展開しておく。
  local bodies, displays = {}, {}
  for i, t in ipairs(tokens) do
    if not ASYNC_EXPANDERS[t.kind] then
      local ok, body = pcall(expand_sync, t, state, context_opts)
      bodies[i] = ok and body or not ok and expand_error(t, body) or nil
    end
  end

  local function finish()
    local blocks, display_blocks = {}, {}
    for i, t in ipairs(tokens) do
      if bodies[i] then
        table.insert(blocks, "<context " .. t.key .. ">\n" .. bodies[i])
      end
      if displays[i] then table.insert(display_blocks, displays[i]) end
    end
    table.insert(blocks, prompt)
    on_done(table.concat(blocks, "\n\n"), display_blocks)
  end

  local cancelled = false
  local cancel_current = nil

  -- 従来の実行順を保ち、副作用のあるコマンド同士が競合しないよう 1 つずつ実行する。
  local function run_from(index)
    for i = index, #tokens do
      local t = tokens[i]
      local expander = ASYNC_EXPANDERS[t.kind]
      if expander then
        local returned = false
        local completed = false
        local cancel = run_async(function() return expander(t, async_deps) end, function(ok, body, display)
          completed = true
          if ok then
            bodies[i], displays[i] = body, display
          else
            bodies[i] = expand_error(t, body)
          end
          -- 同期的に終わったときは、外側のループがそのまま次へ進む。
          if returned and not cancelled then run_from(i + 1) end
        end)
        returned = true
        if not completed then
          cancel_current = cancel
          return
        end
      end
    end
    cancel_current = nil
    finish()
  end
  run_from(1)

  return {
    cancel = function()
      cancelled = true
      if cancel_current then cancel_current() end
    end,
  }
end

function M.extract_token_keys(prompt)
  local tokens = extract_tokens(prompt)
  local set = {}
  for _, t in ipairs(tokens) do set[t.key] = true end
  return set
end

return M
