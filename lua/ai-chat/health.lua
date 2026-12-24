-- :checkhealth ai-chat。環境の確認だけを行い、状態の変更や API への接続はしない。
local job = require("ai-chat.job")

local M = {}

local MIN_DENO = { 1, 40 }

function M.default_deps()
  return {
    has = function(feature) return vim.fn.has(feature) == 1 end,
    executable = function(name) return vim.fn.executable(name) == 1 end,
    deno_version = function()
      local out = vim.fn.system({ "deno", "--version" })
      return vim.v.shell_error == 0, out
    end,
    env = function(name) return vim.env[name] end,
  }
end

local function check_nvim(add, deps)
  if deps.has("nvim-0.9") then
    add("ok", "Neovim >= 0.9")
  else
    add("error", "Neovim >= 0.9 is required", "Upgrade Neovim")
  end
end

local function check_deno(add, deps)
  local install = "Install Deno >= 1.40 (https://deno.com/) and make sure it is on PATH"
  if not deps.executable("deno") then
    add("error", "deno is not found on PATH", install)
    return
  end
  local ok, out = deps.deno_version()
  if not ok then
    add("error", "`deno --version` failed: " .. vim.trim(out or ""), install)
    return
  end
  local major, minor, patch = (out or ""):match("deno (%d+)%.(%d+)%.(%d+)")
  if not major then
    add("warn", "Could not read the Deno version (>= 1.40 is required)")
    return
  end
  local version = table.concat({ major, minor, patch }, ".")
  major, minor = tonumber(major), tonumber(minor)
  if major > MIN_DENO[1] or (major == MIN_DENO[1] and minor >= MIN_DENO[2]) then
    add("ok", "Deno " .. version)
  else
    add("error", "Deno " .. version .. " is too old (>= 1.40 is required)", "Run `deno upgrade`")
  end
end

-- 送信時は ipairs で読むため、キー付きや途中に抜けのあるテーブルの項目は無視される。
-- vim.tbl_islist は途中の抜けを見逃すことがあるので使わない。
local function is_list(t)
  if type(t) ~= "table" then return false end
  local total = 0
  for _ in pairs(t) do total = total + 1 end
  local listed = 0
  for _ in ipairs(t) do listed = listed + 1 end
  return total == listed
end

-- 正しい providers の項目だけを返し、不正な項目は ERROR にする。
local function check_providers(add, providers, model)
  if not is_list(providers) then
    add("error", "`providers` must be a list of tables without gaps or named keys",
      "Write it as `providers = { { match = ... } }` (see :help ai-chat-providers)")
    return {}
  end
  local valid = {}
  for i, p in ipairs(providers) do
    local label = ("providers[%d]"):format(i)
    if type(p) ~= "table" or type(p.match) ~= "string" or type(p.base_url) ~= "string"
        or type(p.api_key_env) ~= "string" then
      add("error", label .. " needs `match`, `base_url` and `api_key_env` strings", "See :help ai-chat-providers")
    elseif not pcall(string.match, model, p.match) then
      add("error", label .. ".match is not a valid Lua pattern: " .. p.match, "See :help lua-patterns")
    else
      table.insert(valid, p)
    end
  end
  return valid
end

-- キーの値は結果に含めない。環境変数の名前だけを扱う。
local function check_keys(add, opts, providers, deps)
  local default = job.resolve_provider(providers, opts.model)
  local default_env = default and default.api_key_env or "ANTHROPIC_API_KEY"

  local names = { "ANTHROPIC_API_KEY" }
  for _, p in ipairs(providers) do
    if not vim.tbl_contains(names, p.api_key_env) then table.insert(names, p.api_key_env) end
  end

  for _, name in ipairs(names) do
    local value = deps.env(name)
    if value and value ~= "" then
      add("ok", name .. " is set")
    elseif name == default_env then
      add("error", ("%s is not set (used by the default model `%s`)"):format(name, opts.model),
        "Set it in the environment Neovim is started from")
    else
      add("warn", name .. " is not set (not used by the default model)",
        "Set it if you switch to a model that uses it")
    end
  end
end

-- 結果を { level, msg, advice } の一覧で返す。level は "ok" / "warn" / "error"。
function M.collect(opts, deps)
  local results = {}
  local function add(level, msg, advice)
    table.insert(results, { level = level, msg = msg, advice = advice })
  end
  check_nvim(add, deps)
  check_deno(add, deps)
  check_keys(add, opts, check_providers(add, opts.providers, opts.model), deps)
  return results
end

function M.check()
  -- 0.9 の古い版には report_* しか無い。
  local health = vim.health
  local report = {
    start = health.start or health.report_start,
    ok = health.ok or health.report_ok,
    warn = health.warn or health.report_warn,
    error = health.error or health.report_error,
  }
  report.start("simple-ai-chat.nvim")
  for _, r in ipairs(M.collect(require("ai-chat").opts, M.default_deps())) do
    if r.advice then
      report[r.level](r.msg, { r.advice })
    else
      report[r.level](r.msg)
    end
  end
end

return M
