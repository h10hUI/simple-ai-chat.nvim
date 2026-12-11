local eq = require("helper").eq
local diff = require("ai-chat.diff")

local function scratch(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

-- 一時ファイルを開いたロード済みバッファに、ディスクと異なる未保存の内容を入れる。
local function loaded_buf(path, disk_lines, unsaved_lines)
  vim.fn.writefile(disk_lines, path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, unsaved_lines)
  return buf
end

local LINES = {
  "intro",
  "```lua:a.lua", -- 2
  "x",
  "```", -- 4
  "middle",
  "```lua:b.lua", -- 6
  "y",
  "```", -- 8
}

return {
  ["find_all_blocks: all blocks without start_line"] = function()
    local blocks = diff.find_all_blocks(scratch(LINES))
    eq(vim.tbl_map(function(b) return b.path end, blocks), { "a.lua", "b.lua" })
  end,

  ["find_all_blocks: only blocks starting at or after start_line"] = function()
    local buf = scratch(LINES)
    eq(vim.tbl_map(function(b) return b.path end, diff.find_all_blocks(buf, 5)), { "b.lua" })
    eq(vim.tbl_map(function(b) return b.path end, diff.find_all_blocks(buf, 6)), { "b.lua" })
    eq(#diff.find_all_blocks(buf, 7), 0)
    eq(#diff.find_all_blocks(buf, 1), 2)
  end,

  ["find_all_blocks: longer outer fence keeps nested fences in body"] = function()
    local buf = scratch({
      "````markdown:README.md",
      "```lua",
      "x",
      "```",
      "````",
      "```lua:b.lua",
      "y",
      "```",
    })
    local blocks = diff.find_all_blocks(buf)
    eq(vim.tbl_map(function(b) return b.path end, blocks), { "README.md", "b.lua" })
    eq(blocks[1].body_lines, { "```lua", "x", "```" })
    eq(blocks[1].end_line, 5)
  end,

  ["validate_edit: clean SEARCH/REPLACE passes"] = function()
    local text = table.concat({
      "```lua:a.lua",
      "<<<<<<< SEARCH",
      "old",
      "=======",
      "new",
      ">>>>>>> REPLACE",
      "```",
    }, "\n")
    eq(diff.validate_edit(text, function() return { "x", "old", "y" } end), {})
  end,

  ["validate_edit: unclosed fence and missing code block"] = function()
    local p = diff.validate_edit("```lua:a.lua\nx", function() return {} end)
    eq(#p, 1)
    assert(p[1]:find("閉じていない", 1, true))
    local q = diff.validate_edit("no code here", function() return {} end)
    assert(q[1]:find("見つからない", 1, true))
  end,

  ["validate_edit: broken markers and missing SEARCH text"] = function()
    local broken = diff.validate_edit(table.concat({
      "```lua:a.lua", "<<<<<<< SEARCH", "old", "new", "```",
    }, "\n"), function() return {} end)
    eq(#broken, 1)
    local missing = diff.validate_edit(table.concat({
      "```lua:a.lua", "<<<<<<< SEARCH", "nope", "=======", "new", ">>>>>>> REPLACE", "```",
    }, "\n"), function() return { "old" } end)
    eq(#missing, 1)
    assert(missing[1]:find("not found", 1, true))
  end,

  ["validate_edit: nil target skips SEARCH existence check"] = function()
    local text = table.concat({
      "```lua", "<<<<<<< SEARCH", "nope", "=======", "new", ">>>>>>> REPLACE", "```",
    }, "\n")
    eq(diff.validate_edit(text, function() return nil end), {})
  end,

  ["scan_pairs: returns pairs and no errors for a clean block"] = function()
    local pairs_list, errs = diff.scan_pairs({ body_lines = {
      "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE",
      "<<<<<<< SEARCH", "b", "=======", "B", ">>>>>>> REPLACE",
    } })
    eq(#pairs_list, 2)
    eq(pairs_list[1].search, { "a" })
    eq(pairs_list[2].replace, { "B" })
    eq(errs, {})
  end,

  ["scan_pairs: reports structural errors"] = function()
    local pairs_list, errs = diff.scan_pairs({ body_lines = {
      "<<<<<<< SEARCH", "a", "=======", "A",
    } })
    eq(#pairs_list, 0)
    eq(#errs, 1)
  end,

  ["review_block_pairs: structural error aborts before confirm and fallback"] = function()
    local events = {}
    diff.review_block_pairs(
      { path = "unused.lua", body_lines = { "<<<<<<< SEARCH", "a", "=======", "A" } },
      nil,
      {
        notify = function(msg, level) table.insert(events, { msg, level }) end,
        show_diff = function() table.insert(events, { "show_diff" }) end,
        confirm = function() table.insert(events, { "confirm" }) end,
        apply = function() table.insert(events, { "apply" }) end,
      }
    )
    eq(#events, 1)
    assert(events[1][1]:find("ai-chat diff: ", 1, true))
    eq(events[1][2], vim.log.levels.ERROR)
  end,

  ["review_block_pairs: block without markers falls back to show_diff"] = function()
    local events = {}
    diff.review_block_pairs(
      { path = "unused.lua", body_lines = { "plain", "replacement" } },
      nil,
      {
        notify = function() table.insert(events, { "notify" }) end,
        show_diff = function() table.insert(events, { "show_diff" }) end,
        confirm = function() table.insert(events, { "confirm" }) end,
        apply = function() table.insert(events, { "apply" }) end,
      }
    )
    eq(events, { { "show_diff" } })
  end,

  ["review_block_pairs: missing target notifies and does nothing else"] = function()
    local events = {}
    diff.review_block_pairs(
      { body_lines = { "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE" } },
      nil,
      {
        notify = function(msg, level) table.insert(events, { msg, level }) end,
        show_diff = function() table.insert(events, { "show_diff" }) end,
        confirm = function() table.insert(events, { "confirm" }) end,
        apply = function() table.insert(events, { "apply" }) end,
      }
    )
    eq(#events, 1)
    eq(events[1][1], "No target file or buffer for diff")
    eq(events[1][2], vim.log.levels.ERROR)
  end,

  ["review_block_pairs: adopt and reject then writes once"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "a", "b", "c" }, path)
    local applied, notices = {}, {}
    local function confirm(_, _, index, cb)
      cb(index == 1 and "adopt" or "reject")
    end
    diff.review_block_pairs(
      { path = path, body_lines = {
        "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE",
        "<<<<<<< SEARCH", "b", "=======", "B", ">>>>>>> REPLACE",
      } },
      nil,
      {
        notify = function(msg, level) table.insert(notices, { msg, level }) end,
        confirm = confirm,
        apply = function(_, lines) table.insert(applied, lines) end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(#applied, 1)
    eq(applied[1], { "A", "b", "c" })
    eq(notices[#notices][1], "ai-chat: applied 1/2 pairs (1 rejected)")
    os.remove(path)
  end,

  ["review_block_pairs: real apply writes adopted pairs and readback reflects them"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "a", "b", "c" }, path)
    local notices, applied_notices = {}, {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      if msg:find("^Applied: ", 1) then table.insert(applied_notices, msg) end
      table.insert(notices, { msg, level })
    end
    local ok, err = pcall(function()
      diff.review_block_pairs(
        { path = path, body_lines = {
          "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE",
          "<<<<<<< SEARCH", "b", "=======", "B", ">>>>>>> REPLACE",
        } },
        nil,
        {
          notify = function(msg, level) table.insert(notices, { msg, level }) end,
          confirm = function(_, _, index, cb) cb(index == 1 and "adopt" or "reject") end,
        }
      )
      for _ = 1, 15 do vim.wait(10) end
    end)
    vim.notify = orig_notify
    if not ok then os.remove(path); error(err) end
    eq(vim.fn.readfile(path), { "A", "b", "c" })
    eq(#applied_notices, 1)
    eq(notices[#notices][1], "ai-chat: applied 1/2 pairs (1 rejected)")
    os.remove(path)
  end,

  ["review_block_pairs: adopt uses the reviewed buffer lines"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "a" }, path)
    local applied = {}
    diff.review_block_pairs(
      { path = path, body_lines = {
        "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE",
      } },
      nil,
      {
        notify = function() end,
        confirm = function(_, _, _, cb) cb("adopt", { "edited", "A" }) end,
        apply = function(_, lines) table.insert(applied, lines) end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(applied, { { "edited", "A" } })
    os.remove(path)
  end,

  ["review_block_pairs: SEARCH not found rejects and continues"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "a" }, path)
    local applied, notices = {}, {}
    diff.review_block_pairs(
      { path = path, body_lines = {
        "<<<<<<< SEARCH", "zzz", "=======", "Z", ">>>>>>> REPLACE",
        "<<<<<<< SEARCH", "a", "=======", "C", ">>>>>>> REPLACE",
      } },
      nil,
      {
        notify = function(msg, level) table.insert(notices, { msg, level }) end,
        confirm = function(_, _, _, cb) cb("adopt") end,
        apply = function(_, lines) table.insert(applied, lines) end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(#applied, 1)
    eq(applied[1], { "C" })
    eq(notices[1][1], "ai-chat diff: SEARCH block #1 not found in target")
    eq(notices[1][2], vim.log.levels.ERROR)
    eq(notices[#notices][1], "ai-chat: applied 1/2 pairs (1 rejected)")
    os.remove(path)
  end,

  ["review_block_pairs: reject-all writes nothing"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "a" }, path)
    local applied, notices = {}, {}
    diff.review_block_pairs(
      { path = path, body_lines = { "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE" } },
      nil,
      {
        notify = function(msg) table.insert(notices, msg) end,
        confirm = function(_, _, _, cb) cb("reject") end,
        apply = function() table.insert(applied, true) end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(applied, {})
    eq(notices, { "ai-chat: no pairs applied" })
    os.remove(path)
  end,

  ["review_block_pairs: abort writes nothing and notifies nothing"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "a", "b" }, path)
    local applied, notices = {}, {}
    diff.review_block_pairs(
      { path = path, body_lines = {
        "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE",
        "<<<<<<< SEARCH", "b", "=======", "B", ">>>>>>> REPLACE",
      } },
      nil,
      {
        notify = function(msg) table.insert(notices, msg) end,
        confirm = function(_, _, _, cb) cb("abort") end,
        apply = function() table.insert(applied, true) end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(applied, {})
    eq(notices, {})
    os.remove(path)
  end,

  ["review_block_pairs: closing the default review tab aborts"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "a" }, path)
    local applied, notices = {}, {}
    local before_tabs = vim.fn.tabpagenr("$")
    diff.review_block_pairs(
      { path = path, body_lines = { "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE" } },
      nil,
      {
        notify = function(msg) table.insert(notices, msg) end,
        apply = function() table.insert(applied, true) end,
      }
    )
    eq(vim.fn.tabpagenr("$"), before_tabs + 1)
    pcall(vim.cmd, "tabclose!")
    for _ = 1, 15 do vim.wait(10) end
    eq(vim.fn.tabpagenr("$"), before_tabs)
    eq(applied, {})
    eq(notices, {})
    os.remove(path)
  end,

  ["validate_edit_for_state: loaded buffer's unsaved content is used for SEARCH"] = function()
    local path = vim.fn.tempname()
    local buf = loaded_buf(path, { "disk", "old" }, { "unsaved", "old" })
    local text = table.concat({
      "```lua:" .. path,
      "<<<<<<< SEARCH", "unsaved", "=======", "new", ">>>>>>> REPLACE", "```",
    }, "\n")
    eq(diff.validate_edit_for_state(text, nil), {})
    local disk_problems = diff.validate_edit(text, function() return vim.fn.readfile(path) end)
    eq(#disk_problems, 1)
    assert(disk_problems[1]:find("not found", 1, true))
    vim.cmd("bwipeout! " .. buf)
    os.remove(path)
  end,

  ["show_diff_for_block: diffs the loaded buffer and CR applies to it, keeping it modified"] = function()
    local path = vim.fn.tempname()
    local buf = loaded_buf(path, { "disk", "old" }, { "unsaved", "old" })
    local before_tabs = vim.fn.tabpagenr("$")
    diff.show_diff_for_block({
      path = path,
      lang = "lua",
      body_lines = { "<<<<<<< SEARCH", "unsaved", "=======", "new", ">>>>>>> REPLACE" },
    }, nil, nil)

    local left_buf, right_buf
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local b = vim.api.nvim_win_get_buf(w)
      local name = vim.api.nvim_buf_get_name(b)
      if name:find("[ai-chat current]", 1, true) then left_buf = b end
      if name:find("[ai-chat new]", 1, true) then right_buf = b end
    end
    assert(left_buf and right_buf)
    -- 差分の左側（現状）がディスクではなくバッファ内容（未保存編集を含む）であること
    eq(vim.api.nvim_buf_get_lines(left_buf, 0, -1, false), { "unsaved", "old" })

    local cr
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(right_buf, "n")) do
      if m.lhs == "<CR>" then cr = m end
    end
    assert(cr and cr.callback)
    cr.callback()
    for _ = 1, 20 do vim.wait(10) end

    eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "new", "old" })
    eq(vim.bo[buf].modified, true)
    eq(vim.fn.readfile(path), { "disk", "old" })
    eq(vim.fn.tabpagenr("$"), before_tabs)
    vim.cmd("bwipeout! " .. buf)
    os.remove(path)
  end,

  ["review_block_pairs: adopted pairs apply to the loaded buffer, not the disk"] = function()
    local path = vim.fn.tempname()
    local buf = loaded_buf(path, { "disk", "b" }, { "a", "b" })
    diff.review_block_pairs(
      { path = path, body_lines = {
        "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE",
      } },
      nil,
      {
        notify = function() end,
        confirm = function(_, _, _, cb) cb("adopt") end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "A", "b" })
    eq(vim.bo[buf].modified, true)
    eq(vim.fn.readfile(path), { "disk", "b" })
    vim.cmd("bwipeout! " .. buf)
    os.remove(path)
  end,

  ["review_block_pairs: path without a loaded buffer is written on disk"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "a", "b" }, path)
    eq(vim.fn.bufexists(path), 0)
    diff.review_block_pairs(
      { path = path, body_lines = {
        "<<<<<<< SEARCH", "a", "=======", "A", ">>>>>>> REPLACE",
      } },
      nil,
      {
        notify = function() end,
        confirm = function(_, _, _, cb) cb("adopt") end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(vim.fn.readfile(path), { "A", "b" })
    os.remove(path)
  end,

  ["validate_edit: ambiguous SEARCH reports count and uniqueness guidance"] = function()
    local text = table.concat({
      "```lua:a.lua",
      "<<<<<<< SEARCH", "old", "=======", "new", ">>>>>>> REPLACE", "```",
    }, "\n")
    local p = diff.validate_edit(text, function() return { "old", "x", "old" } end)
    eq(#p, 1)
    assert(p[1]:find("matched 2 places", 1, true))
    assert(p[1]:find("context", 1, true))
    assert(p[1]:find("unique", 1, true))
  end,

  ["validate_edit: empty SEARCH is exempt from the uniqueness check"] = function()
    local text = table.concat({
      "```lua:new.lua",
      "<<<<<<< SEARCH", "=======", "created", ">>>>>>> REPLACE", "```",
    }, "\n")
    eq(diff.validate_edit(text, function() return {} end), {})
  end,

  ["validate_edit: uniqueness is checked against the text after earlier pairs"] = function()
    local text = table.concat({
      "```lua:a.lua",
      "<<<<<<< SEARCH", "a", "=======", "b", ">>>>>>> REPLACE",
      "<<<<<<< SEARCH", "b", "=======", "c", ">>>>>>> REPLACE",
      "```",
    }, "\n")
    local p = diff.validate_edit(text, function() return { "a", "b" } end)
    eq(#p, 1)
    assert(p[1]:find("#2", 1, true))
    assert(p[1]:find("matched 2 places", 1, true))
  end,

  ["validate_edit_for_state: ambiguous SEARCH in a file is reported"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "dup", "x", "dup" }, path)
    local text = table.concat({
      "```lua:" .. path,
      "<<<<<<< SEARCH", "dup", "=======", "new", ">>>>>>> REPLACE", "```",
    }, "\n")
    local p = diff.validate_edit_for_state(text, nil)
    eq(#p, 1)
    assert(p[1]:find("matched 2 places", 1, true))
    os.remove(path)
  end,

  ["validate_edit + format_edit_check: ambiguous SEARCH reaches the edit_check string"] = function()
    local workflow = require("ai-chat.workflow")
    local text = table.concat({
      "```lua:a.lua",
      "<<<<<<< SEARCH", "old", "=======", "new", ">>>>>>> REPLACE", "```",
    }, "\n")
    local problems = diff.validate_edit(text, function() return { "old", "x", "old" } end)
    local edit_check = workflow.format_edit_check(problems)
    assert(edit_check:find("matched 2 places", 1, true))
  end,

  ["show_diff_for_block: ambiguous SEARCH notifies and opens no tab"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "dup", "x", "dup" }, path)
    local notices = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level) table.insert(notices, { msg, level }) end
    local before_tabs = vim.fn.tabpagenr("$")
    local ok, err = pcall(function()
      diff.show_diff_for_block({
        path = path,
        lang = "lua",
        body_lines = { "<<<<<<< SEARCH", "dup", "=======", "new", ">>>>>>> REPLACE" },
      }, nil, nil)
    end)
    vim.notify = orig_notify
    if not ok then os.remove(path); error(err) end
    eq(vim.fn.tabpagenr("$"), before_tabs)
    eq(#notices, 1)
    assert(notices[1][1]:find("ai-chat diff: ", 1, true))
    assert(notices[1][1]:find("matched 2 places", 1, true))
    eq(notices[1][2], vim.log.levels.ERROR)
    os.remove(path)
  end,

  ["review_block_pairs: ambiguous pair is rejected and the next pair is reviewed"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "dup", "x", "dup" }, path)
    local applied, notices, confirmed = {}, {}, {}
    diff.review_block_pairs(
      { path = path, body_lines = {
        "<<<<<<< SEARCH", "dup", "=======", "NEW", ">>>>>>> REPLACE",
        "<<<<<<< SEARCH", "x", "=======", "y", ">>>>>>> REPLACE",
      } },
      nil,
      {
        notify = function(msg, level) table.insert(notices, { msg, level }) end,
        confirm = function(_, _, index, cb)
          table.insert(confirmed, index)
          cb("adopt")
        end,
        apply = function(_, lines) table.insert(applied, lines) end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(confirmed, { 2 })
    eq(#applied, 1)
    eq(applied[1], { "dup", "y", "dup" })
    assert(notices[1][1]:find("matched 2 places", 1, true))
    eq(notices[1][2], vim.log.levels.ERROR)
    eq(notices[#notices][1], "ai-chat: applied 1/2 pairs (1 rejected)")
    os.remove(path)
  end,

  ["review_block_pairs: empty SEARCH creates the content without an ambiguity problem"] = function()
    local path = vim.fn.tempname()
    local applied, notices = {}, {}
    diff.review_block_pairs(
      { path = path, body_lines = { "<<<<<<< SEARCH", "=======", "created", ">>>>>>> REPLACE" } },
      nil,
      {
        notify = function(msg, level) table.insert(notices, { msg, level }) end,
        confirm = function(_, _, _, cb) cb("adopt") end,
        apply = function(_, lines) table.insert(applied, lines) end,
      }
    )
    for _ = 1, 15 do vim.wait(10) end
    eq(applied, { { "created" } })
    eq(notices[#notices][1], "ai-chat: applied 1/1 pairs (0 rejected)")
    os.remove(path)
  end,
}
