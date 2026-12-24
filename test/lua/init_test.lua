local eq = require("helper").eq
local chat = require("ai-chat")

-- setup() を実行し、反映後の opts と警告を返す。M.opts と vim.notify は元に戻す。
local function run_setup(user_opts)
  local orig_opts, orig_notify = chat.opts, vim.notify
  local warnings = {}
  vim.notify = function(msg) table.insert(warnings, msg) end
  local ok, err = pcall(chat.setup, user_opts)
  local opts = chat.opts
  chat.opts, vim.notify = orig_opts, orig_notify
  if not ok then error(err) end
  return opts, warnings
end

local DEFAULT_LIMITS = { max_files = 20, max_bytes = 200000 }

return {
  ["default max_tokens is 8192"] = function()
    eq(chat.opts.max_tokens, 8192)
  end,

  ["setup: file_glob limits keep defaults when omitted"] = function()
    local opts, warnings = run_setup({})
    eq(opts.context.file_glob, DEFAULT_LIMITS)
    eq(warnings, {})
  end,

  ["setup: file_glob limits can be overridden individually"] = function()
    local opts, warnings = run_setup({ context = { file_glob = { max_files = 50 } } })
    eq(opts.context.file_glob, { max_files = 50, max_bytes = 200000 })
    eq(warnings, {})
  end,

  ["setup: invalid file_glob limits warn and fall back"] = function()
    local opts, warnings = run_setup({ context = { file_glob = { max_files = -1, max_bytes = "1MB" } } })
    eq(opts.context.file_glob, DEFAULT_LIMITS)
    eq(#warnings, 2)
  end,

  ["setup: non-table context values warn and fall back"] = function()
    for _, value in ipairs({ { context = 1 }, { context = { file_glob = 1 } } }) do
      local opts, warnings = run_setup(value)
      eq(opts.context.file_glob, DEFAULT_LIMITS)
      eq(#warnings, 1)
    end
    -- 既定値のテーブル自体は書き換えられていない
    eq((run_setup({})).context.file_glob, DEFAULT_LIMITS)
  end,
}
