local eq = require("helper").eq

local this = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(this, ":p:h:h:h")
local plugin = root .. "/plugin/ai-chat.lua"

local function clear_plugin_state()
  pcall(vim.keymap.del, "n", "<leader>ac")
  pcall(vim.keymap.del, "n", "<leader>aq")
  pcall(vim.keymap.del, "x", "<leader>ac")
  for _, name in ipairs({ "AiChatOpen", "AiChatClose", "AiChatToggle", "AiChatSel" }) do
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

-- 4 行のバッファで fn を実行し、open_with_sel に渡された sel を返す。
local function capture_sel(fn)
  vim.g.ai_chat_default_keymaps = nil
  load_plugin()
  local ai_chat = require("ai-chat")
  local orig = ai_chat.open_with_sel
  local got = nil
  ai_chat.open_with_sel = function(sel) got = sel end
  vim.cmd("enew!")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two", "three", "four" })
  vim.bo[buf].filetype = "lua"
  local ok, err = pcall(fn)
  ai_chat.open_with_sel = orig
  vim.api.nvim_buf_delete(buf, { force = true })
  clear_plugin_state()
  vim.g.loaded_ai_chat = nil
  if not ok then error(err) end
  return got, buf
end

local function feed(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
end

return {
  ["AiChatSel: records the whole lines of the range"] = function()
    local sel, buf = capture_sel(function() vim.cmd("2,3AiChatSel") end)
    eq(sel, { body = "two\nthree", path = ("[No Name #%d]"):format(buf), ft = "lua", range = "L2-L3" })
  end,

  ["AiChatSel: without a range uses the cursor line"] = function()
    local sel = capture_sel(function()
      vim.api.nvim_win_set_cursor(0, { 4, 0 })
      vim.cmd("AiChatSel")
    end)
    eq({ sel.body, sel.range }, { "four", "L4-L4" })
  end,

  ["AiChatSel: a visual mapping passes the selected lines, linewise"] = function()
    local sel = capture_sel(function()
      vim.keymap.set("x", "<Plug>(test-sel)", ":AiChatSel<CR>", { buffer = true })
      feed("ggjlvj<Plug>(test-sel)")
    end)
    eq({ sel.body, sel.range }, { "two\nthree", "L2-L3" })
  end,

  ["AiChatSel: the default visual keymap stays charwise"] = function()
    local sel = capture_sel(function()
      feed("ggjlvj" .. (vim.g.mapleader or "\\") .. "ac")
    end)
    eq({ sel.body, sel.range }, { "wo\nth", "L2-L3" })
  end,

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
