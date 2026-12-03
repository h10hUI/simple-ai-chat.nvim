local eq = require("helper").eq
local job = require("ai-chat.job")
local chat = require("ai-chat.chat")
local claude_md = require("ai-chat.claude_md")

-- job.start を同期スタブに差し替え、送信 payload とコールバックを観測する。
-- 実プロセスは起動しない。
local calls = {}
local pending = nil

job.start = function(req)
  local rec = { req = req, id = #calls + 1 }
  table.insert(calls, rec)
  pending = rec
  return rec.id
end
job.stop = function() end

local OPTS = {
  model = "test-model",
  max_tokens = 100,
  deno_script = "/dev/null",
  providers = {},
  window = { width = 0.4, input_height = 3 },
}

local function flush()
  for _ = 1, 20 do vim.wait(5) end
end

local function reset()
  calls = {}
  pending = nil
end

local function find_buf(ft)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == ft then
      return b
    end
  end
  return nil
end

local function out_text()
  local b = find_buf("ai-chat")
  if not b then return "" end
  return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
end

local function input_buf()
  return find_buf("ai-chat-input")
end

local function input_text()
  local b = input_buf()
  if not b then return "" end
  return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
end

local function send(text)
  vim.api.nvim_buf_set_lines(input_buf(), 0, -1, false, { text })
  chat.send(OPTS)
end

-- 直近のリクエストに応答を流し込み、完了までスケジュールを回す。
local function deliver(text)
  assert(pending, "no pending request")
  local rec = pending
  pending = nil
  if text and #text > 0 then
    rec.req.on_text(text)
  end
  rec.req.on_done()
  rec.req.on_exit(0)
  flush()
  return rec
end

local function open()
  chat.close()
  reset()
  chat.open(OPTS)
end

local function last_payload()
  return calls[#calls].req.payload
end

return {
  ["input buffer pins <C-x><C-o> over a global insert mapping"] = function()
    vim.keymap.set("i", "<C-x><C-o>", "<Nop>")
    open()
    local m = vim.api.nvim_buf_call(input_buf(), function()
      return vim.fn.maparg("<C-x><C-o>", "i", false, true)
    end)
    vim.keymap.del("i", "<C-x><C-o>")
    eq(m.buffer, 1)
    eq(m.noremap, 1)
    eq(m.rhs, "<C-x><C-o>")
  end,

  ["input buffer uses the completion omnifunc"] = function()
    open()
    eq(vim.bo[input_buf()].omnifunc, "v:lua.require'ai-chat.completion'.omnifunc")
  end,

  ["send stores one user then one assistant"] = function()
    open()
    send("hello")
    eq(#calls, 1)
    eq(calls[1].req.payload.messages, { { role = "user", content = "hello" } })
    deliver("hi there")
    assert(out_text():find("**You**:", 1, true), "missing You header")
    assert(out_text():find("hi there", 1, true), "missing assistant text")
    eq(#calls, 1)
  end,

  ["retry reuses the last user and replaces the assistant"] = function()
    open()
    send("hello")
    deliver("first answer")
    chat.retry(OPTS, "")
    eq(#calls, 2)
    eq(#calls[2].req.payload.messages, 1)
    eq(calls[2].req.payload.messages[1], { role = "user", content = "hello" })
    deliver("second answer")
    -- 2 回続けても user は増えない
    chat.retry(OPTS, "")
    eq(#calls, 3)
    eq(#calls[3].req.payload.messages, 1)
    eq(calls[3].req.payload.messages[1].role, "user")
    assert(out_text():find("**You** (retry):", 1, true), "missing retry header")
  end,

  ["retry with text replaces the user and records prompt history"] = function()
    open()
    send("first")
    deliver("a1")
    chat.retry(OPTS, "  second line\nmore  ")
    eq(#calls, 2)
    eq(calls[2].req.payload.messages, { { role = "user", content = "second line\nmore" } })
    deliver("a2")
    -- prompt_history の末尾が編集後の原文になっている
    chat.history_prev()
    eq(input_text(), "second line\nmore")
    assert(out_text():find("**You** (retry, edited):", 1, true), "missing edited header")
    assert(out_text():find("second line\nmore", 1, true), "missing edited text display")
  end,

  ["retry text applies sticky context"] = function()
    open()
    send("first")
    deliver("a1")
    chat.pin("@buf")
    chat.retry(OPTS, "edited")
    local content = calls[2].req.payload.messages[1].content
    assert(content:find("<context @buf>", 1, true), "sticky context not expanded")
    assert(content:find("edited", 1, true), "edited text missing")
    deliver("a2")
  end,

  ["retry text is not re-interpreted as a slash command"] = function()
    open()
    send("first")
    deliver("a1")
    chat.retry(OPTS, "/compact")
    eq(#calls, 2)
    eq(calls[2].req.payload.messages, { { role = "user", content = "/compact" } })
    assert(not out_text():find("--- compact", 1, true), "compact must not run")
  end,

  ["retry without a previous request reports an error"] = function()
    open()
    chat.retry(OPTS, "")
    chat.retry(OPTS, "replacement")
    eq(#calls, 0)
    assert(out_text():find("[ERROR] /retry: no previous request", 1, true))
  end,

  ["retry after an empty response still has one user"] = function()
    open()
    send("hello")
    deliver("")
    chat.retry(OPTS, "")
    eq(#calls, 2)
    eq(#calls[2].req.payload.messages, 1)
    eq(calls[2].req.payload.messages[1].content, "hello")
  end,

  ["send is ignored while a request is running"] = function()
    open()
    send("hello")
    eq(#calls, 1)
    vim.api.nvim_buf_set_lines(input_buf(), 0, -1, false, { "/retry" })
    chat.send(OPTS)
    eq(#calls, 1)
    eq(input_text(), "/retry")
    deliver("ok")
  end,

  ["system includes the summary after compact"] = function()
    open()
    send("hello")
    deliver("a1")
    chat.compact(OPTS, "")
    eq(#calls, 2)
    assert(calls[2].req.payload.system:find("これまでの会話を", 1, true), "compact system missing")
    assert(not calls[2].req.payload.system:find("SEARCH/REPLACE", 1, true),
      "compact system must not include the normal system")
    eq(#calls[2].req.payload.messages, 1)
    assert(calls[2].req.payload.messages[1].content:find("[user]", 1, true))
    assert(calls[2].req.payload.messages[1].content:find("[assistant]", 1, true))
    assert(out_text():find("--- compact: summarizing 2 messages ---", 1, true))
    deliver("SUMMARY-TEXT")
    assert(out_text():find("--- compacted ---", 1, true))
    send("next")
    local next_payload = last_payload()
    local sys = next_payload.system
    assert(sys:find("## これまでの会話の要約\n\nSUMMARY-TEXT", 1, true), "summary not in system")
    eq(#next_payload.messages, 1)
    eq(next_payload.messages[1], { role = "user", content = "next" })
    deliver("a2")
    -- /retry も同じ system 経路を使う
    chat.retry(OPTS, "")
    assert(last_payload().system:find("## これまでの会話の要約\n\nSUMMARY-TEXT", 1, true),
      "summary not in retry system")
    deliver("a3")
  end,

  ["compact rejects arguments and empty history"] = function()
    open()
    chat.compact(OPTS, "extra")
    chat.compact(OPTS, "")
    eq(#calls, 0)
    assert(out_text():find("[ERROR] /compact takes no arguments", 1, true))
    assert(out_text():find("[ERROR] /compact: no conversation history", 1, true))
  end,

  ["compact with an empty summary leaves the history unchanged"] = function()
    open()
    send("hello")
    deliver("a1")
    chat.compact(OPTS, "")
    deliver("   ")
    assert(out_text():find("[ERROR] /compact: empty summary", 1, true))
    assert(not out_text():find("--- compacted ---", 1, true))
    send("next")
    -- 直前の user/assistant が残っているので 3 件目になる
    eq(#last_payload().messages, 3)
    assert(not last_payload().system:find("## これまでの会話の要約\n\n", 1, true))
    deliver("a2")
  end,

  ["compact API error leaves the history unchanged"] = function()
    open()
    send("hello")
    deliver("a1")
    chat.compact(OPTS, "")
    local rec = pending
    pending = nil
    local orig = vim.notify
    vim.notify = function() end
    rec.req.on_error("boom")
    flush()
    vim.notify = orig
    send("next")
    eq(#last_payload().messages, 3)
    assert(not last_payload().system:find("## これまでの会話の要約\n\n", 1, true))
    assert(not out_text():find("--- compacted ---", 1, true))
    deliver("a2")
  end,

  ["clear also drops the summary"] = function()
    open()
    send("hello")
    deliver("a1")
    chat.compact(OPTS, "")
    deliver("SUMMARY-TEXT")
    send("/clear")
    eq(#calls, 2)
    send("next")
    assert(not last_payload().system:find("## これまでの会話の要約\n\n", 1, true))
    deliver("a2")
  end,

  ["summary sits before the user system"] = function()
    open()
    send("hello")
    deliver("a1")
    chat.compact(OPTS, "")
    deliver("SUMMARY-TEXT")
    send("/system USER_SYSTEM")
    local orig_read = claude_md.read
    claude_md.read = function() return "CLAUDE_MD_MARKER" end
    local ok, sys = pcall(function()
      send("next")
      return last_payload().system
    end)
    claude_md.read = orig_read
    if not ok then error(sys) end
    local claude_at = sys:find("CLAUDE_MD_MARKER", 1, true)
    local summary_at = sys:find("## これまでの会話の要約\n\n", 1, true)
    local user_at = sys:find("USER_SYSTEM", 1, true)
    assert(claude_at and summary_at and user_at, "missing CLAUDE.md marker, summary, or user system")
    assert(claude_at < summary_at and summary_at < user_at,
      "expected CLAUDE.md < summary < user system")
    deliver("a2")
  end,

  ["retry with text keeps the summary after compact"] = function()
    open()
    send("hello")
    deliver("a1")
    chat.compact(OPTS, "")
    deliver("SUMMARY-TEXT")
    send("next")
    deliver("a2")
    chat.retry(OPTS, "edited")
    local payload = last_payload()
    assert(payload.system:find("## これまでの会話の要約\n\nSUMMARY-TEXT", 1, true),
      "summary not in edited retry system")
    eq(#payload.messages, 1)
    eq(payload.messages[1].role, "user")
    assert(payload.messages[1].content:find("edited", 1, true), "edited text missing")
    deliver("a3")
  end,

  ["workflow requests do not receive the summary"] = function()
    open()
    send("hello")
    deliver("a1")
    chat.compact(OPTS, "")
    deliver("SUMMARY-TEXT")
    local opts2 = vim.tbl_extend("force", OPTS, {
      workflows = {
        one = {
          steps = {
            { name = "only", persona = "p", instruction = "do {task}" },
          },
        },
      },
    })
    chat.run_workflow(opts2, "one go")
    eq(#calls, 3)
    assert(not calls[3].req.payload.system:find("## これまでの会話の要約\n\n", 1, true),
      "workflow must not receive the summary")
    deliver("done")
  end,

  ["gH without a block notifies"] = function()
    open()
    local messages = {}
    local orig = vim.notify
    vim.notify = function(msg, level) table.insert(messages, { msg, level }) end
    local ok, err = pcall(chat.review_block_pairs_at_cursor)
    vim.notify = orig
    if not ok then error(err) end
    eq(messages[1][1], "No code block at cursor")
    eq(messages[1][2], vim.log.levels.WARN)
  end,
}
