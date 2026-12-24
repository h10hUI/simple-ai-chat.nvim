local eq = require("helper").eq
local job = require("ai-chat.job")
local chat = require("ai-chat.chat")
local claude_md = require("ai-chat.claude_md")
local skills = require("ai-chat.skills")
local diff = require("ai-chat.diff")
local stickies = require("ai-chat.stickies")
local hooks = require("ai-chat.hooks")

-- 既定は「ファイルなし」に固定し、リポジトリ実体の .ai-chat/stickies.yaml を読まない。
-- 個別のテストは with_stickies で差し替える。
stickies.default_deps = function()
  return {
    filereadable = function() return 0 end,
    secure_read = function() return nil end,
  }
end

-- 既定は「.claude/settings.json なし」に固定し、リポジトリ実体の設定を読まない。
-- 個別のテストは with_hooks で差し替える。
hooks.default_deps = function()
  return {
    filereadable = function() return 0 end,
    secure_read = function() return nil end,
    run = function() error("hooks.run must not be called without settings") end,
  }
end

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

-- 非同期の展開が終わり、リクエストが出るまで待つ。
local function wait_request()
  assert(vim.wait(5000, function() return pending ~= nil end, 5), "no request was sent")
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

-- テスト間の独立性のため、表示中・非表示中の別なくセッションの実体を破棄する。
-- ウィンドウを閉じてバッファを削除すると、次の chat.open は新規セッションを作る。
local function discard_session()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local ft = vim.bo[vim.api.nvim_win_get_buf(win)].filetype
      if ft == "ai-chat" or ft == "ai-chat-input" then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
  for _, ft in ipairs({ "ai-chat-input", "ai-chat" }) do
    local b = find_buf(ft)
    if b then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
  end
end

local function open()
  discard_session()
  reset()
  chat.open(OPTS)
end

local function last_payload()
  return calls[#calls].req.payload
end

local function find_win(ft)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.bo[vim.api.nvim_win_get_buf(win)].filetype == ft then
      return win
    end
  end
end

local function winbar(win)
  return vim.wo[win].winbar
end

-- 出力ペインの gp キーマップをカーソル位置で実行し、入力ペインの winbar を返す。
local function gp_at(line, col)
  local out_buf = find_buf("ai-chat")
  local out_win = find_win("ai-chat")
  local input_win = find_win("ai-chat-input")
  vim.bo[out_buf].modifiable = true
  vim.api.nvim_buf_set_lines(out_buf, 0, -1, false, { line })
  vim.bo[out_buf].modifiable = false
  vim.api.nvim_set_current_win(out_win)
  vim.api.nvim_win_set_cursor(out_win, { 1, col })
  local callback
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(out_buf, "n")) do
    if m.lhs == "gp" then callback = m.callback end
  end
  assert(callback, "gp mapping not found")
  callback()
  return winbar(input_win)
end

-- 1 つのフィールドを差し替え、テスト本体が失敗しても必ず戻す。
local function with_stub(tbl, key, impl, fn)
  local orig = tbl[key]
  tbl[key] = impl
  local ok, err = pcall(fn)
  tbl[key] = orig
  if not ok then error(err) end
end

-- usage を 1 回分先に流してから完了させる（実プロセスの stderr → exit の順に合わせる）。
local function deliver_with_usage(text, usage)
  assert(pending, "no pending request")
  local rec = pending
  pending = nil
  if usage then rec.req.on_usage(vim.json.encode(usage)) end
  if text and #text > 0 then rec.req.on_text(text) end
  rec.req.on_done()
  rec.req.on_exit(0)
  flush()
  return rec
end

local function workflow_opts(defs)
  return vim.tbl_extend("force", OPTS, { workflows = defs })
end

local function block_text(path, search, replace)
  return "```lua:" .. path .. "\n<<<<<<< SEARCH\n" .. search
    .. "\n=======\n" .. replace .. "\n>>>>>>> REPLACE\n```\n"
end

local W_COMPLETE = {
  steps = {
    { name = "a", persona = "p", instruction = "A {task}" },
    { name = "b", persona = "p", instruction = "B {previous_response}", rules = {
      { marker = "APPROVE", next = "COMPLETE" },
    } },
  },
}

local W_RULES = {
  steps = {
    { name = "only", persona = "p", instruction = "do {task}", rules = {
      { marker = "APPROVE", next = "COMPLETE" },
    } },
  },
}

local W_OTHER = {
  steps = {
    { name = "other", persona = "p", instruction = "OTHER {task}", rules = {
      { marker = "OK", next = "COMPLETE" },
    } },
  },
}

local W_EDIT = {
  steps = {
    { name = "only", persona = "p", instruction = "do {task}", edits = true },
  },
}

local W_ONCE = {
  steps = {
    { name = "a", persona = "p", instruction = "A {task}" },
    { name = "b", persona = "p", instruction = "B {task}", rules = {
      { marker = "APPROVE", next = "COMPLETE" },
    } },
  },
}

local W_MAX = {
  max_steps = 1,
  steps = {
    { name = "a", persona = "p", instruction = "A {task}" },
    { name = "b", persona = "p", instruction = "B {previous_response}", rules = {
      { marker = "APPROVE", next = "COMPLETE" },
    } },
  },
}

-- 既定スティッキーの読み込みを固定内容で差し替える（実 FS と trust 確認を使わない）。
local function with_stickies(content, readable, fn)
  with_stub(stickies, "default_deps", function()
    return {
      filereadable = function() return readable == false and 0 or 1 end,
      secure_read = function() return content end,
    }
  end, fn)
end

local function hooks_settings(events)
  return vim.json.encode({ hooks = events })
end

local function command_hook(name, timeout)
  local entry = { type = "command", command = name }
  if timeout ~= nil then entry.timeout = timeout end
  return entry
end

-- フック設定の読み込みとコマンド実行を固定内容で差し替える。
local function with_hooks(content, run_fn, fn)
  with_stub(hooks, "default_deps", function()
    return {
      filereadable = function() return content == nil and 0 or 1 end,
      secure_read = function() return content end,
      run = run_fn or function() return { ok = true, stdout = "{}" } end,
    }
  end, fn)
end

-- 通知を記録し、テスト本体の失敗時も vim.notify を必ず戻す。
local function with_notify(fn)
  local messages = {}
  local orig = vim.notify
  vim.notify = function(msg, level, opts)
    table.insert(messages, {
      msg = tostring(msg),
      level = level,
      title = opts and opts.title,
    })
  end
  local ok, err = pcall(fn, messages)
  vim.notify = orig
  if not ok then error(err) end
  return messages
end

local function info_notifications(messages)
  local out = {}
  for _, m in ipairs(messages) do
    if m.level == vim.log.levels.INFO and m.title == "ai-chat" then
      table.insert(out, m)
    end
  end
  return out
end

local function error_notifications(messages)
  local out = {}
  for _, m in ipairs(messages) do
    if m.level == vim.log.levels.ERROR and m.title == "ai-chat" then
      table.insert(out, m)
    end
  end
  return out
end

