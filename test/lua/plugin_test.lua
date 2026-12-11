local eq = require("helper").eq

local this = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(this, ":p:h:h:h")
local plugin = root .. "/plugin/ai-chat.lua"

local function clear_plugin_state()
  pcall(vim.keymap.del, "n", "<leader>ac")
  pcall(vim.keymap.del, "n", "<leader>aq")
  pcall(vim.keymap.del, "x", "<leader>ac")
  for _, name in ipairs({ "AiChatOpen", "AiChatClose", "AiChatToggle" }) do
    pcall(vim.api.nvim_del_user_command, name)
  end
end

local function load_plugin()
  clear_plugin_state()
  vim.g.loaded_ai_chat = nil
  dofile(plugin)
end

local function maps_created()
  return vim.fn.maparg("<leader>ac", "n") ~= ""
    and vim.fn.maparg("<leader>ac", "x") ~= ""
    and vim.fn.maparg("<leader>aq", "n") ~= ""
end

return {
  ["keymaps: vim.g.ai_chat_default_keymaps = 0 creates no default maps"] = function()
    vim.g.ai_chat_default_keymaps = 0
    load_plugin()
    eq(vim.fn.maparg("<leader>ac", "n"), "")
    eq(vim.fn.maparg("<leader>ac", "x"), "")
    eq(vim.fn.maparg("<leader>aq", "n"), "")
    eq(vim.fn.exists(":AiChatOpen"), 2)
    eq(vim.fn.exists(":AiChatClose"), 2)
    eq(vim.fn.exists(":AiChatToggle"), 2)
    clear_plugin_state()
    vim.g.ai_chat_default_keymaps = nil
    vim.g.loaded_ai_chat = nil
  end,

  ["keymaps: unset ai_chat_default_keymaps creates the default maps"] = function()
    vim.g.ai_chat_default_keymaps = nil
    load_plugin()
    eq(maps_created(), true)
    clear_plugin_state()
    vim.g.loaded_ai_chat = nil
  end,

  ["keymaps: a non-zero ai_chat_default_keymaps creates the default maps"] = function()
    vim.g.ai_chat_default_keymaps = 1
    load_plugin()
    eq(maps_created(), true)
    clear_plugin_state()
    vim.g.ai_chat_default_keymaps = nil
    vim.g.loaded_ai_chat = nil
  end,
}
