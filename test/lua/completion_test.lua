local eq = require("helper").eq
local completion = require("ai-chat.completion")

local function deps(commands_list, files, skill_list, dirs)
  return {
    command_names = function() return commands_list or {} end,
    file_complete = function() return files or {} end,
    dir_complete = function() return dirs or {} end,
    skill_names = function() return skill_list or {} end,
  }
end

return {
  ["classify: slash command on the first line only"] = function()
    eq({ completion.classify("/", true) }, { "command", 1 })
    eq({ completion.classify("/re", true) }, { "command", 1 })
    eq({ completion.classify("  /re", true) }, { "command", 3 })
    eq({ completion.classify("/re", false) }, { "none", -3 })
  end,

  ["classify: @ tokens at line start or after whitespace"] = function()
    eq({ completion.classify("@", false) }, { "token", 0 })
    eq({ completion.classify("@bu", false) }, { "token", 0 })
    eq({ completion.classify("@fi", false) }, { "token", 0 })
    eq({ completion.classify("@cmd:", false) }, { "token", 0 })
    eq({ completion.classify("foo @bu", false) }, { "token", 4 })
  end,

  ["classify: @file: paths start after the colon"] = function()
    eq({ completion.classify("@file:", false) }, { "file", 6 })
    eq({ completion.classify("@file:lua/ai-", false) }, { "file", 6 })
    eq({ completion.classify("x @file:lua/ai-", false) }, { "file", 8 })
  end,

  ["classify: @tree: directories start after the colon"] = function()
    eq({ completion.classify("@tree", false) }, { "token", 0 })
    eq({ completion.classify("@tree:", false) }, { "tree", 6 })
    eq({ completion.classify("@tree:lu", false) }, { "tree", 6 })
    eq({ completion.classify("x @tree:lu", false) }, { "tree", 8 })
  end,

  ["classify: @grep: has no completion"] = function()
    eq({ completion.classify("@grep:", false) }, { "none", -3 })
    eq({ completion.classify("@grep:foo", false) }, { "none", -3 })
    eq({ completion.classify("@gre", false) }, { "token", 0 })
  end,

  ["classify: @skill: names start after the colon"] = function()
    eq({ completion.classify("@skill:", false) }, { "skill", 7 })
    eq({ completion.classify("@skill:pd", false) }, { "skill", 7 })
    eq({ completion.classify("x @skill:pd", false) }, { "skill", 9 })
    eq({ completion.classify("@sk", false) }, { "token", 0 })
    eq({ completion.classify("@skill", false) }, { "token", 0 })
  end,

  ["classify: non-contexts are none"] = function()
    eq({ completion.classify("@cmd:g", false) }, { "none", -3 })
    eq({ completion.classify("foo@bu", false) }, { "none", -3 })
    eq({ completion.classify("hello", false) }, { "none", -3 })
    eq({ completion.classify("foo ", false) }, { "none", -3 })
  end,

  ["candidates: command names filtered by prefix"] = function()
    local d = deps({ "clear", "compact", "model", "retry", "system" })
    eq(completion.candidates("command", "re", d), { "retry" })
    eq(completion.candidates("command", "", d), { "clear", "compact", "model", "retry", "system" })
  end,

  ["candidates: nine tokens in fixed order filtered by prefix"] = function()
    eq(completion.candidates("token", "@bu", deps()), { "@buf", "@bufs" })
    eq(completion.candidates("token", "@", deps()), {
      "@buf", "@bufs", "@sel", "@diag", "@file:", "@tree", "@grep:", "@cmd:", "@skill:",
    })
    eq(completion.candidates("token", "@fi", deps()), { "@file:" })
    eq(completion.candidates("token", "@tr", deps()), { "@tree" })
    eq(completion.candidates("token", "@gr", deps()), { "@grep:" })
    eq(completion.candidates("token", "@sk", deps()), { "@skill:" })
  end,

  ["candidates: tree directories drop empty and whitespace entries"] = function()
    local d = deps(nil, nil, nil, { "lua/", "with space", "", "doc/" })
    eq(completion.candidates("tree", "", d), { "lua/", "doc/" })
  end,

  ["candidates: skill names filtered by prefix"] = function()
    local d = deps(nil, nil, { "deploy", "pdf", "pdf-forms", "with space", "" })
    eq(completion.candidates("skill", "pdf", d), { "pdf", "pdf-forms" })
    eq(completion.candidates("skill", "", d), { "deploy", "pdf", "pdf-forms" })
  end,

  ["candidates: file paths drop empty and whitespace entries"] = function()
    local d = deps(nil, { "lua/ai-chat/", "with space", "", "lua/ai-chat/chat.lua" })
    eq(completion.candidates("file", "lua/ai-", d), { "lua/ai-chat/", "lua/ai-chat/chat.lua" })
  end,

  ["candidates: file completion still works for glob prefixes"] = function()
    local d = deps(nil, { "lua/ai-chat/chat.lua", "lua/ai-chat/context.lua" })
    eq(completion.candidates("file", "lua/ai-chat/*.lua", d),
      { "lua/ai-chat/chat.lua", "lua/ai-chat/context.lua" })
    eq({ completion.classify("@file:lua/ai-chat/*.lua", false) }, { "file", 6 })
  end,

  ["candidates: none yields an empty list"] = function()
    eq(completion.candidates("none", "", deps()), {})
  end,

  ["omnifunc: findstart returns -3 outside a completion context"] = function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "hello" })
    local win = vim.api.nvim_get_current_win()
    local prev = vim.api.nvim_win_get_buf(win)
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_win_set_cursor(win, { 1, 4 })
    local start = completion.omnifunc(1, "")
    vim.api.nvim_win_set_buf(win, prev)
    vim.api.nvim_buf_delete(buf, { force = true })
    eq(start, -3)
  end,

  ["omnifunc: findstart points at @ and lists token candidates"] = function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "@bu" })
    local win = vim.api.nvim_get_current_win()
    local prev = vim.api.nvim_win_get_buf(win)
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_win_set_cursor(win, { 1, 2 })
    local start = completion.omnifunc(1, "")
    vim.api.nvim_win_set_buf(win, prev)
    vim.api.nvim_buf_delete(buf, { force = true })
    eq(start, 0)
  end,

  ["omnifunc: command findstart points after the slash and lists commands"] = function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "/re" })
    local win = vim.api.nvim_get_current_win()
    local prev = vim.api.nvim_win_get_buf(win)
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_win_set_cursor(win, { 1, 2 })
    local start = completion.omnifunc(1, "")
    local items = completion.omnifunc(0, "re")
    vim.api.nvim_win_set_buf(win, prev)
    vim.api.nvim_buf_delete(buf, { force = true })
    eq(start, 1)
    eq(items, { "retry" })
  end,
}
