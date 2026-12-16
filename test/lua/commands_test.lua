local commands = require("ai-chat.commands")

-- nvim.api に依存せず、handle() を直接呼んで検証する。
-- ctx.append_output_lines は受け取った行を蓄積するスタブ。
local function make_ctx(opts)
  opts = opts or {}
  local out = {}
  local ctx = {
    append_output_lines = function(lines)
      for _, l in ipairs(lines) do table.insert(out, l) end
    end,
    update_winbar = function() end,
    update_output_winbar = function() end,
    destroy = opts.destroy or function() end,
    run_workflow = function() end,
    current_model = opts.current_model or function()
      return opts.current_value or "stub-default"
    end,
  }
  ctx.retry = opts.retry or function() end
  ctx.compact = opts.compact or function() end
  ctx.list_skills = opts.list_skills or function() return { "", "--- skills ---", "(none)", "" } end
  return ctx, out
end

local function assert_lines(out, expected)
  assert(#out == #expected,
    ("line count mismatch: expected %d, got %d (%s)")
      :format(#expected, #out, table.concat(out, "|")))
  for i = 1, #expected do
    assert(out[i] == expected[i],
      ("line %d mismatch: expected %q, got %q"):format(i, expected[i], tostring(out[i])))
  end
end

-- ctx.current_model はスタブ化し、commands.lua の表示ロジックのみを検証している。
-- chat.lua 側の current_model（session_model or opts.model）はローカル関数のため未テスト。

return {
  ["/model with no args shows default model"] = function()
    local state = {}
    local ctx, out = make_ctx({ current_value = "claude-sonnet-4-6" })
    commands.handle("/model", state, ctx)
    assert_lines(out, { "", "--- model: claude-sonnet-4-6 ---", "" })
    assert(state.session_model == nil, "session_model should not be set by query")
  end,

  ["/model with no args shows session model"] = function()
    local state = { session_model = "deepseek-flash" }
    local ctx, out = make_ctx({ current_value = "deepseek-flash" })
    commands.handle("/model", state, ctx)
    assert_lines(out, { "", "--- model: deepseek-flash ---", "" })
  end,

  ["/model with args sets session model without querying current_model"] = function()
    local state = {}
    local ctx, out = make_ctx({
      current_model = function()
        error("current_model should not be called when args are given")
      end,
    })
    commands.handle("/model claude-opus-4-7", state, ctx)
    assert(state.session_model == "claude-opus-4-7", "session_model not updated")
    assert_lines(out, { "", "--- model: claude-opus-4-7 ---", "" })
  end,

  ["unknown command yields error"] = function()
    local state = {}
    local ctx, out = make_ctx()
    commands.handle("/bogus", state, ctx)
    assert_lines(out, { "", "[ERROR] unknown command: /bogus", "" })
  end,

  ["plain prompt is not treated as a command"] = function()
    local state = {}
    local ctx, out = make_ctx()
    local handled = commands.handle("hello", state, ctx)
    assert(handled == false, "plain prompt should not be handled")
    assert(#out == 0, "plain prompt should not emit lines")
  end,

  ["/clear still clears messages and workflow_edit_start"] = function()
    local state = {
      messages = { { role = "user", content = "x" } },
      workflow_edit_start = 5,
    }
    local ctx, out = make_ctx()
    commands.handle("/clear", state, ctx)
    assert(#state.messages == 0, "messages not cleared")
    assert(state.workflow_edit_start == nil, "workflow_edit_start not reset")
    assert_lines(out, { "", "--- cleared ---", "" })
  end,

  ["/clear also drops the summary"] = function()
    local state = {
      messages = { { role = "user", content = "x" } },
      summary = "a summary",
      workflow_edit_start = 5,
    }
    local ctx = make_ctx()
    commands.handle("/clear", state, ctx)
    assert(state.summary == nil, "summary not cleared")
  end,

  ["/clear drops the workflow HUD and resume state"] = function()
    local state = {
      hud = { status = "abort" },
      resume = { name = "w" },
      resume_pending = true,
    }
    local ctx = make_ctx()
    commands.handle("/clear", state, ctx)
    assert(state.hud == nil, "hud not cleared")
    assert(state.resume == nil, "resume not cleared")
    assert(state.resume_pending == nil, "resume_pending not cleared")
  end,

  ["/quit delegates to ctx.destroy instead of closing"] = function()
    local destroyed = 0
    local ctx = make_ctx({
      destroy = function() destroyed = destroyed + 1 end,
    })
    ctx.close = function() error("ctx.close must not be used for /quit") end
    local handled = commands.handle("/quit", {}, ctx)
    assert(handled == true, "quit should be handled")
    assert(destroyed == 1, "ctx.destroy not called")
  end,

  ["/retry delegates the rest of the prompt to ctx.retry"] = function()
    local state = {}
    local got
    local ctx = make_ctx({ retry = function(full_rest) got = full_rest end })
    local handled = commands.handle("/retry  edit me\nsecond line", state, ctx)
    assert(handled == true, "retry should be handled")
    assert(got == "edit me\nsecond line", "full_rest mismatch: " .. tostring(got))
  end,

  ["/retry without arguments passes an empty string"] = function()
    local state = {}
    local got = "unset"
    local ctx = make_ctx({ retry = function(full_rest) got = full_rest end })
    commands.handle("/retry", state, ctx)
    assert(got == "", "expected empty full_rest, got " .. tostring(got))
  end,

  ["/compact delegates the rest of the prompt to ctx.compact"] = function()
    local state = {}
    local got = "unset"
    local ctx = make_ctx({ compact = function(full_rest) got = full_rest end })
    local handled = commands.handle("/compact extra", state, ctx)
    assert(handled == true, "compact should be handled")
    assert(got == "extra", "full_rest mismatch: " .. tostring(got))
  end,

  ["/pin accepts @tree and @grep, rejects @cmd"] = function()
    local state = { stickies = {} }
    local ctx, out = make_ctx()
    commands.handle("/pin @tree @tree:lua @grep:foo @cmd:ls", state, ctx)
    assert(vim.deep_equal(state.stickies, { "@tree", "@tree:lua", "@grep:foo" }),
      "unexpected stickies: " .. vim.inspect(state.stickies))
    assert_lines(out, { "", "[ERROR] @cmd cannot be pinned", "" })
  end,

  ["is_pinnable rejects only @cmd tokens"] = function()
    assert(not commands.is_pinnable("@cmd:ls"), "@cmd:ls must not be pinnable")
    assert(not commands.is_pinnable("@cmd:`ls`"), "backtick @cmd must not be pinnable")
    assert(commands.is_pinnable("@tree"), "@tree must be pinnable")
    assert(commands.is_pinnable("@grep:foo"), "@grep must be pinnable")
  end,

  ["names returns sorted command names including retry and compact"] = function()
    local names = commands.names()
    assert(vim.deep_equal(names, {
      "clear", "compact", "model", "pin", "quit", "retry", "skills", "system", "unpin", "workflow",
    }), "unexpected names: " .. vim.inspect(names))
  end,

  ["/skills appends the skill summary lines"] = function()
    local state = {}
    local ctx, out = make_ctx({
      list_skills = function() return { "", "--- skills ---", "- pdf (personal): d", "" } end,
    })
    local handled = commands.handle("/skills", state, ctx)
    assert(handled == true, "skills should be handled")
    assert_lines(out, { "", "--- skills ---", "- pdf (personal): d", "" })
  end,
}
