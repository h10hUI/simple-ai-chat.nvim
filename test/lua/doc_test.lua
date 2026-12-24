local this = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(this, ":p:h:h:h")

-- リポジトリに tags を作らないよう、コピーに対して :helptags を実行し、タグの集合を返す。
-- タグが重複していれば :helptags がエラーになる。
local function help_tags()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile(vim.fn.readfile(root .. "/doc/ai-chat.txt"), dir .. "/ai-chat.txt")
  vim.cmd("helptags " .. vim.fn.fnameescape(dir))
  local tags = {}
  for _, line in ipairs(vim.fn.readfile(dir .. "/tags")) do
    tags[line:match("^[^\t]+")] = true
  end
  return tags
end

return {
  ["doc: commands, slash commands and options are all documented"] = function()
    local tags = help_tags()
    local expected = { "ai-chat", ":AiChatOpen", ":AiChatClose", ":AiChatToggle", ":AiChatSel", "ai-chat-option-deno_script" }
    for _, name in ipairs(require("ai-chat.commands").names()) do
      table.insert(expected, "ai-chat-/" .. name)
    end
    -- 値が nil の deno_script は opts に現れないため、上で個別に確認している。
    for name in pairs(require("ai-chat").opts) do
      table.insert(expected, "ai-chat-option-" .. name)
    end
    for _, tag in ipairs(expected) do
      assert(tags[tag], "missing help tag: " .. tag)
    end
  end,

  ["doc: links point to existing tags and lines fit in 78 columns"] = function()
    local tags = help_tags()
    for i, line in ipairs(vim.fn.readfile(root .. "/doc/ai-chat.txt")) do
      assert(vim.fn.strdisplaywidth(line) <= 78, ("line %d is too long"):format(i))
      for link in line:gmatch("|(%S-)|") do
        if link:find("ai%-chat") then
          assert(tags[link], ("line %d: unknown tag %s"):format(i, link))
        end
      end
    end
  end,
}
