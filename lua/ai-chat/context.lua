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

local function context_cmd(command)
  local chunks = {}
  local function collect(_, data)
    if data then table.insert(chunks, table.concat(data, "\n")) end
  end
  local ok, job_id = pcall(vim.fn.jobstart, { "sh", "-c", command }, {
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = collect,
    on_stderr = collect,
  })
  if not ok or job_id <= 0 then
    return "[Error running command: " .. command .. "]"
  end

  local code = vim.fn.jobwait({ job_id }, CMD_TIMEOUT_MS)[1]
  local notes = {}
  if code == -1 then
    vim.fn.jobstop(job_id)
    table.insert(notes, "[timeout after " .. (CMD_TIMEOUT_MS / 1000) .. "s]")
  elseif code ~= 0 then
    table.insert(notes, "[exit code: " .. code .. "]")
  end

  local out = table.concat(chunks, "")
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

-- argv を実行して行単位の stdout を返す。タイムアウト時は部分結果を保持する。
-- limit = { max_lines, max_bytes } が指定されたら、収集が上限に達した時点で
-- truncated を立ててジョブを停止し、残余の部分行は捨てる（タイムアウトとは区別する）。
local function default_run(argv, timeout_ms, limit)
  local lines = {}
  local bytes = 0
  local partial = nil
  local truncated = false
  local job_id = nil

  -- 完成行と未完成行の保持を同じ上限条件で判定する。+1 は行末の改行分。
  local function over_limit(len)
    if not limit then return false end
    return #lines + 1 > limit.max_lines or bytes + len + 1 > limit.max_bytes
  end

  local function stop_collection()
    truncated = true
    partial = nil
    if job_id and job_id > 0 then pcall(vim.fn.jobstop, job_id) end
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

  local function on_data(_, data)
    if truncated or not data then return end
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

  local ok, id = pcall(vim.fn.jobstart, argv, {
    on_stdout = on_data,
    on_stderr = function() end,
  })
  if not ok or id <= 0 then
    return { failed = true, lines = {} }
  end
  job_id = id

  local code = vim.fn.jobwait({ job_id }, timeout_ms)[1]
  -- 上限停止で jobstop した場合も jobwait は -1 を返すため、実タイムアウトと区別する。
  local timed_out = code == -1 and not truncated
  if code == -1 then
    vim.fn.jobstop(job_id)
    pcall(vim.fn.jobwait, { job_id }, 200)
  end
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
  return deps.run(argv, remaining, limit)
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
local function walk_files(dir, deadline, now)
  local root = dir or "."
  local out = {}
  local timed_out = false

  local function walk(path)
    local names = vim.fn.readdir(path)
    table.sort(names)
    for _, name in ipairs(names) do
      if now() > deadline then
        timed_out = true
        return
      end
      if not excluded_path(name) then
        local child = path .. "/" .. name
        if vim.fn.isdirectory(child) == 1 then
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
      result = walk_files(dir, deadline, deps.now_ms)
    end
  else
    result = walk_files(dir, deadline, deps.now_ms)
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

-- context_opts は setup() の context（省略時は既定の上限を使う）。
function M.build_user_content(prompt, state, deps, context_opts)
  local tokens = extract_tokens(prompt)
  if #tokens == 0 then return prompt, {} end
  deps = deps or M.default_deps()

  local blocks = {}
  local display_blocks = {}
  for _, t in ipairs(tokens) do
    local body
    if t.kind == "buf" then
      body = context_buf(state)
    elseif t.kind == "bufs" then
      body = context_bufs(state)
    elseif t.kind == "sel" then
      body = context_sel(state)
    elseif t.kind == "diag" then
      body = context_diag(state)
    elseif t.kind == "file" then
      -- `[id].tsx` のように glob 文字を含む実在パスは単一ファイルとして読む。
      if has_glob_chars(t.arg) and not is_existing_file(t.arg) then
        body = context_file_glob(t.arg, context_opts and context_opts.file_glob)
      else
        body = context_file(t.arg)
      end
    elseif t.kind == "tree" then
      body = context_tree(t.arg, deps)
      table.insert(display_blocks, display_block(t.key, body))
    elseif t.kind == "grep" then
      body = context_grep(t.arg, deps)
      table.insert(display_blocks, display_block(t.key, body))
    elseif t.kind == "skill" then
      body = context_skill(t.arg)
    elseif t.kind == "cmd" then
      local display
      body, display = context_cmd(t.arg)
      table.insert(display_blocks, display)
    end
    if body then
      table.insert(blocks, "<context " .. t.key .. ">\n" .. body)
    end
  end

  if #blocks == 0 then return prompt, display_blocks end
  return table.concat(blocks, "\n\n") .. "\n\n" .. prompt, display_blocks
end

function M.extract_token_keys(prompt)
  local tokens = extract_tokens(prompt)
  local set = {}
  for _, t in ipairs(tokens) do set[t.key] = true end
  return set
end

return M
