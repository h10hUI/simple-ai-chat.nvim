local M = {}

-- プロジェクトの .claude/settings.json だけを対象にする（settings.local.json 等は読まない）。
M.PATH = ".claude/settings.json"
M.DEFAULT_TIMEOUT = 10

local TARGET_EVENTS = { "UserPromptSubmit", "Stop" }

-- Neovim 0.9 でも使えるよう、vim.islist / vim.tbl_islist には依存しない。
-- JSON デコード結果の空配列はメタテーブルなしの空テーブル、空オブジェクトは
-- vim.empty_dict()（メタテーブル付き）になる。
local function is_array(t)
  if type(t) ~= "table" then return false end
  if next(t) == nil then
    return getmetatable(t) == nil
  end
  local n = #t
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k > n or k ~= math.floor(k) then
      return false
    end
  end
  for i = 1, n do
    if t[i] == nil then return false end
  end
  return true
end

local function is_object(t)
  return type(t) == "table" and not is_array(t)
end

-- 公式のネスト形式だけを受け付け、対象 2 イベントの command フックを
-- 要素配列順 → hooks 配列順で返す。形式違反は nil。
function M.parse(content)
  if type(content) ~= "string" then return nil end
  local ok, doc = pcall(vim.json.decode, content)
  if not ok or not is_object(doc) then return nil end

  local events = { UserPromptSubmit = {}, Stop = {} }
  local hooks_table = doc.hooks
  if hooks_table == nil then
    return events
  end
  if not is_object(hooks_table) then return nil end

  for _, event_name in ipairs(TARGET_EVENTS) do
    local groups = hooks_table[event_name]
    if groups ~= nil then
      if not is_array(groups) then return nil end
      local commands = {}
      for _, group in ipairs(groups) do
        if not is_object(group) then return nil end
        local entries = group.hooks
        if not is_array(entries) then return nil end
        for _, entry in ipairs(entries) do
          if not is_object(entry) then return nil end
          if entry.type == "command" then
            if type(entry.command) ~= "string" then return nil end
            local timeout = M.DEFAULT_TIMEOUT
            if type(entry.timeout) == "number" then timeout = entry.timeout end
            table.insert(commands, { command = entry.command, timeout = timeout })
          end
        end
      end
      events[event_name] = commands
    end
  end
  return events
end

-- 出力ペインに出す設定状態の通知行。absent は通知なし。
function M.notice_lines(status)
  if status == "untrusted" then
    return { "[info] " .. M.PATH .. ": not trusted (run :trust in the file to enable)" }
  elseif status == "invalid" then
    return { "[ERROR] " .. M.PATH .. ": invalid hooks configuration" }
  end
  return {}
end

-- 同期実行の既定実装。stdin は書き込み後に閉じ、stdout だけを返す。
-- 戻り値: { ok = true, stdout = string } または { ok = false, reason = string }
function M.run_command(spec)
  local chunks = {}
  local got_stdout = false
  local ok_start, job_id = pcall(vim.fn.jobstart, { "sh", "-c", spec.command }, {
    cwd = spec.cwd,
    env = { CLAUDE_PROJECT_DIR = spec.cwd },
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data)
      got_stdout = true
      if data then table.insert(chunks, table.concat(data, "\n")) end
    end,
    on_stderr = function() end,
  })
  if not ok_start or type(job_id) ~= "number" or job_id <= 0 then
    return { ok = false, reason = "failed to start" }
  end

  -- stdin を読まずに先に終了するフックでは書き込みが失敗しうる。成否は終了コードと
  -- stdout で判断するため、書き込みエラーは致命にしない。
  pcall(vim.fn.chansend, job_id, spec.stdin)
  pcall(vim.fn.chanclose, job_id, "stdin")

  local ok_wait, wait_result = pcall(vim.fn.jobwait, { job_id }, spec.timeout_ms)
  local code = (ok_wait and type(wait_result) == "table") and wait_result[1] or -1
  if code == -1 then
    pcall(vim.fn.jobstop, job_id)
    return { ok = false, reason = "timeout" }
  elseif code ~= 0 then
    return { ok = false, reason = "exit code " .. tostring(code) }
  end
  -- バッファ済み stdout のコールバックは jobwait 復帰後に届くことがあるため待つ
  vim.wait(1000, function() return got_stdout end, 5)
  return { ok = true, stdout = table.concat(chunks, "") }
end

function M.default_deps()
  return {
    filereadable = vim.fn.filereadable,
    secure_read = vim.secure.read,
    run = M.run_command,
  }
end

-- <cwd>/.claude/settings.json を読む。既定スティッキーと同じく filereadable →
-- vim.secure.read の順で trust を確認する。
-- 返り値の status は absent / untrusted / invalid / valid。
function M.load(cwd, deps)
  deps = deps or M.default_deps()
  local path = cwd .. "/" .. M.PATH
  if deps.filereadable(path) ~= 1 then
    return { status = "absent", events = { UserPromptSubmit = {}, Stop = {} } }
  end
  local ok, content = pcall(deps.secure_read, path)
  if not ok or content == nil then
    return { status = "untrusted", events = { UserPromptSubmit = {}, Stop = {} } }
  end
  local events = M.parse(content)
  if not events then
    return { status = "invalid", events = { UserPromptSubmit = {}, Stop = {} } }
  end
  return { status = "valid", events = events }
