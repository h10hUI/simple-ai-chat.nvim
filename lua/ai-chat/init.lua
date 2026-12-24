local M = {}

local default_opts = {
  model = "claude-sonnet-4-6",
  max_tokens = 8192,
  deno_script = nil,
  -- model 名が match にマッチしたら、その接続先を使う（どれにもマッチしなければ Anthropic）
  providers = {},
  -- /workflow で使う workflow 定義（名前 -> 定義）。ビルトインの default と <cwd>/.ai-chat/workflows.lua とマージされる
  workflows = {},
  window = {
    width = 0.4,
    input_height = 5,
    side = "left",
  },
  context = {
    -- @file: の glob 展開の上限（単一パスの @file: には適用しない）
    file_glob = {
      max_files = 20,
      max_bytes = 200000,
    },
  },
}

M.opts = vim.deepcopy(default_opts)

local function warn_invalid(name)
  vim.notify(name .. " is invalid; using the default", vim.log.levels.WARN, { title = "ai-chat" })
end

-- 不正な上限値は警告して既定値に戻す。送信時の比較エラーや、全ファイルの省略を防ぐ。
local function normalize_context(opts)
  local defaults = default_opts.context.file_glob
  if type(opts.context) ~= "table" then
    warn_invalid("context")
    opts.context = vim.deepcopy(default_opts.context)
  elseif type(opts.context.file_glob) ~= "table" then
    warn_invalid("context.file_glob")
    opts.context.file_glob = vim.deepcopy(defaults)
  end
  local limits = opts.context.file_glob
  for _, key in ipairs({ "max_files", "max_bytes" }) do
    local value = limits[key]
    if type(value) ~= "number" or not (value >= 1) then
      warn_invalid("context.file_glob." .. key)
      limits[key] = defaults[key]
    end
  end
end

function M.setup(user_opts)
  M.opts = vim.tbl_deep_extend("force", default_opts, user_opts or {})
  normalize_context(M.opts)
end

local function resolve_deno_script()
  if M.opts.deno_script then return M.opts.deno_script end
  local source = debug.getinfo(1, "S").source:sub(2)
  return (source:gsub("lua/ai%-chat/init%.lua$", "deno/main.ts"))
end

local function with_deno_script()
  local copy = vim.tbl_deep_extend("force", {}, M.opts)
  copy.deno_script = copy.deno_script or resolve_deno_script()
  return copy
end

function M.open()
  require("ai-chat.chat").open(with_deno_script())
end

function M.close()
  require("ai-chat.chat").close()
end

function M.toggle_focus()
  require("ai-chat.chat").toggle_focus(with_deno_script())
end

function M.send()
  require("ai-chat.chat").send(with_deno_script())
end

function M.open_with_sel(sel)
  require("ai-chat.chat").open_with_sel(with_deno_script(), sel)
end

function M.resume_workflow()
  require("ai-chat.chat").resume_workflow(with_deno_script())
end

function M.pin(token)
  require("ai-chat.chat").pin(token)
end

function M.apply_block_at_cursor() require("ai-chat.chat").apply_block_at_cursor() end
function M.apply_all_blocks()      require("ai-chat.chat").apply_all_blocks() end
function M.review_block_pairs_at_cursor() require("ai-chat.chat").review_block_pairs_at_cursor() end
function M.yank_block_at_cursor()  require("ai-chat.chat").yank_block_at_cursor() end
function M.next_block()            require("ai-chat.chat").jump_to_block(1) end
function M.prev_block()            require("ai-chat.chat").jump_to_block(-1) end

return M
