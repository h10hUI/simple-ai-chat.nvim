local eq = require("helper").eq
local stickies = require("ai-chat.stickies")

local function lines(text)
  return vim.split(text, "\n", { plain = true })
end

local function deps(readable, content)
  return {
    filereadable = function() return readable and 1 or 0 end,
    secure_read = function() return content end,
  }
end

return {
  ["parse reads the supported subset"] = function()
    local raw = stickies.parse(lines([[
# default stickies
stickies:
  - "@buf"

  # comment inside
  - @tree
  - "@file:lua/ai-chat/chat.lua"
]]))
    eq(raw, { "@buf", "@tree", "@file:lua/ai-chat/chat.lua" })
  end,

  ["parse allows leading whitespace on the key and items"] = function()
    eq(stickies.parse(lines("  stickies:\n      - @buf")), { "@buf" })
  end,

  ["parse rejects a missing stickies key"] = function()
    eq(stickies.parse(lines("# only a comment\n")), nil)
  end,

  ["parse rejects an empty file"] = function()
    eq(stickies.parse({ "" }), nil)
  end,

  ["parse accepts an empty stickies list"] = function()
    eq(stickies.parse(lines("stickies:")), {})
  end,

  ["parse rejects an inline array"] = function()
    eq(stickies.parse(lines('stickies: ["@buf"]')), nil)
  end,

  ["parse rejects a line outside the subset"] = function()
    eq(stickies.parse(lines("stickies:\n  - @buf\nother: x")), nil)
  end,

  ["parse rejects multiple documents"] = function()
    eq(stickies.parse(lines("---\nstickies:\n  - @buf")), nil)
  end,

  ["parse rejects a single-quoted value"] = function()
    eq(stickies.parse(lines("stickies:\n  - '@buf'")), nil)
  end,

  ["parse rejects an unterminated double quote"] = function()
    eq(stickies.parse(lines('stickies:\n  - "@buf')), nil)
  end,

  ["parse rejects an inline comment on an unquoted value"] = function()
    eq(stickies.parse(lines("stickies:\n  - @buf # note")), nil)
  end,

  ["parse rejects flow notation"] = function()
    eq(stickies.parse(lines("stickies:\n  - {a: b}")), nil)
  end,

  ["parse rejects a duplicate stickies key"] = function()
    eq(stickies.parse(lines("stickies:\n  - @buf\nstickies:\n  - @tree")), nil)
  end,

  ["parse accepts CRLF line endings"] = function()
    eq(stickies.parse(lines('stickies:\r\n  - "@buf"\r\n  - @tree\r\n')), { "@buf", "@tree" })
  end,

  ["parse treats a bare dash as an empty value"] = function()
    eq(stickies.parse(lines("stickies:\n  - @buf\n  -")), { "@buf", "" })
    eq(stickies.parse(lines("stickies:\n  - @buf\n  - ")), { "@buf", "" })
  end,

  ["validate warns per token for an empty value and keeps the rest"] = function()
    local result = stickies.validate({ "@buf", "" })
    eq(result.tokens, { "@buf" })
    eq(result.notices, { { kind = "token", token = "" } })
  end,

  ["parse rejects an item before the key"] = function()
    eq(stickies.parse(lines("- @buf\nstickies:")), nil)
  end,

  ["is_valid_token accepts the nine token kinds"] = function()
    for _, token in ipairs({
      "@buf", "@bufs", "@sel", "@diag", "@tree",
      "@file:lua/x.lua", "@grep:foo", "@skill:bar", "@tree:lua",
    }) do
      eq(stickies.is_valid_token(token), true)
    end
  end,

  ["is_valid_token rejects empty arguments and unknown kinds"] = function()
    for _, token in ipairs({
      "@file:", "@grep:", "@skill:", "@tree:", "@cmd:ls", "@bogus", "@file:a b", "",
    }) do
      eq(stickies.is_valid_token(token), false)
    end
  end,

  ["validate keeps file order and drops duplicate tokens"] = function()
    local result = stickies.validate({ "@tree", "@buf", "@tree", "@file:x" })
    eq(result.tokens, { "@tree", "@buf", "@file:x" })
    eq(result.notices, {})
  end,

  ["validate warns for @cmd once and skips it"] = function()
    local result = stickies.validate({ "@cmd:git diff", "@buf", "@cmd:ls" })
    eq(result.tokens, { "@buf" })
    eq(result.notices, { { kind = "cmd" } })
  end,

  ["validate warns per invalid token and keeps valid ones"] = function()
    local result = stickies.validate({ "@file:", "@bogus", "@buf" })
    eq(result.tokens, { "@buf" })
    eq(result.notices, {
      { kind = "token", token = "@file:" },
      { kind = "token", token = "@bogus" },
    })
  end,

  ["validate can emit cmd and token notices together"] = function()
    local result = stickies.validate({ "@cmd:ls", "@bogus", "@buf" })
    eq(result.tokens, { "@buf" })
    eq(result.notices, { { kind = "cmd" }, { kind = "token", token = "@bogus" } })
  end,

  ["notice_lines formats the warning lines"] = function()
    local out = stickies.notice_lines({
      { kind = "trust" },
      { kind = "syntax" },
      { kind = "cmd" },
      { kind = "token", token = "@bogus" },
      { kind = "token", token = "" },
    })
    eq(out, {
      "[info] .ai-chat/stickies.yaml: not trusted (run :trust in the file to enable)",
      "[ERROR] .ai-chat/stickies.yaml: unsupported YAML syntax",
      "[ERROR] @cmd cannot be pinned",
      "[ERROR] invalid sticky token: @bogus",
      "[ERROR] invalid sticky token: <empty>",
    })
  end,

  ["load is absent when the file does not exist"] = function()
    local result = stickies.load("/proj", deps(false, nil))
    eq(result, { status = "absent", tokens = {}, notices = {} })
  end,

  ["load is untrusted when trust is refused"] = function()
    local result = stickies.load("/proj", deps(true, nil))
    eq(result, { status = "untrusted", tokens = {}, notices = { { kind = "trust" } } })
  end,

  ["load is untrusted when reading errors"] = function()
    local result = stickies.load("/proj", {
      filereadable = function() return 1 end,
      secure_read = function() error("boom") end,
    })
    eq(result, { status = "untrusted", tokens = {}, notices = { { kind = "trust" } } })
  end,

  ["load is malformed for unsupported yaml"] = function()
    local result = stickies.load("/proj", deps(true, 'stickies: ["@buf"]'))
    eq(result, { status = "malformed", tokens = {}, notices = { { kind = "syntax" } } })
  end,

  ["load accepts an empty stickies list"] = function()
    local result = stickies.load("/proj", deps(true, "stickies:"))
    eq(result, { status = "valid", tokens = {}, notices = {} })
  end,

  ["load validates a supported file"] = function()
    local content = "stickies:\n  - \"@buf\"\n  - \"@cmd:ls\"\n  - \"@file:\"\n  - \"@buf\"\n"
    local result = stickies.load("/proj", deps(true, content))
    eq(result, {
      status = "valid",
      tokens = { "@buf" },
      notices = { { kind = "cmd" }, { kind = "token", token = "@file:" } },
    })
  end,

  ["load reads the project path under cwd"] = function()
    local seen
    local result = stickies.load("/proj", {
      filereadable = function(path) seen = path return 0 end,
      secure_read = function() error("must not read when absent") end,
    })
    eq(seen, "/proj/.ai-chat/stickies.yaml")
    eq(result.status, "absent")
  end,
}
