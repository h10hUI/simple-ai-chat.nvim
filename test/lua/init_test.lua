local eq = require("helper").eq
local chat = require("ai-chat")

return {
  ["default max_tokens is 8192"] = function()
    eq(chat.opts.max_tokens, 8192)
  end,
}
