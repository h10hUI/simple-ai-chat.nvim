local eq = require("helper").eq

-- chat_test が job.start を同期スタブに差し替えるため、未改変のモジュールを取り直す。
package.loaded["ai-chat.job"] = nil
local job = require("ai-chat.job")

-- jobstart / chansend / chanclose をスタブし、jobstart に渡された opts を返す。
-- 実プロセスは起動しない。テスト失敗時も必ず元へ戻す。
local function with_job_stub(fn)
  local orig_jobstart = vim.fn.jobstart
  local orig_chansend = vim.fn.chansend
  local orig_chanclose = vim.fn.chanclose
  local captured
  vim.fn.jobstart = function(_, opts)
    captured = opts
    return 1
  end
  vim.fn.chansend = function() return 1 end
  vim.fn.chanclose = function() return 1 end
  local ok, err = pcall(fn, function() return captured end)
  vim.fn.jobstart = orig_jobstart
  vim.fn.chansend = orig_chansend
  vim.fn.chanclose = orig_chanclose
  if not ok then error(err) end
end

local function start_job(callbacks)
  job.start({
    payload = {},
    deno_script = "unused",
    on_text = callbacks.on_text or function() end,
    on_done = callbacks.on_done or function() end,
    on_usage = callbacks.on_usage,
    on_error = callbacks.on_error or function() end,
  })
end

return {
  ["stderr: USAGE line split across two chunks is notified once"] = function()
    local usage, errors = {}, {}
    with_job_stub(function(get_opts)
      start_job({
        on_usage = function(json) table.insert(usage, json) end,
        on_error = function(msg) table.insert(errors, msg) end,
      })
      local opts = get_opts()
      opts.on_stderr(nil, { 'USAGE:{"input":1,' }, nil)
      opts.on_stderr(nil, { '"output":2}', "" }, nil)
      opts.on_exit(nil, 0, nil)
    end)
    eq(usage, { '{"input":1,"output":2}' })
    eq(errors, {})
  end,

  ["stderr: a normal error line split across chunks is a single on_error"] = function()
    local errors = {}
    with_job_stub(function(get_opts)
      start_job({ on_error = function(msg) table.insert(errors, msg) end })
      local opts = get_opts()
      opts.on_stderr(nil, { "boom par" }, nil)
      opts.on_stderr(nil, { "tial", "" }, nil)
      opts.on_exit(nil, 0, nil)
    end)
    eq(errors, { "boom partial" })
  end,

  ["stderr: complete lines in one chunk keep their existing grouping"] = function()
    local errors = {}
    with_job_stub(function(get_opts)
      start_job({ on_error = function(msg) table.insert(errors, msg) end })
      local opts = get_opts()
      opts.on_stderr(nil, { "first", "second", "" }, nil)
      opts.on_exit(nil, 0, nil)
    end)
    eq(errors, { "first\nsecond" })
  end,

  ["stderr: trailing line without a newline is flushed on exit"] = function()
    local errors = {}
    with_job_stub(function(get_opts)
      start_job({ on_error = function(msg) table.insert(errors, msg) end })
      local opts = get_opts()
      opts.on_stderr(nil, { "  tail without newline  " }, nil)
      eq(errors, {})
      opts.on_exit(nil, 0, nil)
    end)
    eq(errors, { "tail without newline" })
  end,
}