-- 既定スティッキーの読み込み回数（存在確認と trust 読み込み）を数える。
local function with_stickies_counts(content, fn)
  local counts = { readable = 0, read = 0 }
  with_stub(stickies, "default_deps", function()
    return {
      filereadable = function()
        counts.readable = counts.readable + 1
        return 1
      end,
      secure_read = function()
        counts.read = counts.read + 1
        return content
      end,
    }
  end, function()
    fn(counts)
  end)
  return counts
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

  ["system guides the AI to ask the user for @tree and @grep"] = function()
    open()
    send("hello")
    local system = calls[1].req.payload.system
    assert(system:find("@tree:<dir>", 1, true), system)
    assert(system:find("@grep:<pattern>", 1, true), system)
    deliver("hi")
  end,

  ["send shows @tree results in the output pane with a header"] = function()
    open()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ "x" }, dir .. "/shown.txt")
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local ok, err = pcall(function()
      send("@tree list")
      wait_request()
      assert(out_text():find("─── @tree", 1, true), out_text())
      assert(out_text():find("shown.txt", 1, true), out_text())
      deliver("ok")
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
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

  ["configured glob limits reach send, retry text and workflow"] = function()
    open()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    for _, name in ipairs({ "a", "b" }) do
      vim.fn.writefile({ name }, dir .. "/" .. name .. ".txt")
    end
    local token = "@file:" .. dir .. "/*.txt"
    local limits = { context = { file_glob = { max_files = 1 } } }
    local opts = vim.tbl_extend("force", OPTS, limits)
    local function assert_limited()
      local messages = last_payload().messages
      local content = messages[#messages].content
      assert(content:find("[truncated: 1 file(s) omitted]", 1, true), content)
    end

    vim.api.nvim_buf_set_lines(input_buf(), 0, -1, false, { token })
    chat.send(opts)
    assert_limited()
    deliver("a1")
    chat.retry(opts, token .. " edited")
    assert_limited()
    deliver("a2")
    chat.run_workflow(vim.tbl_extend("force", workflow_opts({ w = W_ONCE }), limits), "w " .. token)
    assert_limited()
    deliver("a3")
  end,

  ["send re-expands sticky @tree on each request"] = function()
    open()
    local ctx_mod = require("ai-chat.context")
    local runs = 0
    local deps = {
      run = function(argv)
        runs = runs + 1
        if argv[1] == "git" and argv[2] == "rev-parse" then
          return { code = 0, lines = { "true" }, failed = false }
        end
        return { code = 0, lines = { "out.txt" }, failed = false }
      end,
      now_ms = function() return 0 end,
    }
    with_stub(ctx_mod, "default_deps", function() return deps end, function()
      chat.pin("@tree")
      send("first")
      deliver("a1")
      send("second")
      deliver("a2")
    end)
    local first = calls[1].req.payload.messages[#calls[1].req.payload.messages].content
    local second = calls[2].req.payload.messages[#calls[2].req.payload.messages].content
    assert(first:find("<context @tree>", 1, true), first)
    assert(second:find("<context @tree>", 1, true), second)
    eq(runs, 4)
  end,

  ["chat.pin ignores @cmd tokens"] = function()
    open()
    chat.pin("@cmd:ls")
    eq(winbar(find_win("ai-chat-input")), "📌 (none)")
    chat.pin("@tree")
    eq(winbar(find_win("ai-chat-input")), "📌 @tree")
  end,

  ["gp does not pin @cmd tokens"] = function()
    open()
    eq(gp_at("@cmd:ls", 0), "📌 (none)")
    open()
    eq(gp_at("@cmd:`ls`", 0), "📌 (none)")
  end,

  ["gp still pins @tree and @grep"] = function()
    open()
    eq(gp_at("@tree list", 0), "📌 @tree")
    open()
    eq(gp_at("@grep:foo.bar later", 0), "📌 @grep:foo.bar")
  end,

  ["gp pins only the token part of existing tokens"] = function()
    open()
    eq(gp_at("@bufについて説明して", 0), "📌 @buf")
    open()
    eq(gp_at("@bufsについて", 0), "📌 @bufs")
    open()
    eq(gp_at("@sel。", 0), "📌 @sel")
    open()
    eq(gp_at("@diagと", 0), "📌 @diag")
  end,

  ["gp keeps file globs and grep patterns intact"] = function()
    open()
    eq(gp_at("@file:lua/*.lua", 0), "📌 @file:lua/*.lua")
    open()
    eq(gp_at("@file:lua/{chat,context}.lua", 0), "📌 @file:lua/{chat,context}.lua")
    open()
    eq(gp_at("@file:$HOME/x/*.lua", 0), "📌 @file:$HOME/x/*.lua")
    open()
    eq(gp_at("@file:src/*.ts!*test*!*.d.ts を確認", 0), "📌 @file:src/*.ts!*test*!*.d.ts")
    open()
    eq(gp_at("@file:src/*.txt![^b]*!*2* を確認", 0), "📌 @file:src/*.txt![^b]*!*2*")
    open()
    eq(gp_at("@file:src/a.ts!", 0), "📌 @file:src/a.ts")
    open()
    eq(gp_at("@diag!", 0), "📌 @diag")
    open()
    eq(gp_at("@grep:foo.*", 0), "📌 @grep:foo.*")
  end,

  ["gp strips only trailing Japanese punctuation from @grep"] = function()
    open()
    eq(gp_at("@grep:テストあ", 0), "📌 @grep:テストあ")
    open()
    eq(gp_at("@grep:あ", 0), "📌 @grep:あ")
    open()
    eq(gp_at("@grep:テスト。", 0), "📌 @grep:テスト")
    open()
    eq(gp_at("@grep:テストあ。", 0), "📌 @grep:テストあ")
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
    rec.req.on_exit(1)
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

  ["normal chat system includes the skill index"] = function()
    open()
    with_stub(skills, "prompt_index", function() return "SKILL_INDEX_MARKER" end, function()
      send("hello")
    end)
    assert(last_payload().system:find("SKILL_INDEX_MARKER", 1, true), "skill index missing")
    deliver("hi")
  end,

  ["workflow steps do not receive the skill index"] = function()
    open()
    with_stub(skills, "prompt_index", function() return "SKILL_INDEX_MARKER" end, function()
      chat.run_workflow(workflow_opts({ r = W_RULES }), "r go")
    end)
    eq(#calls, 1)
    assert(not calls[1].req.payload.system:find("SKILL_INDEX_MARKER", 1, true),
      "workflow must not receive the skill index")
    deliver("ok\n[APPROVE]")
  end,

  ["skill index sits after the summary and before the user system"] = function()
    open()
    send("hello")
    deliver("a1")
    chat.compact(OPTS, "")
    deliver("SUMMARY-TEXT")
    send("/system USER_SYSTEM")
    local sys
    with_stub(skills, "prompt_index", function() return "SKILL_INDEX_MARKER" end, function()
      with_stub(claude_md, "read", function() return "CLAUDE_MD_MARKER" end, function()
        send("next")
        sys = last_payload().system
      end)
    end)
    local claude_at = sys:find("CLAUDE_MD_MARKER", 1, true)
    local summary_at = sys:find("## これまでの会話の要約\n\n", 1, true)
    local index_at = sys:find("SKILL_INDEX_MARKER", 1, true)
    local user_at = sys:find("USER_SYSTEM", 1, true)
    assert(claude_at and summary_at and index_at and user_at,
      "missing CLAUDE.md, summary, skill index, or user system")
    assert(claude_at < summary_at and summary_at < index_at and index_at < user_at,
      "expected CLAUDE.md < summary < skill index < user system")
    deliver("a2")
  end,

  ["@skill: expands the body into the user content"] = function()
    open()
    with_stub(skills, "resolve", function(name)
      eq(name, "pdf")
      return { skill = {
        key = "pdf",
        name = "PDF",
        description = "d",
        body = "SKILL_BODY",
        path = "/x/SKILL.md",
        source = "personal",
      } }
    end, function()
      send("@skill:pdf explain")
    end)
    local content = calls[1].req.payload.messages[1].content
    assert(content:find("<context @skill:pdf>", 1, true), content)
    assert(content:find("SKILL_BODY", 1, true), content)
    assert(content:find("\n\n@skill:pdf explain", 1, true), content)
    deliver("ok")
  end,

  ["unknown @skill: sends an error marker and keeps the prompt"] = function()
    open()
    with_stub(skills, "resolve", function() return { error = "unknown" } end, function()
      send("@skill:nope hello")
    end)
    local content = calls[1].req.payload.messages[1].content
    assert(content:find("[Error: unknown skill: nope]", 1, true), content)
    assert(content:find("hello", 1, true), content)
    deliver("ok")
  end,

  ["workflow task @skill: is expanded once at the start"] = function()
    open()
    local seen = {}
    with_stub(skills, "resolve", function(name)
      table.insert(seen, name)
      return { skill = {
        key = "pdf",
        name = "PDF",
        description = "d",
        body = "SKILL_BODY",
        path = "/x/SKILL.md",
        source = "personal",
      } }
    end, function()
      chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w @skill:pdf go")
    end)
    eq(seen, { "pdf" })
    assert(calls[1].req.payload.messages[1].content:find("SKILL_BODY", 1, true),
      "first step missing the skill body")
    deliver("A-out")
    eq(seen, { "pdf" })
    assert(calls[2].req.payload.messages[1].content:find("B A-out", 1, true))
    deliver("ok\n[APPROVE]")
  end,

  ["workflow system forbids asking for @cmd, @tree, and @grep"] = function()
    open()
    chat.run_workflow(workflow_opts({ r = W_RULES }), "r go")
    local system = calls[1].req.payload.system
    assert(system:find("`@cmd:`", 1, true), system)
    assert(system:find("`@tree`", 1, true), system)
    assert(system:find("`@grep:`", 1, true), system)
    deliver("ok\n[APPROVE]")
  end,

  ["workflow task @tree is expanded once at the start"] = function()
    open()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ "x" }, dir .. "/exists.txt")
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local ok, err = pcall(function()
      chat.run_workflow(workflow_opts({ w = W_ONCE }), "w @tree go")
      wait_request()
      local first = calls[1].req.payload.messages[1].content
      assert(first:find("<context @tree>", 1, true), first)
      assert(first:find("exists.txt", 1, true), first)
      -- step 間で増えたファイルは再展開されない（開始時の内容を全 step が使う）
      vim.fn.writefile({ "y" }, dir .. "/added-later.txt")
      deliver("A-out")
      local second = calls[2].req.payload.messages[1].content
      assert(second:find("exists.txt", 1, true), second)
      assert(not second:find("added-later.txt", 1, true), second)
      deliver("ok\n[APPROVE]")
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
  end,

  ["no @skill: token means no skill body in the payload"] = function()
    open()
    send("hello")
    assert(not last_payload().messages[1].content:find("<context @skill:", 1, true),
      "skill body must not be added without a token")
    deliver("hi")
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

  ["HUD: live winbar follows the step, then holds the COMPLETE result"] = function()
    open()
    local outwin = find_win("ai-chat")
    chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
    assert(winbar(outwin):find("▶ w · a · 1/10 · ", 1, true), winbar(outwin))
    deliver("A-out")
    eq(#calls, 2)
    assert(winbar(outwin):find("▶ w · b · 2/10 · ", 1, true), winbar(outwin))
    deliver("ok\n[APPROVE]")
    assert(winbar(outwin):find("✓ COMPLETE · 2 steps · 00:", 1, true), winbar(outwin))
  end,

  ["HUD: output winbar is independent from the input winbar"] = function()
    open()
    local inwin = find_win("ai-chat-input")
    local outwin = find_win("ai-chat")
    chat.pin("@buf")
    assert(winbar(inwin):find("@buf", 1, true), "input winbar should show stickies")
    chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
    deliver("A-out")
    deliver("ok\n[APPROVE]")
    assert(winbar(outwin):find("✓ COMPLETE", 1, true), winbar(outwin))
    assert(winbar(inwin):find("@buf", 1, true), "input winbar must not be overwritten")
  end,

  ["HUD: the step chain is printed at start"] = function()
    open()
    chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
    assert(out_text():find("a → b (APPROVE→COMPLETE)", 1, true))
    deliver("A-out")
    deliver("ok\n[APPROVE]")
  end,

  ["HUD: hidden output pane gets the held HUD back on re-display"] = function()
    open()
    chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
    deliver("A-out")
    deliver("ok\n[APPROVE]")
    local outbuf = find_buf("ai-chat")
    local outwin = find_win("ai-chat")
    local expected = winbar(outwin)
    assert(expected:find("✓ COMPLETE", 1, true), expected)

    vim.api.nvim_win_close(outwin, true)
    vim.cmd("sbuffer " .. outbuf)
    flush()
    local newwin
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == outbuf then
        newwin = win
      end
    end
    assert(newwin, "output buffer was not re-displayed")
    eq(winbar(newwin), expected)
    pcall(vim.api.nvim_win_close, newwin, true)
  end,

  ["HUD: retained through a normal send and cleared by /clear"] = function()
    open()
    chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
    deliver("A-out")
    deliver("ok\n[APPROVE]")
    local outwin = find_win("ai-chat")
    local held = winbar(outwin)
    assert(held:find("✓ COMPLETE", 1, true), held)

    send("hello")
    deliver("hi")
    eq(winbar(find_win("ai-chat")), held)

    send("/clear")
    eq(winbar(find_win("ai-chat")), "")
  end,

  ["summary: COMPLETE with zero candidates says so and opens no diff"] = function()
    open()
    local shown = {}
    with_stub(diff, "show_diff_for_block", function(block) table.insert(shown, block) end, function()
      chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
      deliver("A-out")
      deliver("ok\n[APPROVE]")
    end)
    assert(out_text():find("--- workflow: COMPLETE (2 steps) ---", 1, true))
    assert(out_text():find("gA で確認できる変更ブロックはありません。", 1, true))
    eq(#shown, 0)
  end,

  ["summary: a stale block from normal chat is not a candidate without an edits step"] = function()
    open()
    send("hi")
    deliver(block_text("lua/old.lua", "old", "new"))
    local shown = {}
    with_stub(diff, "show_diff_for_block", function(block) table.insert(shown, block) end, function()
      chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
      deliver("A-out")
      deliver("ok\n[APPROVE]")
    end)
    assert(out_text():find("適用候補: 0 ブロック", 1, true), out_text())
    assert(out_text():find("gA で確認できる変更ブロックはありません。", 1, true))
    eq(#shown, 0)
  end,

  ["summary: an abort before any edits step has no candidates"] = function()
    open()
    send("hi")
    deliver(block_text("lua/old.lua", "old", "new"))
    local shown = {}
    with_stub(diff, "show_diff_for_block", function(block) table.insert(shown, block) end, function()
      chat.run_workflow(workflow_opts({ r = W_RULES }), "r go")
      deliver("bad")
    end)
    assert(out_text():find("適用候補: 0 ブロック", 1, true), out_text())
    eq(#shown, 0)
  end,

  ["summary: a stale block stays out of candidates after a send and resume"] = function()
    open()
    local opts2 = workflow_opts({ r = W_RULES })
    send("hi")
    deliver(block_text("lua/old.lua", "old", "new"))
    local shown = {}
    with_stub(diff, "show_diff_for_block", function(block) table.insert(shown, block) end, function()
      chat.run_workflow(opts2, "r go")
      deliver("bad")
      send("hello again")
      deliver("hi again")
      chat.resume_workflow(opts2)
      deliver("ok\n[APPROVE]")
    end)
    assert(out_text():find("適用候補: 0 ブロック", 1, true), out_text())
    eq(#shown, 0)
  end,

  ["summary: an edits step still yields its own block after a stale one"] = function()
    open()
    send("hi")
    deliver(block_text("lua/old.lua", "old", "new"))
    local shown = {}
    with_stub(diff, "show_diff_for_block", function(block) table.insert(shown, block) end, function()
      chat.run_workflow(workflow_opts({ e = W_EDIT }), "e go")
      deliver(block_text("lua/target.lua", "old", "new"))
    end)
    assert(out_text():find("適用候補: 1 ブロック", 1, true), out_text())
    eq(#shown, 1)
    eq(shown[1].path, "lua/target.lua")
  end,

  ["auto diff: opens the gA queue when finishing in a chat pane"] = function()
    open()
    local shown = {}
    with_stub(diff, "show_diff_for_block", function(block) table.insert(shown, block) end, function()
      chat.run_workflow(workflow_opts({ e = W_EDIT }), "e go")
      deliver(block_text("lua/target.lua", "old", "new"))
    end)
    eq(#shown, 1)
    eq(shown[1].path, "lua/target.lua")
  end,

  ["auto diff: outside the chat panes it only notifies and mentions gA"] = function()
    open()
    local shown, notified = {}, {}
    with_stub(diff, "show_diff_for_block", function(block) table.insert(shown, block) end, function()
      with_stub(vim, "notify", function(msg) table.insert(notified, tostring(msg)) end, function()
        chat.run_workflow(workflow_opts({ e = W_EDIT }), "e go")
        vim.cmd("vnew")
        local other = vim.api.nvim_get_current_win()
        deliver(block_text("lua/target.lua", "old", "new"))
        pcall(vim.api.nvim_win_close, other, true)
      end)
    end)
    eq(#shown, 0)
    local mentions = false
    for _, msg in ipairs(notified) do
      if msg:find("Use gA", 1, true) then mentions = true end
    end
    assert(mentions, "notify should point at gA")
  end,

  ["resume: R is buffer-local to the output buffer"] = function()
    open()
    local outbuf = find_buf("ai-chat")
    local m = vim.api.nvim_buf_call(outbuf, function()
      return vim.fn.maparg("R", "n", false, true)
    end)
    eq(m.buffer, 1)
    eq(m.desc, "ai-chat: resume aborted workflow")
    local other = vim.api.nvim_create_buf(false, true)
    local m2 = vim.api.nvim_buf_call(other, function()
      return vim.fn.maparg("R", "n", false, true)
    end)
    pcall(vim.api.nvim_buf_delete, other, { force = true })
    eq(m2.buffer, nil)
  end,

  ["resume: with no held state it only notifies"] = function()
    open()
    local msgs = {}
    with_stub(vim, "notify", function(msg) table.insert(msgs, tostring(msg)) end, function()
      chat.resume_workflow(OPTS)
    end)
    eq(#calls, 0)
    eq(msgs[1], "No aborted workflow to resume")
  end,

  ["resume: retries the failed step with (再開) and pre-failure instruction"] = function()
    open()
    chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
    deliver("A-out")
    deliver("bad")
    eq(#calls, 2)
    chat.resume_workflow(workflow_opts({ w = W_COMPLETE }))
    eq(#calls, 3)
    assert(calls[3].req.payload.messages[1].content:find("B A-out", 1, true))
    assert(out_text():find("(再開)", 1, true))
    deliver("ok\n[APPROVE]")
    assert(out_text():find("--- workflow: COMPLETE (2 steps) ---", 1, true))
  end,

  ["resume: does not re-expand context, re-read, or re-validate"] = function()
    open()
    local wf = require("ai-chat.workflow")
    local ctx_mod = require("ai-chat.context")
    local rc, vc, cc = 0, 0, 0
    local orig_resolve, orig_validate = wf.resolve, wf.validate
    local orig_build = ctx_mod.build_user_content
    wf.resolve = function(o) rc = rc + 1; return orig_resolve(o) end
    wf.validate = function(d) vc = vc + 1; return orig_validate(d) end
    ctx_mod.build_user_content = function(...) cc = cc + 1; return orig_build(...) end
    local opts2 = workflow_opts({ w = W_COMPLETE })
    local ok, err = pcall(function()
      chat.run_workflow(opts2, "w go")
      deliver("A-out")
      deliver("bad")
      eq({ rc, vc, cc }, { 1, 1, 1 })
      chat.resume_workflow(opts2)
      eq({ rc, vc, cc }, { 1, 1, 1 })
      deliver("ok\n[APPROVE]")
    end)
    wf.resolve, wf.validate = orig_resolve, orig_validate
    ctx_mod.build_user_content = orig_build
    if not ok then error(err) end
  end,

  ["resume: apiError and userStop retry the same step"] = function()
    open()
    local opts2 = workflow_opts({ r = W_RULES })

    chat.run_workflow(opts2, "r go")
    with_stub(vim, "notify", function() end, function()
      local rec = pending
      pending = nil
      rec.req.on_error("boom")
      rec.req.on_exit(1)
      flush()
    end)
    eq(#calls, 1)
    chat.resume_workflow(opts2)
    eq(#calls, 2)
    assert(out_text():find("(再開)", 1, true))
    deliver("ok\n[APPROVE]")

    chat.run_workflow(opts2, "r go")
    chat.stop_job()
    local rec = pending
    pending = nil
    rec.req.on_error("x")
    rec.req.on_exit(1)
    flush()
    chat.resume_workflow(opts2)
    eq(#calls, 4)
    deliver("ok\n[APPROVE]")
  end,

  ["resume: max_steps asks for a new limit and runs the next step as new"] = function()
    open()
    local opts2 = workflow_opts({ m = W_MAX })
    chat.run_workflow(opts2, "m go")
    deliver("A-out")
    eq(#calls, 1)

    local inputs = {}
    with_stub(vim.ui, "input", function(input_opts, cb)
      table.insert(inputs, input_opts)
      cb("5")
    end, function()
      chat.resume_workflow(opts2)
    end)
    eq(#inputs, 1)
    eq(inputs[1].default, "11")
    eq(#calls, 2)
    assert(calls[2].req.payload.messages[1].content:find("B A-out", 1, true))
    assert(out_text():find("### [2/5] b", 1, true))
    assert(not out_text():find("(再開)", 1, true), "max_steps resume must not say (再開)")
    deliver("ok\n[APPROVE]")
    assert(out_text():find("--- workflow: COMPLETE (2 steps) ---", 1, true))
  end,

  ["resume: empty, cancelled, or invalid max steps keeps the abort state"] = function()
    open()
    local opts2 = workflow_opts({ m = W_MAX })
    chat.run_workflow(opts2, "m go")
    deliver("A-out")
    eq(#calls, 1)

    local answers = { "", nil, "abc", "0" }
    for _, ans in ipairs(answers) do
      with_stub(vim.ui, "input", function(_, cb) cb(ans) end, function()
        with_stub(vim, "notify", function() end, function()
          chat.resume_workflow(opts2)
        end)
      end)
      eq(#calls, 1)
    end

    with_stub(vim.ui, "input", function(_, cb) cb("5") end, function()
      chat.resume_workflow(opts2)
    end)
    eq(#calls, 2)
    deliver("ok\n[APPROVE]")
  end,

  ["resume: a new completed workflow discards the old resume"] = function()
    open()
    local opts2 = workflow_opts({ r = W_RULES, w = W_COMPLETE })
    chat.run_workflow(opts2, "r go")
    deliver("bad")
    chat.run_workflow(opts2, "w go")
    deliver("A-out")
    deliver("ok\n[APPROVE]")
    eq(#calls, 3)

    local msgs = {}
    with_stub(vim, "notify", function(msg) table.insert(msgs, tostring(msg)) end, function()
      chat.resume_workflow(opts2)
    end)
    eq(#calls, 3)
    eq(msgs[1], "No aborted workflow to resume")
  end,

  ["resume: a later ABORT replaces the previous resume"] = function()
    open()
    local opts2 = workflow_opts({ r = W_RULES, o = W_OTHER })
    chat.run_workflow(opts2, "r go")
    deliver("bad")
    chat.run_workflow(opts2, "o go2")
    deliver("bad")
    eq(#calls, 2)
    chat.resume_workflow(opts2)
    eq(#calls, 3)
    assert(calls[3].req.payload.messages[1].content:find("OTHER go2", 1, true))
    deliver("ok\n[OK]")
  end,

  ["resume: a normal send keeps it, /clear discards it"] = function()
    open()
    local opts2 = workflow_opts({ r = W_RULES })
    chat.run_workflow(opts2, "r go")
    deliver("bad")
    send("hello")
    deliver("hi")
    chat.resume_workflow(opts2)
    eq(#calls, 3)
    deliver("ok\n[APPROVE]")

    chat.run_workflow(opts2, "r go")
    deliver("bad")
    local before = #calls
    send("/clear")
    local msgs = {}
    with_stub(vim, "notify", function(msg) table.insert(msgs, tostring(msg)) end, function()
      chat.resume_workflow(opts2)
    end)
    eq(#calls, before)
    eq(msgs[1], "No aborted workflow to resume")
  end,

  ["resume: /quit discards the resume state"] = function()
    open()
    chat.run_workflow(workflow_opts({ r = W_RULES }), "r go")
    deliver("bad")
    send("/quit")
    open()
    local msgs = {}
    with_stub(vim, "notify", function(msg) table.insert(msgs, tostring(msg)) end, function()
      chat.resume_workflow(OPTS)
    end)
    eq(#calls, 0)
    eq(msgs[1], "No aborted workflow to resume")
  end,

  ["resume: sends are rejected while it is running"] = function()
    open()
    local opts2 = workflow_opts({ r = W_RULES })
    chat.run_workflow(opts2, "r go")
    deliver("bad")
    chat.resume_workflow(opts2)
    local n = #calls
    vim.api.nvim_buf_set_lines(input_buf(), 0, -1, false, { "x" })
    chat.send(OPTS)
    eq(#calls, n)
    deliver("ok\n[APPROVE]")
  end,

  ["resume: usage accumulates across the abort into the final summary"] = function()
    open()
    local opts2 = workflow_opts({ u = W_RULES })
    chat.run_workflow(opts2, "u go")
    deliver_with_usage("bad", { input_tokens = 10, output_tokens = 2 })
    local outwin = find_win("ai-chat")
    assert(winbar(outwin):find("✗ ABORT", 1, true), winbar(outwin))

    chat.resume_workflow(opts2)
    assert(winbar(outwin):find("usage input=10 output=2", 1, true), winbar(outwin))
    deliver_with_usage("ok\n[APPROVE]", { input_tokens = 5, output_tokens = 1 })
    assert(out_text():find("usage: input=15 output=3", 1, true))
  end,

  ["open applies default stickies from the project file"] = function()
    with_stickies("stickies:\n  - \"@buf\"\n", true, function()
      open()
      eq(winbar(find_win("ai-chat-input")), "📌 @buf")
      send("hello")
      assert(last_payload().messages[1].content:find("<context @buf>", 1, true))
      deliver("hi")
    end)
  end,

  ["open applies default stickies in file order without duplicates"] = function()
    with_stickies("stickies:\n  - @file:a\n  - @buf\n  - @file:a\n", true, function()
      open()
      eq(winbar(find_win("ai-chat-input")), "📌 @file:a @buf")
    end)
  end,

  ["trust denial opens the chat with a warning and no stickies"] = function()
    with_stickies(nil, true, function()
      open()
      eq(winbar(find_win("ai-chat-input")), "📌 (none)")
      assert(out_text():find("[info] .ai-chat/stickies.yaml: not trusted (run :trust in the file to enable)", 1, true), out_text())
    end)
  end,

  ["malformed default stickies are ignored with a warning"] = function()
    with_stickies("stickies: [\"@buf\"]", true, function()
      open()
      eq(winbar(find_win("ai-chat-input")), "📌 (none)")
      assert(out_text():find("unsupported YAML syntax", 1, true), out_text())
    end)
  end,

  ["default stickies skip invalid tokens and keep valid ones"] = function()
    local content = table.concat({
      "stickies:",
      "  - \"@cmd:git diff\"",
      "  - \"@file:\"",
      "  - \"@bogus\"",
      "  - \"@buf\"",
      "",
    }, "\n")
    with_stickies(content, true, function()
      open()
      eq(winbar(find_win("ai-chat-input")), "📌 @buf")
      local text = out_text()
      assert(text:find("[ERROR] @cmd cannot be pinned", 1, true), text)
      assert(text:find("[ERROR] invalid sticky token: @file:", 1, true), text)
      assert(text:find("[ERROR] invalid sticky token: @bogus", 1, true), text)
    end)
  end,

  ["@sel default sticky warns when opened without a selection"] = function()
    with_stickies("stickies:\n  - \"@sel\"\n  - \"@buf\"\n", true, function()
      open()
      assert(out_text():find(stickies.SEL_WARNING, 1, true), out_text())
      eq(winbar(find_win("ai-chat-input")), "📌 @sel @buf")
    end)
  end,

  ["@sel default sticky does not warn when opened with a selection"] = function()
    with_stickies("stickies:\n  - \"@sel\"\n", true, function()
      discard_session()
      reset()
      chat.open_with_sel(OPTS, { path = "a.lua", ft = "lua", body = "x" })
      eq(out_text():find(stickies.SEL_WARNING, 1, true), nil)
    end)
  end,

  ["no @sel warning without the sticky"] = function()
    with_stickies("stickies:\n  - \"@buf\"\n", true, function()
      open()
      eq(out_text():find("no selection", 1, true), nil)
    end)
  end,

  ["absent default stickies add no warning"] = function()
    with_stickies(nil, false, function()
      open()
      eq(winbar(find_win("ai-chat-input")), "📌 (none)")
      eq(out_text():find("stickies.yaml", 1, true), nil)
    end)
  end,

  ["default stickies are session-only and restored on reopen"] = function()
    with_stickies("stickies:\n  - \"@buf\"\n", true, function()
      open()
      chat.pin("@tree")
      eq(winbar(find_win("ai-chat-input")), "📌 @buf @tree")
      send("/unpin")
      eq(winbar(find_win("ai-chat-input")), "📌 (none)")
      open()
      eq(winbar(find_win("ai-chat-input")), "📌 @buf")
    end)
  end,

  ["/clear keeps default stickies"] = function()
    with_stickies("stickies:\n  - \"@buf\"\n", true, function()
      open()
      send("/clear")
      eq(winbar(find_win("ai-chat-input")), "📌 @buf")
    end)
  end,

  ["workflow applies default stickies once at the start"] = function()
    with_stickies("stickies:\n  - \"@buf\"\n", true, function()
      open()
      chat.run_workflow(workflow_opts({ w = W_ONCE }), "w hello")
      assert(calls[1].req.payload.messages[1].content:find("<context @buf>", 1, true))
      deliver("A-out")
      assert(calls[2].req.payload.messages[1].content:find("<context @buf>", 1, true))
      deliver("ok\n[APPROVE]")
    end)
  end,

  ["normal chat runs UserPromptSubmit before sending and Stop after completion"] = function()
    local seen = {}
    local stop_transcript
    local run = function(spec)
      local stdin = vim.json.decode(spec.stdin)
      table.insert(seen, {
        command = spec.command,
        stdin = stdin,
        cwd = spec.cwd,
        timeout_ms = spec.timeout_ms,
      })
      if stdin.prompt then
        return {
          ok = true,
          stdout = vim.json.encode({
            hookSpecificOutput = { additionalContext = "CTX" },
          }),
        }
      end
      stop_transcript = vim.fn.readfile(stdin.transcript_path)
      return { ok = true, stdout = "{}" }
    end
    local content = hooks_settings({
      UserPromptSubmit = {
        { matcher = "never-matches", hooks = { command_hook("prompt-hook", 2) } },
      },
      Stop = {
        { hooks = { command_hook("stop-hook") } },
      },
    })
    with_hooks(content, run, function()
      open()
      send("hello")
      eq(#seen, 1)
      eq(seen[1].command, "prompt-hook")
      eq(seen[1].stdin, { prompt = "hello" })
      eq(seen[1].timeout_ms, 2000)
      eq(seen[1].cwd, vim.fn.getcwd())
      local payload = last_payload()
      eq(payload.messages, { { role = "user", content = "hello\n\nCTX" } })
      assert(not payload.system:find("CTX", 1, true), "context must not enter system")
      assert(out_text():find("[HOOK] UserPromptSubmit: CTX", 1, true), out_text())

      deliver("answer")
      eq(#seen, 2)
      eq(seen[2].command, "stop-hook")
      eq(seen[2].timeout_ms, 10000)
      eq(seen[2].stdin.stop_hook_active, false)
      assert(seen[2].stdin.transcript_path)
      eq(#stop_transcript, 2)
      local first = vim.json.decode(stop_transcript[1])
      local second = vim.json.decode(stop_transcript[2])
      eq(first.type, "user")
      eq(first.message.content, "hello\n\nCTX")
      eq(second.type, "assistant")
      eq(second.message.content, { { type = "text", text = "answer" } })
      eq(vim.fn.filereadable(seen[2].stdin.transcript_path), 0)
    end)
  end,

  ["normal chat runs command hooks in declaration order and skips other types"] = function()
    local seen = {}
    local run = function(spec)
      local stdin = vim.json.decode(spec.stdin)
      table.insert(seen, spec.command)
      if stdin.prompt and spec.command == "p2" then
        return {
          ok = true,
          stdout = vim.json.encode({
            hookSpecificOutput = { additionalContext = "SECOND" },
          }),
        }
      end
      return { ok = true, stdout = "{}" }
    end
    local content = hooks_settings({
      UserPromptSubmit = {
        {
          matcher = ".*",
          hooks = {
            { type = "prompt", prompt = "skipped" },
            command_hook("p1"),
          },
        },
        {
          matcher = "different-matcher",
          hooks = { command_hook("p2") },
        },
      },
      Stop = {
        { hooks = { command_hook("s1") } },
        { hooks = { command_hook("s2") } },
      },
    })
    with_hooks(content, run, function()
      open()
      send("hello")
      eq(seen, { "p1", "p2" })
      eq(last_payload().messages, { { role = "user", content = "hello\n\nSECOND" } })
      deliver("answer")
      eq(seen, { "p1", "p2", "s1", "s2" })
    end)
  end,

  ["UserPromptSubmit without additionalContext keeps the message unchanged"] = function()
    local content = hooks_settings({
      UserPromptSubmit = { { hooks = { command_hook("p1") } } },
    })
    with_hooks(content, function() return { ok = true, stdout = "{}" } end, function()
      open()
      send("hello")
      eq(last_payload().messages, { { role = "user", content = "hello" } })
      assert(not out_text():find("[HOOK] UserPromptSubmit:", 1, true), out_text())
      deliver("answer")
    end)
  end,

  ["UserPromptSubmit failure continues later commands and sends the original prompt"] = function()
    local seen = {}
    local content = hooks_settings({
      UserPromptSubmit = {
        { hooks = { command_hook("f1"), command_hook("f2") } },
      },
    })
    with_hooks(content, function(spec)
      local stdin = vim.json.decode(spec.stdin)
      table.insert(seen, spec.command)
      if stdin.prompt and spec.command == "f1" then
        return { ok = false, reason = "exit code 2" }
      end
      if stdin.prompt then
        return {
          ok = true,
          stdout = vim.json.encode({
            hookSpecificOutput = { additionalContext = "LATE" },
          }),
        }
      end
      return { ok = true, stdout = "{}" }
    end, function()
      open()
      send("hello")
      eq(seen, { "f1", "f2" })
      eq(last_payload().messages, { { role = "user", content = "hello" } })
      assert(out_text():find("[ERROR] hook UserPromptSubmit: exit code 2", 1, true), out_text())
      deliver("answer")
      assert(out_text():find("answer", 1, true), out_text())
    end)
  end,

  ["untrusted settings show an info line and skip hooks"] = function()
    local run_calls = 0
    with_stub(hooks, "default_deps", function()
      return {
        filereadable = function() return 1 end,
        secure_read = function() return nil end,
        run = function()
          run_calls = run_calls + 1
          return { ok = true, stdout = "{}" }
        end,
      }
    end, function()
      open()
      send("hello")
      eq(run_calls, 0)
      assert(out_text():find("[info]", 1, true), out_text())
      assert(out_text():find(".claude/settings.json", 1, true), out_text())
      eq(last_payload().messages, { { role = "user", content = "hello" } })
      deliver("answer")
      eq(run_calls, 0)
    end)
  end,

  ["invalid settings show an error line and skip hooks"] = function()
    local invalid_contents = {
      "not json",
      hooks_settings({ Stop = "not-a-list" }),
    }
    for _, content in ipairs(invalid_contents) do
      local run_calls = 0
      with_hooks(content, function()
        run_calls = run_calls + 1
        return { ok = true, stdout = "{}" }
      end, function()
        open()
        send("hello")
        eq(run_calls, 0)
        assert(out_text():find("[ERROR]", 1, true), out_text())
        assert(out_text():find(".claude/settings.json", 1, true), out_text())
        eq(last_payload().messages, { { role = "user", content = "hello" } })
        deliver("answer")
        eq(run_calls, 0)
      end)
    end
  end,

  ["absent settings show no notice and skip hooks"] = function()
    with_hooks(nil, function() error("must not run") end, function()
      open()
      send("hello")
      local text = out_text()
      assert(not text:find("[info]", 1, true), text)
      assert(not text:find("[ERROR]", 1, true), text)
      eq(last_payload().messages, { { role = "user", content = "hello" } })
      deliver("answer")
    end)
  end,

  ["settings.json is re-read on every send"] = function()
    local content = hooks_settings({})
    local reads = 0
    local runs = {}
    with_stub(hooks, "default_deps", function()
      return {
        filereadable = function()
          reads = reads + 1
          return 1
        end,
        secure_read = function() return content end,
        run = function(spec)
          local stdin = vim.json.decode(spec.stdin)
          if stdin.prompt then table.insert(runs, spec.command) end
          return { ok = true, stdout = "{}" }
        end,
      }
    end, function()
      open()
      send("first")
      eq(reads, 1)
      eq(runs, {})
      deliver("a1")

      content = hooks_settings({
        UserPromptSubmit = { { hooks = { command_hook("after-change") } } },
      })
      send("second")
      eq(reads, 2)
      eq(runs, { "after-change" })
      deliver("a2")
    end)
  end,

  ["Stop block resends once and ignores a second block"] = function()
    local run_calls = {}
    local stop_inputs = {}
    local stop_transcripts = {}
    local stop_count = 0
    local replies = {
      { decision = "block", reason = "fix it" },
      { decision = "block", reason = "still bad" },
    }
    local run = function(spec)
      local stdin = vim.json.decode(spec.stdin)
      if stdin.prompt then
        table.insert(run_calls, spec.command)
        return { ok = true, stdout = "{}" }
      end
      table.insert(run_calls, spec.command)
      stop_count = stop_count + 1
      table.insert(stop_inputs, stdin)
      table.insert(stop_transcripts, vim.fn.readfile(stdin.transcript_path))
      return { ok = true, stdout = vim.json.encode(replies[stop_count] or {}) }
    end
    local content = hooks_settings({
      UserPromptSubmit = { { hooks = { command_hook("p1") } } },
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_hooks(content, run, function()
      open()
      send("hello")
      eq(#calls, 1)
      deliver("first answer")
      -- block で 1 回だけ再送される
      eq(#calls, 2)
      eq(run_calls, { "p1", "s1" })
      eq(stop_inputs[1].stop_hook_active, false)
      local text = out_text()
      assert(text:find("first answer", 1, true), text)
      assert(text:find("[HOOK] Stop: fix it, retrying", 1, true), text)
      eq(last_payload().messages, {
        { role = "user", content = "hello" },
        { role = "assistant", content = "first answer" },
        { role = "user", content = "fix it" },
      })
      eq(#stop_transcripts[1], 2)

      deliver("second answer")
      eq(#calls, 2)
      -- 再送で UserPromptSubmit は再実行せず、Stop だけが stop_hook_active=true で再実行される
      eq(run_calls, { "p1", "s1", "s1" })
      eq(stop_inputs[2].stop_hook_active, true)
      eq(#stop_transcripts[2], 4)
      local second_user = vim.json.decode(stop_transcripts[2][3])
      local second_assistant = vim.json.decode(stop_transcripts[2][4])
      eq(second_user.message.content, "fix it")
      eq(second_assistant.message.content, { { type = "text", text = "second answer" } })
      text = out_text()
      assert(text:find("second answer", 1, true), text)
      local _, marker_count = text:gsub("%[HOOK%] Stop:", "")
      eq(marker_count, 1)
    end)
  end,

  ["Stop resend failure removes the appended reason from history"] = function()
    local run = function(spec)
      local stdin = vim.json.decode(spec.stdin)
      if stdin.prompt then return { ok = true, stdout = "{}" } end
      return { ok = true, stdout = vim.json.encode({ decision = "block", reason = "fix it" }) }
    end
    local content = hooks_settings({
      UserPromptSubmit = { { hooks = { command_hook("p1") } } },
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_hooks(content, run, function()
      open()
      send("hello")
      deliver("first answer")
      eq(#calls, 2)
      local rec = pending
      pending = nil
      rec.req.on_error("boom")
      rec.req.on_exit(1)
      flush()
      -- 再送が失敗しても user が連続しない
      send("next")
      eq(last_payload().messages, {
        { role = "user", content = "hello" },
        { role = "assistant", content = "first answer" },
        { role = "user", content = "next" },
      })
    end)
  end,

  ["Stop allow completes without resending or showing a marker"] = function()
    local stop_calls = 0
    local content = hooks_settings({
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_hooks(content, function(spec)
      local stdin = vim.json.decode(spec.stdin)
      if stdin.prompt then return { ok = true, stdout = "{}" } end
      stop_calls = stop_calls + 1
      return { ok = true, stdout = "{}" }
    end, function()
      open()
      send("hello")
      deliver("answer")
      eq(stop_calls, 1)
      eq(#calls, 1)
      local text = out_text()
      assert(text:find("answer", 1, true), text)
      assert(not text:find("[HOOK] Stop:", 1, true), text)
    end)
  end,

  ["Stop failure shows an error and completes without blocking"] = function()
    local content = hooks_settings({
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_hooks(content, function(spec)
      local stdin = vim.json.decode(spec.stdin)
      if stdin.prompt then return { ok = true, stdout = "{}" } end
      return { ok = false, reason = "exit code 1" }
    end, function()
      open()
      send("hello")
      deliver("answer")
      eq(#calls, 1)
      local text = out_text()
      assert(text:find("[ERROR] hook Stop: exit code 1", 1, true), text)
      assert(text:find("answer", 1, true), text)
    end)
  end,

  ["Stop does not run when the response is interrupted"] = function()
    local run_calls = 0
    local content = hooks_settings({
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_hooks(content, function()
      run_calls = run_calls + 1
      return { ok = true, stdout = "{}" }
    end, function()
      open()
      send("hello")
      local rec = pending
      pending = nil
      chat.stop_job()
      rec.req.on_exit(1)
      flush()
      eq(run_calls, 0)
    end)
  end,

  ["Stop does not run when the response ends with an error"] = function()
    local run_calls = 0
    local content = hooks_settings({
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_hooks(content, function()
      run_calls = run_calls + 1
      return { ok = true, stdout = "{}" }
    end, function()
      open()
      send("hello")
      local rec = pending
      pending = nil
      local orig = vim.notify
      vim.notify = function() end
      rec.req.on_error("boom")
      rec.req.on_exit(1)
      flush()
      vim.notify = orig
      eq(run_calls, 0)
    end)
  end,

  ["/retry does not load or execute hooks"] = function()
    open()
    send("hello")
    deliver("a1")
    local loads, runs = 0, 0
    local content = hooks_settings({
      UserPromptSubmit = { { hooks = { command_hook("p1") } } },
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_stub(hooks, "default_deps", function()
      return {
        filereadable = function()
          loads = loads + 1
          return 1
        end,
        secure_read = function() return content end,
        run = function()
          runs = runs + 1
          return { ok = true, stdout = "{}" }
        end,
      }
    end, function()
      send("/retry")
      eq(#calls, 2)
      eq(loads, 0)
      eq(runs, 0)
      deliver("retry answer")
      eq(loads, 0)
      eq(runs, 0)

      send("/retry edited")
      eq(#calls, 3)
      eq(loads, 0)
      eq(runs, 0)
      deliver("edited answer")
      eq(runs, 0)
    end)
  end,

  ["/workflow steps do not load or execute hooks"] = function()
    local loads, runs = 0, 0
    local content = hooks_settings({
      UserPromptSubmit = { { hooks = { command_hook("p1") } } },
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_stub(hooks, "default_deps", function()
      return {
        filereadable = function()
          loads = loads + 1
          return 1
        end,
        secure_read = function() return content end,
        run = function()
          runs = runs + 1
          return { ok = true, stdout = "{}" }
        end,
      }
    end, function()
      open()
      chat.run_workflow(workflow_opts({ r = W_RULES }), "r go")
      eq(#calls, 1)
      eq(loads, 0)
      eq(runs, 0)
      deliver("ok\n[APPROVE]")
      eq(loads, 0)
      eq(runs, 0)
    end)
  end,

  ["/compact does not load or execute hooks"] = function()
    open()
    send("hello")
    deliver("a1")
    local loads, runs = 0, 0
    local content = hooks_settings({
      UserPromptSubmit = { { hooks = { command_hook("p1") } } },
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_stub(hooks, "default_deps", function()
      return {
        filereadable = function()
          loads = loads + 1
          return 1
        end,
        secure_read = function() return content end,
        run = function()
          runs = runs + 1
          return { ok = true, stdout = "{}" }
        end,
      }
    end, function()
      send("/compact")
      eq(#calls, 2)
      eq(loads, 0)
      eq(runs, 0)
      deliver("SUMMARY")
      eq(loads, 0)
      eq(runs, 0)
    end)
  end,

  ["hide: keeps buffers and state; restore reattaches the same session"] = function()
    open()
    chat.pin("@buf")
    send("hello")
    deliver("hi there")
    send("/system CUSTOM SYSTEM")
    send("/model override-model")
    send("second")
    deliver("two")
    send("/compact")
    deliver("SUMMARY-ONE")
    send("after")
    deliver("ok-after")

    local wopts = workflow_opts({ r = W_RULES })
    chat.run_workflow(wopts, "r go")
    deliver("bad")

    local in_buf, out_buf = input_buf(), find_buf("ai-chat")
    eq(winbar(find_win("ai-chat-input")), "📌 @buf")
    assert(winbar(find_win("ai-chat")):find("✗ ABORT", 1, true), winbar(find_win("ai-chat")))
    vim.api.nvim_buf_set_lines(in_buf, 0, -1, false, { "draft text" })

    chat.close()
    eq(find_win("ai-chat"), nil)
    eq(find_win("ai-chat-input"), nil)
    assert(vim.api.nvim_buf_is_valid(in_buf), "input buffer must survive hide")
    assert(vim.api.nvim_buf_is_valid(out_buf), "output buffer must survive hide")

    chat.open(OPTS)
    local input_win = find_win("ai-chat-input")
    local output_win = find_win("ai-chat")
    assert(input_win and output_win, "chat windows must be restored")
    eq(vim.api.nvim_win_get_buf(input_win), in_buf)
    eq(vim.api.nvim_win_get_buf(output_win), out_buf)
    eq(vim.api.nvim_get_current_win(), input_win)
    eq(input_text(), "draft text")
    eq(winbar(input_win), "📌 @buf")
    assert(winbar(output_win):find("✗ ABORT", 1, true), winbar(output_win))

    chat.history_prev()
    eq(input_text(), "after")

    local before_calls = #calls
    vim.api.nvim_buf_set_lines(in_buf, 0, -1, false, { "next" })
    chat.send(OPTS)
    eq(#calls, before_calls + 1)
    local payload = last_payload()
    eq(payload.model, "override-model")
    assert(payload.system:find("CUSTOM SYSTEM", 1, true), payload.system)
    assert(payload.system:find("SUMMARY-ONE", 1, true), payload.system)
    eq(payload.messages[1].role, "user")
    assert(payload.messages[1].content:find("after", 1, true), payload.messages[1].content)
    eq(payload.messages[2].role, "assistant")
    eq(payload.messages[2].content, "ok-after")
    eq(payload.messages[#payload.messages].role, "user")
    assert(payload.messages[#payload.messages].content:find("next", 1, true))
    deliver("done")

    local before_resume = #calls
    chat.resume_workflow(wopts)
    eq(#calls, before_resume + 1)
    deliver("ok\n[APPROVE]")
  end,

  ["hide: restore creates windows in the current tab with fresh layout and input focus"] = function()
    open()
    local in_buf, out_buf = input_buf(), find_buf("ai-chat")
    local old_in, old_out = find_win("ai-chat-input"), find_win("ai-chat")
    chat.close()

    local prev_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local new_tab = vim.api.nvim_get_current_tabpage()
    local ok, err = pcall(function()
      chat.open(OPTS)
      local out_win = find_win("ai-chat")
      local in_win = find_win("ai-chat-input")
      assert(out_win and in_win, "restored windows missing")
      assert(out_win ~= old_out and in_win ~= old_in, "windows must be recreated")
      eq(vim.api.nvim_win_get_buf(out_win), out_buf)
      eq(vim.api.nvim_win_get_buf(in_win), in_buf)
      assert(vim.tbl_contains(vim.api.nvim_tabpage_list_wins(new_tab), out_win))
      assert(vim.tbl_contains(vim.api.nvim_tabpage_list_wins(new_tab), in_win))
      eq(vim.api.nvim_win_get_width(out_win), math.floor(vim.o.columns * OPTS.window.width))
      eq(vim.api.nvim_win_get_height(in_win), OPTS.window.input_height)
      eq(vim.api.nvim_get_current_win(), in_win)
    end)
    discard_session()
    if vim.api.nvim_get_current_tabpage() ~= prev_tab then
      pcall(vim.cmd, "tabclose")
    end
    vim.api.nvim_set_current_tabpage(prev_tab)
    if not ok then error(err) end
  end,

  ["hide: restore scrolls the output pane to the latest line"] = function()
    open()
    send("hello")
    deliver(string.rep("line\n", 200))
    chat.close()
    chat.open(OPTS)
    local out_win = find_win("ai-chat")
    eq(vim.api.nvim_win_get_cursor(out_win)[1], vim.api.nvim_buf_line_count(find_buf("ai-chat")))
    discard_session()
  end,

  ["hide: restore falls back to the current window when origin_win is gone"] = function()
    open()
    chat.close()
    vim.cmd("new")
    local edit_win = vim.api.nvim_get_current_win()
    local edit_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(edit_buf, 0, -1, false, { "edit target" })
    -- 元の origin_win を無効にするため、開いた時のウィンドウを閉じる。
    local wins = vim.tbl_filter(function(w) return w ~= edit_win end, vim.api.nvim_tabpage_list_wins(0))
    for _, w in ipairs(wins) do pcall(vim.api.nvim_win_close, w, true) end
    local ok, err = pcall(function()
      chat.open(OPTS)
      send("@buf look")
      local content = last_payload().messages[1].content
      assert(content:find("edit target", 1, true), content)
      deliver("ok")
    end)
    discard_session()
    if not ok then error(err) end
  end,

  ["close: closes the remaining pane when only one chat window is left"] = function()
    open()
    local in_win = find_win("ai-chat-input")
    vim.api.nvim_win_close(in_win, true)
    assert(find_win("ai-chat"), "output pane should remain")
    chat.close()
    eq(find_win("ai-chat"), nil)
    chat.open(OPTS)
    assert(find_win("ai-chat") and find_win("ai-chat-input"), "restore must rebuild both panes")
    discard_session()
  end,

  ["resume: stale max steps prompt does not touch a new session"] = function()
    open()
    local opts2 = workflow_opts({ m = W_MAX })
    chat.run_workflow(opts2, "m go")
    deliver("A-out")

    local late
    with_stub(vim.ui, "input", function(_, cb) late = cb end, function()
      chat.resume_workflow(opts2)
    end)
    assert(late, "prompt should be open")

    open() -- 旧セッションを破棄して新規セッションを作る
    local sess_calls = #calls
    late("5")
    flush()
    eq(#calls, sess_calls)
    discard_session()
  end,

  ["toggle_focus: restores a hidden session and switches focus"] = function()
    open()
    local in_buf, out_buf = input_buf(), find_buf("ai-chat")
    local out_win = find_win("ai-chat")
    vim.api.nvim_set_current_win(out_win)
    chat.toggle_focus(OPTS)
    eq(vim.api.nvim_get_current_win(), find_win("ai-chat-input"))

    chat.close()
    eq(find_win("ai-chat"), nil)
    chat.toggle_focus(OPTS)
    eq(vim.api.nvim_get_current_win(), find_win("ai-chat-input"))
    eq(input_buf(), in_buf)
    eq(find_buf("ai-chat"), out_buf)

    chat.toggle_focus(OPTS)
    eq(vim.api.nvim_get_current_win(), find_win("ai-chat"))
  end,

  ["restore: does not reload stickies, trust, or warnings"] = function()
    with_stickies_counts("stickies:\n  - \"@sel\"\n  - \"@buf\"\n", function(counts)
      open()
      assert(out_text():find(stickies.SEL_WARNING, 1, true), out_text())
      send("/unpin @buf")
      eq(winbar(find_win("ai-chat-input")), "📌 @sel")
      local before_text = out_text()
      local before = { readable = counts.readable, read = counts.read }

      chat.close()
      chat.open(OPTS)
      eq(out_text(), before_text)
      eq(winbar(find_win("ai-chat-input")), "📌 @sel")
      eq(counts.readable, before.readable)
      eq(counts.read, before.read)
    end)
  end,

  ["restore: untrusted stickies warning is not repeated"] = function()
    with_stickies_counts(nil, function(counts)
      open()
      local warned = out_text()
      assert(warned:find("not trusted", 1, true), warned)
      local before = { readable = counts.readable, read = counts.read }

      chat.close()
      chat.open(OPTS)
      eq(out_text(), warned)
      eq(counts.readable, before.readable)
      eq(counts.read, before.read)
    end)
  end,

  ["open_with_sel: restores hidden session and applies @sel once"] = function()
    open()
    send("hello")
    deliver("hi there")
    vim.api.nvim_buf_set_lines(input_buf(), 0, -1, false, { "draft" })
    local in_buf, out_buf = input_buf(), find_buf("ai-chat")
    chat.close()

    chat.open_with_sel(OPTS, { path = "a.lua", ft = "lua", body = "selected-one" })
    eq(input_buf(), in_buf)
    eq(find_buf("ai-chat"), out_buf)
    eq(vim.api.nvim_get_current_win(), find_win("ai-chat-input"))
    eq(input_text(), "@sel draft")
    assert(out_text():find("hi there", 1, true), out_text())

    chat.close()
    chat.open_with_sel(OPTS, { path = "b.lua", ft = "lua", body = "selected-two" })
    eq(input_text(), "@sel draft")

    chat.send(OPTS)
    local msgs = last_payload().messages
    local content = msgs[#msgs].content
    assert(content:find("selected-two", 1, true), content)
    assert(not content:find("selected-one", 1, true), content)
    assert(content:find("draft", 1, true), content)
    deliver("ok")
  end,

  ["buffer loss: hidden missing buffer starts a fresh session and ignores old callbacks"] = function()
    local cases = {
      { name = "input", fts = { "ai-chat-input" } },
      { name = "output", fts = { "ai-chat" } },
      { name = "both", fts = { "ai-chat-input", "ai-chat" } },
    }
    with_stickies_counts("stickies:\n  - \"@buf\"\n", function(counts)
      for _, case in ipairs(cases) do
        open()
        send("hello")
        deliver("hi there")
        chat.pin("@tree")
        local old_in, old_out = input_buf(), find_buf("ai-chat")
        local by_ft = { ["ai-chat-input"] = old_in, ["ai-chat"] = old_out }
        send("second")
        wait_request()
        local rec = pending
        assert(rec, case.name .. ": pending request missing")
        pending = nil
        chat.close()
        for _, ft in ipairs(case.fts) do
          local b = by_ft[ft]
          if b and vim.api.nvim_buf_is_valid(b) then
            vim.api.nvim_buf_delete(b, { force = true })
          end
        end
        local loads_before = counts.readable
        local notified
        local ok, err = pcall(function()
          notified = with_notify(function(messages)
            chat.open(OPTS)
            local new_in, new_out = input_buf(), find_buf("ai-chat")
            assert(new_in and new_out, case.name .. ": fresh buffers missing")
            assert(new_in ~= old_in and new_out ~= old_out, case.name .. ": buffers must be new")
            assert(not out_text():find("hi there", 1, true), case.name .. ": history leaked")
            eq(winbar(find_win("ai-chat-input")), "📌 @buf")
            assert(counts.readable > loads_before, case.name .. ": stickies not reloaded")
            eq(vim.api.nvim_get_current_win(), find_win("ai-chat-input"))
            rec.req.on_text("STALE RESPONSE")
            rec.req.on_done()
            rec.req.on_exit(0)
            flush()
            assert(not out_text():find("STALE RESPONSE", 1, true), case.name .. ": old callback leaked")
            eq(#info_notifications(messages), 0)
          end)
        end)
        if not ok then error(err) end
        eq(#notified, 0)
      end
    end)
  end,

  ["quit: /quit deletes windows and buffers, then open starts a new session"] = function()
    with_stickies_counts("stickies:\n  - \"@buf\"\n", function(counts)
      open()
      send("hello")
      deliver("hi there")
      chat.pin("@tree")
      local in_buf, out_buf = input_buf(), find_buf("ai-chat")
      local loads_before = counts.readable

      send("/quit")
      eq(find_win("ai-chat-input"), nil)
      eq(find_win("ai-chat"), nil)
      eq(vim.api.nvim_buf_is_valid(in_buf), false)
      eq(vim.api.nvim_buf_is_valid(out_buf), false)
      local aug_ok, aug = pcall(vim.api.nvim_get_autocmds, { group = "ai-chat-output-winbar" })
      assert(not aug_ok or #aug == 0, "hud augroup should be removed")

      chat.open(OPTS)
      assert(counts.readable > loads_before, "stickies must be loaded for a new session")
      eq(winbar(find_win("ai-chat-input")), "📌 @buf")
      assert(input_buf() ~= in_buf and find_buf("ai-chat") ~= out_buf)
      assert(not out_text():find("hi there", 1, true), "history should be empty")

      send("new")
      local msgs = last_payload().messages
      eq(#msgs, 1)
      assert(msgs[1].content:find("new", 1, true))
      deliver("ok")
    end)
  end,

  ["clear: /clear keeps the session, buffers, and stickies"] = function()
    with_stickies("stickies:\n  - \"@buf\"\n", true, function()
      open()
      send("hello")
      deliver("hi there")
      chat.pin("@tree")
      local in_buf, out_buf = input_buf(), find_buf("ai-chat")
      local in_win, out_win = find_win("ai-chat-input"), find_win("ai-chat")

      send("/clear")
      eq(input_buf(), in_buf)
      eq(find_buf("ai-chat"), out_buf)
      eq(find_win("ai-chat-input"), in_win)
      eq(find_win("ai-chat"), out_win)
      eq(winbar(in_win), "📌 @buf @tree")
      assert(out_text():find("--- cleared ---", 1, true), out_text())

      chat.close()
      chat.open(OPTS)
      eq(input_buf(), in_buf)
      eq(find_buf("ai-chat"), out_buf)
      eq(winbar(find_win("ai-chat-input")), "📌 @buf @tree")
    end)
  end,

  ["notify: hidden normal completion appends output and notifies once"] = function()
    open()
    send("hello")
    local rec = pending
    assert(rec)
    pending = nil
    chat.close()

    local msgs = with_notify(function()
      rec.req.on_text("hidden answer")
      rec.req.on_done()
      rec.req.on_exit(0)
      flush()
    end)
    local infos = info_notifications(msgs)
    eq(#infos, 1)
    eq(infos[1].msg, "Response complete (chat hidden)")
    eq(#msgs, 1)
    assert(out_text():find("hidden answer", 1, true), out_text())
    eq(find_win("ai-chat"), nil)

    chat.open(OPTS)
    assert(out_text():find("hidden answer", 1, true), out_text())
  end,

  ["notify: visible completion emits no completion notification"] = function()
    open()
    send("hello")
    local msgs = with_notify(function()
      deliver("visible answer")
    end)
    eq(#msgs, 0)
  end,

  ["notify: hidden error emits only the error notification"] = function()
    open()
    send("hello")
    local rec = pending
    assert(rec)
    pending = nil
    chat.close()

    local msgs = with_notify(function()
      rec.req.on_error("hidden boom")
      rec.req.on_exit(1)
      flush()
    end)
    local errs = error_notifications(msgs)
    eq(#errs, 1)
    eq(errs[1].msg, "hidden boom")
    eq(#info_notifications(msgs), 0)
    assert(out_text():find("[ERROR] hidden boom", 1, true), out_text())
  end,

  ["notify: hidden Stop allow notifies once and runs Stop"] = function()
    local stop_calls = 0
    local content = hooks_settings({
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_hooks(content, function(spec)
      local stdin = vim.json.decode(spec.stdin)
      if stdin.prompt then return { ok = true, stdout = "{}" } end
      stop_calls = stop_calls + 1
      return { ok = true, stdout = "{}" }
    end, function()
      open()
      send("hello")
      local rec = pending
      assert(rec)
      pending = nil
      chat.close()
      local msgs = with_notify(function()
        rec.req.on_text("hidden answer")
        rec.req.on_done()
        rec.req.on_exit(0)
        flush()
      end)
      eq(stop_calls, 1)
      eq(#calls, 1)
      local infos = info_notifications(msgs)
      eq(#infos, 1)
      eq(infos[1].msg, "Response complete (chat hidden)")
    end)
  end,

  ["notify: hidden Stop failure notifies once after error line"] = function()
    local content = hooks_settings({
      Stop = { { hooks = { command_hook("s1") } } },
    })
    with_hooks(content, function(spec)
      local stdin = vim.json.decode(spec.stdin)
      if stdin.prompt then return { ok = true, stdout = "{}" } end
      return { ok = false, reason = "exit code 7" }
    end, function()
      open()
      send("hello")
      local rec = pending
      assert(rec)
      pending = nil
      chat.close()
      local msgs = with_notify(function()
        rec.req.on_text("answer")
        rec.req.on_done()
        rec.req.on_exit(0)
        flush()
      end)
      eq(#calls, 1)
      local infos = info_notifications(msgs)
      eq(#infos, 1)
      eq(infos[1].msg, "Response complete (chat hidden)")
      assert(out_text():find("[ERROR] hook Stop: exit code 7", 1, true), out_text())
    end)
  end,

  ["notify: hidden Stop resend notifies only after final completion"] = function()
    local loads, runs = 0, {}
    local content = hooks_settings({
      UserPromptSubmit = { { hooks = { command_hook("p1") } } },
      Stop = { { hooks = { command_hook("s1") } } },
    })
    local function run_hook(spec)
      local stdin = vim.json.decode(spec.stdin)
      table.insert(runs, spec.command)
      if stdin.prompt then
        return { ok = true, stdout = "{}" }
      end
      return { ok = true, stdout = vim.json.encode({ decision = "block", reason = "fix it" }) }
    end
    with_stub(hooks, "default_deps", function()
      return {
        filereadable = function()
          loads = loads + 1
          return 1
        end,
        secure_read = function() return content end,
        run = run_hook,
      }
    end, function()
      open()
      send("hello")
      local loads_after_send = loads
      assert(loads_after_send >= 1)
      local first = pending
      assert(first)
      pending = nil
      local in_buf, out_buf = input_buf(), find_buf("ai-chat")
      chat.close()

      with_notify(function(messages)
        first.req.on_text("first answer")
        first.req.on_done()
        first.req.on_exit(0)
        flush()
        eq(#messages, 0)
        eq(#calls, 2)
        eq(find_win("ai-chat"), nil)
        eq(find_win("ai-chat-input"), nil)
        eq(input_buf(), in_buf)
        eq(find_buf("ai-chat"), out_buf)
        eq(loads, loads_after_send)
        eq(runs, { "p1", "s1" })
        eq(last_payload().messages, {
          { role = "user", content = "hello" },
          { role = "assistant", content = "first answer" },
          { role = "user", content = "fix it" },
        })

        local second = pending
        assert(second)
        pending = nil
        second.req.on_text("second answer")
        second.req.on_done()
        second.req.on_exit(0)
        flush()
        eq(runs, { "p1", "s1", "s1" })
        eq(loads, loads_after_send)
        local infos = info_notifications(messages)
        eq(#infos, 1)
        eq(infos[1].msg, "Response complete (chat hidden)")
        eq(find_win("ai-chat"), nil)
        eq(find_win("ai-chat-input"), nil)
        assert(out_text():find("second answer", 1, true), out_text())
      end)
    end)
  end,

  ["notify: hidden /retry completion notifies once"] = function()
    open()
    send("hello")
    deliver("first answer")
    send("/retry")
    local rec = pending
    assert(rec)
    pending = nil
    chat.close()
    local msgs = with_notify(function()
      rec.req.on_text("retry answer")
      rec.req.on_done()
      rec.req.on_exit(0)
      flush()
    end)
    local infos = info_notifications(msgs)
    eq(#infos, 1)
    eq(infos[1].msg, "Response complete (chat hidden)")
  end,

  ["send: hidden public send is a no-op and does not open windows"] = function()
    open()
    send("hello")
    deliver("hi there")
    local in_buf, out_buf = input_buf(), find_buf("ai-chat")
    chat.close()

    vim.api.nvim_buf_set_lines(in_buf, 0, -1, false, { "hidden send" })
    local before_out = out_text()
    local before_calls = #calls
    chat.send(OPTS)
    eq(#calls, before_calls)
    eq(find_win("ai-chat"), nil)
    eq(find_win("ai-chat-input"), nil)
    eq(input_text(), "hidden send")
    eq(out_text(), before_out)
    eq(input_buf(), in_buf)
    eq(find_buf("ai-chat"), out_buf)

    chat.open(OPTS)
    eq(input_text(), "hidden send")
    eq(vim.api.nvim_get_current_win(), find_win("ai-chat-input"))
  end,

  ["retry: hidden public retry works without opening windows and notifies once"] = function()
    open()
    send("hello")
    deliver("first answer")
    chat.close()
    local before = #calls
    with_notify(function(messages)
      chat.retry(OPTS)
      eq(#calls, before + 1)
      eq(find_win("ai-chat"), nil)
      eq(find_win("ai-chat-input"), nil)
      chat.retry(OPTS)
      chat.compact(OPTS)
      eq(#calls, before + 1)

      local rec = pending
      assert(rec)
      pending = nil
      rec.req.on_text("hidden retry answer")
      rec.req.on_done()
      rec.req.on_exit(0)
      flush()
      local infos = info_notifications(messages)
      eq(#infos, 1)
      eq(infos[1].msg, "Response complete (chat hidden)")
      eq(find_win("ai-chat"), nil)
      assert(out_text():find("hidden retry answer", 1, true), out_text())
    end)
  end,

  ["compact: hidden public compact works without opening windows and keeps summary"] = function()
    open()
    send("hello")
    deliver("answer")
    chat.close()
    local before = #calls
    with_notify(function(messages)
      chat.compact(OPTS)
      eq(#calls, before + 1)
      eq(find_win("ai-chat"), nil)
      local rec = pending
      assert(rec)
      pending = nil
      rec.req.on_text("HIDDEN SUMMARY")
      rec.req.on_done()
      rec.req.on_exit(0)
      flush()
      eq(#info_notifications(messages), 0)
      assert(out_text():find("--- compacted ---", 1, true), out_text())
    end)
    chat.open(OPTS)
    send("next")
    local payload = last_payload()
    assert(payload.system:find("HIDDEN SUMMARY", 1, true), payload.system)
    deliver("ok")
  end,

  ["workflow hidden: COMPLETE without candidates notifies once and restores HUD"] = function()
    open()
    chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
    deliver("A-out")
    chat.close()
    local msgs = with_notify(function()
      deliver("ok\n[APPROVE]")
    end)
    local infos = info_notifications(msgs)
    eq(#infos, 1)
    eq(infos[1].msg, "Workflow COMPLETE finished (chat hidden)")
    eq(#msgs, 1)
    eq(find_win("ai-chat"), nil)

    chat.open(OPTS)
    local outwin = find_win("ai-chat")
    assert(winbar(outwin):find("✓ COMPLETE", 1, true), winbar(outwin))
    assert(out_text():find("--- workflow: COMPLETE (2 steps) ---", 1, true), out_text())
    eq(vim.api.nvim_get_current_win(), find_win("ai-chat-input"))
  end,

  ["workflow hidden: COMPLETE with candidates only notifies candidates"] = function()
    open()
    local shown = {}
    with_stub(diff, "show_diff_for_block", function(block) table.insert(shown, block) end, function()
      chat.run_workflow(workflow_opts({ e = W_EDIT }), "e go")
      chat.close()
      local msgs = with_notify(function()
        deliver(block_text("lua/target.lua", "old", "new"))
      end)
      local infos = info_notifications(msgs)
      eq(#infos, 1)
      assert(infos[1].msg:find("candidate block(s)", 1, true), infos[1].msg)
      assert(infos[1].msg:find("Use gA", 1, true), infos[1].msg)
      assert(not infos[1].msg:find("finished (chat hidden)", 1, true), infos[1].msg)
      eq(#shown, 0)
      eq(find_win("ai-chat"), nil)
    end)
  end,

  ["workflow hidden: ABORT without candidates notifies once"] = function()
    open()
    chat.run_workflow(workflow_opts({ r = W_RULES }), "r go")
    chat.close()
    local msgs = with_notify(function()
      deliver("bad")
    end)
    local infos = info_notifications(msgs)
    eq(#infos, 1)
    eq(infos[1].msg, "Workflow ABORT finished (chat hidden)")
    eq(#msgs, 1)
  end,

  ["workflow hidden: API error ABORT has error and completion notifications"] = function()
    open()
    chat.run_workflow(workflow_opts({ r = W_RULES }), "r go")
    local rec = pending
    assert(rec)
    pending = nil
    chat.close()
    local msgs = with_notify(function()
      rec.req.on_error("api boom")
      rec.req.on_exit(1)
      flush()
    end)
    local errs = error_notifications(msgs)
    eq(#errs, 1)
    eq(errs[1].msg, "api boom")
    local infos = info_notifications(msgs)
    eq(#infos, 1)
    eq(infos[1].msg, "Workflow ABORT finished (chat hidden)")
  end,

  ["workflow: visible COMPLETE with no candidates emits no notification"] = function()
    open()
    chat.run_workflow(workflow_opts({ w = W_COMPLETE }), "w go")
    deliver("A-out")
    local msgs = with_notify(function()
      deliver("ok\n[APPROVE]")
    end)
    eq(#msgs, 0)
  end,

  ["input height is kept when other windows open and close, also after restore"] = function()
    local lines = vim.o.lines
    vim.o.lines = 40
    local ok, err = pcall(function()
      open()
      for _ = 1, 2 do
        local win = find_win("ai-chat-input")
        eq(vim.api.nvim_win_get_height(win), OPTS.window.input_height)
        vim.cmd("copen")
        vim.cmd("cclose")
        eq(vim.api.nvim_win_get_height(win), OPTS.window.input_height)
        vim.cmd("wincmd =")
        eq(vim.api.nvim_win_get_height(win), OPTS.window.input_height)
        -- 2 周目は、非表示から復元したウィンドウで同じことを確かめる。
        chat.close()
        chat.open(OPTS)
      end
    end)
    vim.o.lines = lines
    if not ok then error(err) end
  end,

  ["open: visible open only focuses input and keeps the session"] = function()
    open()
    send("hello")
    deliver("hi")
    local in_buf, out_buf = input_buf(), find_buf("ai-chat")
    local out_win = find_win("ai-chat")
    vim.api.nvim_set_current_win(out_win)
    local wins_before = #vim.api.nvim_list_wins()
    chat.open(OPTS)
    eq(vim.api.nvim_get_current_win(), find_win("ai-chat-input"))
    eq(#vim.api.nvim_list_wins(), wins_before)
    eq(input_buf(), in_buf)
    eq(find_buf("ai-chat"), out_buf)
    assert(out_text():find("hi", 1, true), out_text())
  end,

  ["expanding: shows the prompt first and ignores other requests until done"] = function()
    open()
    send("hello")
    deliver("hi")
    send("@cmd:`sleep 0.2; echo result` go")
    eq(#calls, 1)
    assert(out_text():find("sleep 0.2; echo result` go", 1, true), out_text())

    send("another")
    eq(input_text(), "another")
    chat.retry(OPTS)
    chat.compact(OPTS)
    chat.run_workflow(workflow_opts({ w = W_ONCE }), "w other")
    eq(#calls, 1)

    wait_request()
    eq(#calls, 2)
    local msgs = last_payload().messages
    eq(#msgs, 3)
    assert(msgs[3].content:find("result", 1, true), msgs[3].content)
    assert(out_text():find("─── %$ sleep.-result\n───\n\n%*%*test%-model%*%*:"), out_text())
    deliver("done")
    send("next")
    eq(#calls, 3)
    deliver("ok")
  end,

  ["expanding: stop_job cancels without sending, and history is kept"] = function()
    open()
    send("hello")
    deliver("hi")
    send("@cmd:`sleep 0.2` go")
    chat.stop_job()
    chat.stop_job()
    local _, count = out_text():gsub("%[cancelled%]", "")
    eq(count, 1)
    chat.retry(OPTS, "@cmd:`sleep 0.2` edited")
    chat.stop_job()
    vim.wait(300)
    eq(#calls, 1)

    chat.retry(OPTS)
    eq(#calls, 2)
    eq(last_payload().messages, { { role = "user", content = "hello" } })
    assert(out_text():find("(retry):\n\nhello", 1, true) or out_text():find("%(retry%)%*%*:\n\nhello"), out_text())
    deliver("again")
  end,

  ["expanding: continues while hidden and is dropped with the session"] = function()
    open()
    send("@cmd:`sleep 0.1; echo hidden` go")
    chat.close()
    wait_request()
    assert(last_payload().messages[1].content:find("hidden", 1, true), "content missing")
    deliver("ok")

    open()
    send("@cmd:`sleep 0.1` go")
    open()
    vim.wait(300)
    eq(#calls, 0)
    assert(not out_text():find("[cancelled]", 1, true), out_text())
    send("fresh")
    eq(#calls, 1)
    deliver("ok")
  end,

  ["expanding: cancelling a new workflow keeps the aborted one resumable"] = function()
    open()
    local opts = workflow_opts({ w = W_COMPLETE })
    chat.run_workflow(opts, "w first")
    deliver("A-out")
    deliver("no marker")
    chat.run_workflow(opts, "w @cmd:`sleep 0.2` second")
    chat.resume_workflow(opts)
    eq(#calls, 2)
    chat.stop_job()
    chat.resume_workflow(opts)
    eq(#calls, 3)
    assert(last_payload().messages[1].content:find("B A-out", 1, true), "wrong step")
    deliver("ok\n[APPROVE]")
  end,

  ["expanding: a buffer wiped meanwhile drops the request"] = function()
    open()
    send("@cmd:`sleep 0.1` go")
    vim.api.nvim_buf_delete(input_buf(), { force = true })
    vim.wait(300)
    eq(#calls, 0)
  end,

  ["expanding: cancelling keeps the edit candidates of the last workflow"] = function()
    open()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "one" }, path)
    with_stub(diff, "show_diff_for_block", function() end, function()
      chat.run_workflow(workflow_opts({ w = W_EDIT }), "w go")
      deliver(block_text(path, "one", "two"))
    end)
    local starts = {}
    with_stub(diff, "find_all_blocks", function(_, start)
      table.insert(starts, start or false)
      return {}
    end, function()
      send("@cmd:`sleep 0.2` go")
      chat.stop_job()
      chat.apply_all_blocks()
    end)
    eq(#starts, 1)
    assert(starts[1], "edit start was cleared")
  end,

  ["workflow: every step and resume use the CLAUDE.md of the starting cwd"] = function()
    open()
    local prev, start, other = vim.fn.getcwd(), vim.fn.tempname(), vim.fn.tempname()
    vim.fn.mkdir(start, "p")
    vim.fn.mkdir(other, "p")
    local seen = {}
    local ok, err = pcall(with_stub, claude_md, "read", function(cwd)
      table.insert(seen, cwd)
      return ""
    end, function()
      vim.fn.chdir(start)
      local cwd = vim.fn.getcwd()
      local opts = workflow_opts({ w = W_COMPLETE })
      chat.run_workflow(opts, "w @cmd:`sleep 0.1` go")
      vim.fn.chdir(other)
      wait_request()
      deliver("A-out")
      deliver("no marker")
      chat.resume_workflow(opts)
      deliver("ok\n[APPROVE]")
      eq(seen, { cwd, cwd, cwd })
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
  end,

  ["send is refused between the end of the text and the process exit"] = function()
    open()
    send("hello")
    local rec = pending
    rec.req.on_text("hi")
    rec.req.on_done()
    flush()
    send("too early")
    eq(#calls, 1)
    eq(input_text(), "too early")
    rec.req.on_exit(0)
    flush()
    send("now")
    eq(#calls, 2)
    deliver("ok")
  end,

  ["stop after the text ended: a workflow aborts and can be resumed, a chat stays usable"] = function()
    for _, code in ipairs({ 0, 143 }) do
      open()
      local opts = workflow_opts({ w = W_COMPLETE })
      chat.run_workflow(opts, "w go")
      local rec = pending
      rec.req.on_text("A-out")
      rec.req.on_done()
      flush()
      chat.stop_job()
      rec.req.on_exit(code)
      flush()
      eq(#calls, 1)
      assert(out_text():find("stopped by user", 1, true), out_text())
      chat.resume_workflow(opts)
      eq(#calls, 2)
      deliver("A-out")
      deliver("ok\n[APPROVE]")

      send("hello")
      rec = pending
      rec.req.on_done()
      flush()
      chat.stop_job()
      rec.req.on_exit(code)
      flush()
      send("next")
      eq(#calls, 5)
      deliver("ok")
    end
  end,

  ["send is refused after a stderr message until the process exits"] = function()
    open()
    send("hello")
    local rec = pending
    rec.req.on_error("warning")
    flush()
    send("too early")
    eq(#calls, 1)
    rec.req.on_exit(1)
    flush()
    send("now")
    eq(#calls, 2)
    deliver("ok")
  end,

  ["send works again after deno could not be started"] = function()
    open()
    with_stub(job, "start", function(req)
      req.on_error("not set")
      return -1
    end, function()
      send("hello")
      flush()
    end)
    send("again")
    eq(#calls, 1)
    deliver("ok")
  end,

  ["workflow edits are checked and applied in the starting cwd, chat blocks in the current one"] = function()
    open()
    local prev, start, other = vim.fn.getcwd(), vim.fn.tempname(), vim.fn.tempname()
    for _, dir in ipairs({ start, other }) do
      vim.fn.mkdir(dir, "p")
      vim.fn.writefile({ dir == start and "one" or "else" }, dir .. "/f.lua")
    end
    local targets = {}
    local function review()
      vim.api.nvim_set_current_win(find_win("ai-chat"))
      vim.fn.search("^```lua:f.lua", "bw")
      local orig = diff.review_block_pairs
      with_stub(diff, "review_block_pairs", function(block, state)
        orig(block, state, {
          confirm = function(_, _, _, cb) cb("adopt") end,
          apply = function(target) table.insert(targets, vim.fn.fnamemodify(target.path, ":h")) end,
          notify = function() end,
        })
      end, chat.review_block_pairs_at_cursor)
      flush()
    end
    local ok, err = pcall(function()
      vim.fn.chdir(start)
      with_stub(diff, "show_diff_for_block", function() end, function()
        chat.run_workflow(workflow_opts({ w = W_EDIT }), "w @cmd:`sleep 0.1` go")
        vim.fn.chdir(other)
        wait_request()
        deliver(block_text("f.lua", "one", "two"))
      end)
      assert(not out_text():find("[edit check]", 1, true), out_text())
      review()
      send("chat")
      deliver(block_text("f.lua", "else", "two"))
      review()
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
    eq(targets, { vim.fn.resolve(start), vim.fn.resolve(other) })
  end,
}