end

local function to_timeout_ms(seconds)
  if type(seconds) ~= "number" or seconds ~= seconds or seconds <= 0 or seconds == math.huge then
    return M.DEFAULT_TIMEOUT * 1000
  end
  return math.max(1, math.floor(seconds * 1000))
end

-- コマンドの stdout をデコードする。空・空白のみは「何もしない」正常応答（nil, nil）、
-- 空でない不正な JSON は失敗。
local function decode_json_output(stdout)
  if type(stdout) ~= "string" then
    return nil, "invalid JSON output"
  end
  if stdout:match("^%s*$") then
    return nil, nil
  end
  local ok, decoded = pcall(vim.json.decode, stdout)
  if not ok then
    return nil, "invalid JSON output"
  end
  return decoded, nil
end

local function run_one(deps, spec)
  return deps.run(spec)
end

-- UserPromptSubmit のコマンドを宣言順にすべて実行する。
-- 1 件でも失敗があれば失敗を基準結果とし、追加コンテキストは返さない。
-- 失敗後も後続コマンドは実行する。
function M.run_prompt(commands, prompt, cwd, deps)
  deps = deps or M.default_deps()
  local stdin = vim.json.encode({ prompt = prompt })
  local contexts = {}
  local failure = nil

  for _, hook in ipairs(commands or {}) do
    local res = run_one(deps, {
      command = hook.command,
      cwd = cwd,
      stdin = stdin,
      timeout_ms = to_timeout_ms(hook.timeout),
    })
    if type(res) ~= "table" or not res.ok then
      if not failure then
        failure = (type(res) == "table" and res.reason) or "failed to start"
      end
    else
      local decoded, decode_err = decode_json_output(res.stdout)
      if decode_err then
        if not failure then failure = decode_err end
      elseif type(decoded) == "table" then
        local specific = decoded.hookSpecificOutput
        if type(specific) == "table" and type(specific.additionalContext) == "string"
          and specific.additionalContext ~= "" then
          table.insert(contexts, specific.additionalContext)
        end
      end
    end
  end

  if failure then
    return { status = "failure", reason = failure }
  end
  if #contexts == 0 then
    return { status = "ok" }
  end
  return { status = "ok", context = table.concat(contexts, "\n\n") }
end

-- 現在の会話履歴から Stop 用の一時 jsonl 生成に使う行を作る。
local function transcript_lines(messages)
  local lines = {}
  for _, msg in ipairs(messages or {}) do
    local content = type(msg.content) == "string" and msg.content or ""
    if msg.role == "user" then
      table.insert(lines, vim.json.encode({
        type = "user",
        message = { content = content },
      }))
    elseif msg.role == "assistant" then
      table.insert(lines, vim.json.encode({
        type = "assistant",
        message = { content = { { type = "text", text = content } } },
      }))
    end
  end
  return lines
end

-- Stop のコマンドを宣言順にすべて実行する。
-- 失敗は block として扱わない基準結果とし、失敗がなければ最初の block を採用する。
-- 一時 jsonl は成功・失敗・例外の全終了経路で削除する。
function M.run_stop(commands, messages, stop_hook_active, cwd, deps)
  deps = deps or M.default_deps()
  if not commands or #commands == 0 then
    return { status = "ok", decision = "allow" }
  end

  local transcript_path = vim.fn.tempname()
  local write_ok, written = pcall(vim.fn.writefile, transcript_lines(messages), transcript_path)
  if not write_ok or written ~= 0 then
    pcall(vim.fn.delete, transcript_path)
    return { status = "failure", reason = "failed to write transcript" }
  end

  local stdin = vim.json.encode({
    transcript_path = transcript_path,
    stop_hook_active = stop_hook_active and true or false,
  })
  local failure = nil
  local block_reason = nil
  local saw_block = false

  local ok_loop, loop_err = pcall(function()
    for _, hook in ipairs(commands) do
      local res = run_one(deps, {
        command = hook.command,
        cwd = cwd,
        stdin = stdin,
        timeout_ms = to_timeout_ms(hook.timeout),
      })
      if type(res) ~= "table" or not res.ok then
        if not failure then
          failure = (type(res) == "table" and res.reason) or "failed to start"
        end
      else
        local decoded, decode_err = decode_json_output(res.stdout)
        if decode_err then
          if not failure then failure = decode_err end
        elseif type(decoded) == "table" and decoded.decision == "block" then
          if not saw_block then
            saw_block = true
            block_reason = type(decoded.reason) == "string" and decoded.reason or ""
          end
        end
      end
    end
  end)

  pcall(vim.fn.delete, transcript_path)
  if not ok_loop then
    error(loop_err)
  end

  if failure then
    return { status = "failure", reason = failure }
  end
  if saw_block then
    return { status = "ok", decision = "block", reason = block_reason }
  end
  return { status = "ok", decision = "allow" }
end

return M
