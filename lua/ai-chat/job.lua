local M = {}

-- モデル名に最初にマッチした providers の項目を返す。無ければ nil（Anthropic を使う）。
function M.resolve_provider(providers, model)
  for _, p in ipairs(providers or {}) do
    if model:match(p.match) then return p end
  end
  return nil
end

local DONE_MARKER = "\n[DONE]\n"

-- s の末尾が prefix の先頭部分（proper prefix）に一致する最長長を返す。
-- 終端マーカーがチャンク境界で分割されても、その断片だけを次チャンクへ持ち越すために使う。
local function longest_prefix_suffix(s, prefix)
  local max = math.min(#prefix - 1, #s)
  for k = max, 1, -1 do
    if s:sub(-k) == prefix:sub(1, k) then return k end
  end
  return 0
end

local function find_last_newline(s)
  local last
  local i = 1
  while true do
    local pos = s:find("\n", i, true)
    if not pos then break end
    last = pos
    i = pos + 1
  end
  return last
end

function M.start(opts)
  local stdout_buf = ""
  local stderr_buf = ""
  local done_emitted = false

  -- 完結した行だけを解釈する。改行を持たない末尾は次のチャンクへ持ち越す。
  local function handle_stderr_lines(text)
    local errors = {}
    for line in text:gmatch("([^\n]+)\n") do
      local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
      if #trimmed > 0 then
        local usage_json = trimmed:match("^USAGE:(.+)$")
        if usage_json then
          if opts.on_usage then opts.on_usage(usage_json) end
        else
          table.insert(errors, trimmed)
        end
      end
    end
    if #errors > 0 then opts.on_error(table.concat(errors, "\n")) end
  end

  local host = "api.anthropic.com"
  local env = nil
  if opts.provider then
    local key = vim.env[opts.provider.api_key_env]
    if not key or key == "" then
      opts.on_error(opts.provider.api_key_env .. " is not set")
      return -1
    end
    host = opts.provider.base_url:match("^https?://([^/]+)")
    env = {
      ANTHROPIC_BASE_URL = opts.provider.base_url,
      ANTHROPIC_API_KEY = key,
    }
  end

  local job_id = vim.fn.jobstart({
    "deno",
    "run",
    "--allow-net=" .. host,
    "--allow-env",
    opts.deno_script,
  }, {
    env = env, -- 現在の環境変数にマージされる
    on_stdout = function(_, data, _)
      -- 終端マーカー検出後の stdout は出力へ渡さず、完了通知も繰り返さない。
      if done_emitted then return end
      if not data or #data == 0 then return end
      stdout_buf = stdout_buf .. table.concat(data, "\n")
      local done_idx = stdout_buf:find(DONE_MARKER, 1, true)
      if done_idx then
        local before = stdout_buf:sub(1, done_idx - 1)
        if #before > 0 then opts.on_text(before) end
        stdout_buf = ""
        done_emitted = true
        opts.on_done()
        return
      end
      -- マーカー途中の断片だけを次チャンクへ持ち越し、それ以外は改行を待たずに送出する。
      local hold = longest_prefix_suffix(stdout_buf, DONE_MARKER)
      local emit = stdout_buf:sub(1, #stdout_buf - hold)
      if #emit > 0 then opts.on_text(emit) end
      stdout_buf = stdout_buf:sub(#stdout_buf - hold + 1)
    end,
    on_stderr = function(_, data, _)
      if not data then return end
      stderr_buf = stderr_buf .. table.concat(data, "\n")
      local last_nl = find_last_newline(stderr_buf)
      if last_nl then
        handle_stderr_lines(stderr_buf:sub(1, last_nl))
        stderr_buf = stderr_buf:sub(last_nl + 1)
      end
    end,
    on_exit = function(_, code, _)
      if #stderr_buf > 0 then
        handle_stderr_lines(stderr_buf .. "\n")
        stderr_buf = ""
      end
      -- 終端マーカーが来ないまま終了したら、マーカー断片として保留していた末尾を吐き出す。
      if not done_emitted and #stdout_buf > 0 then
        opts.on_text(stdout_buf)
        stdout_buf = ""
      end
      if code ~= 0 and not done_emitted then
        opts.on_error("deno exited with code " .. code)
      end
      if opts.on_exit then opts.on_exit(code) end
    end,
  })

  if job_id <= 0 then
    opts.on_error("failed to start deno (jobstart returned " .. job_id .. ")")
    return job_id
  end

  vim.fn.chansend(job_id, vim.json.encode(opts.payload))
  vim.fn.chanclose(job_id, "stdin")
  return job_id
end

function M.stop(job_id)
  if job_id and job_id > 0 then
    vim.fn.jobstop(job_id)
  end
end

return M
