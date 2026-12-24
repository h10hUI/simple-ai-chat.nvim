local eq = require("helper").eq
local health = require("ai-chat.health")

local DEEPSEEK = { match = "^deepseek", base_url = "https://example.com", api_key_env = "DEEPSEEK_API_KEY" }

local function deps(overrides)
  local env = { ANTHROPIC_API_KEY = "secret-a", DEEPSEEK_API_KEY = "secret-d" }
  return vim.tbl_extend("force", {
    has = function() return true end,
    executable = function() return true end,
    deno_version = function() return true, "deno 2.1.4 (stable, release, x86_64)\nv8 13.0\n" end,
    env = function(name) return env[name] end,
  }, overrides or {})
end

local function env_of(values)
  return { env = function(name) return values[name] end }
end

local function collect(opts, overrides)
  return health.collect(vim.tbl_extend("force", { model = "claude-x", providers = {} }, opts or {}), deps(overrides))
end

-- msg に text を含む結果の level を返す。
local function level(results, text)
  for _, r in ipairs(results) do
    if r.msg:find(text, 1, true) then return r.level end
  end
  return nil
end

return {
  ["health: everything is ok and key values are never reported"] = function()
    local results = collect({ providers = { DEEPSEEK } })
    eq(#results, 4)
    for _, r in ipairs(results) do eq(r.level, "ok") end
    eq(vim.inspect(results):find("secret", 1, true), nil)
  end,

  ["health: old Neovim is an error"] = function()
    eq(level(collect({}, { has = function() return false end }), "Neovim"), "error")
  end,

  ["health: deno version boundaries"] = function()
    local function deno(out, ok)
      return level(collect({}, { deno_version = function() return ok ~= false, out end }), "eno")
    end
    eq(deno("deno 1.40.0 (release)"), "ok")
    eq(deno("deno 1.39.4 (release)"), "error")
    eq(deno("deno 2.0.0 (release)"), "ok")
    eq(deno("something else"), "warn")
    eq(deno("mise: not installed", false), "error")
    eq(level(collect({}, { executable = function() return false end }), "not found"), "error")
  end,

  ["health: the key of the default model is an error, others are warnings"] = function()
    local none = env_of({ ANTHROPIC_API_KEY = "" })
    local claude = collect({ providers = { DEEPSEEK } }, none)
    eq(level(claude, "ANTHROPIC_API_KEY"), "error")
    eq(level(claude, "DEEPSEEK_API_KEY"), "warn")
    local deepseek = collect({ model = "deepseek-flash", providers = { DEEPSEEK } }, none)
    eq(level(deepseek, "ANTHROPIC_API_KEY"), "warn")
    eq(level(deepseek, "DEEPSEEK_API_KEY"), "error")
  end,

  ["health: a key shared by several providers is reported once"] = function()
    local other = vim.tbl_extend("force", DEEPSEEK, { match = "^other" })
    eq(#collect({ providers = { DEEPSEEK, other } }), 4)
  end,

  ["health: invalid providers are errors and do not stop the check"] = function()
    local results = collect({ providers = { { match = "^x" }, vim.tbl_extend("force", DEEPSEEK, { match = "[" }), "x" } })
    eq(level(results, "providers[1]"), "error")
    eq(level(results, "providers[2].match"), "error")
    eq(level(results, "providers[3]"), "error")
    eq(level(results, "ANTHROPIC_API_KEY"), "ok")
    eq(level(collect({ providers = "x" }), "must be a list"), "error")
    -- ipairs で読み飛ばされる書き方。送信時は Anthropic に接続されるため、見逃さない。
    eq(level(collect({ providers = DEEPSEEK }), "must be a list"), "error")
    eq(level(collect({ providers = { deepseek = DEEPSEEK } }), "must be a list"), "error")
    eq(level(collect({ providers = { [2] = DEEPSEEK } }), "must be a list"), "error")
    eq(level(collect({ providers = { DEEPSEEK, nil, DEEPSEEK } }), "must be a list"), "error")
    eq(level(collect({ providers = {} }), "must be a list"), nil)
  end,

  ["health: check() reports through vim.health"] = function()
    local orig = vim.health
    local calls = {}
    local function record(name) return function() table.insert(calls, name) end end
    -- 0.9 の古い版と同じく report_* だけがある場合も動く。
    vim.health = {
      report_start = record("start"), report_ok = record("ok"),
      report_warn = record("warn"), report_error = record("error"),
    }
    local ok, err = pcall(health.check)
    vim.health = orig
    if not ok then error(err) end
    eq(calls[1], "start")
    assert(#calls >= 4, vim.inspect(calls))
  end,
}
