local eq = require("helper").eq
local hooks = require("ai-chat.hooks")

local THIS_DIR = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
local FIXTURE = THIS_DIR .. "/fixtures/hooks-settings/.claude/settings.json"

local function read_fixture()
  return table.concat(vim.fn.readfile(FIXTURE), "\n")
end

local function decode_stdin(spec)
  return vim.json.decode(spec.stdin)
end

return {
  ["parse reads the official nested fixture"] = function()
    local events = hooks.parse(read_fixture())
    assert(events, "fixture must be valid")
    eq(events.UserPromptSubmit, {
      { command = "printf '{}'", timeout = 10 },
      { command = "printf '{}'", timeout = 3 },
    })
    eq(events.Stop, {
      { command = "printf '{}'", timeout = 10 },
    })
  end,

  ["parse ignores unknown top-level keys and other events"] = function()
    local events = hooks.parse(vim.json.encode({
      permissions = { allow = {} },
      hooks = {
        PreToolUse = { { hooks = { { type = "command", command = "ignored" } } } },
        Stop = { { hooks = { { type = "command", command = "stop-cmd" } } } },
      },
    }))
    assert(events, "must be valid")
    eq(events.UserPromptSubmit, {})
    eq(events.Stop, { { command = "stop-cmd", timeout = 10 } })
  end,

  ["parse accepts missing hooks and empty arrays"] = function()
    local events = hooks.parse('{"other": true}')
    assert(events, "missing hooks is valid")
    eq(events.UserPromptSubmit, {})
    eq(events.Stop, {})

    local empty = hooks.parse('{"hooks": {"UserPromptSubmit": [], "Stop": []}}')
    assert(empty, "empty event arrays are valid")
    eq(empty.UserPromptSubmit, {})
    eq(empty.Stop, {})
  end,

  ["parse skips non-command entries regardless of matcher"] = function()
    local content = vim.json.encode({
      hooks = {
        UserPromptSubmit = {
          {
            matcher = "does-not-matter",
            hooks = {
              { type = "prompt", prompt = "skip" },
              { type = "command", command = "run-me" },
            },
          },
        },
      },
    })
    local events = hooks.parse(content)
    assert(events)
    eq(events.UserPromptSubmit, { { command = "run-me", timeout = 10 } })
  end,

  ["parse rejects invalid JSON and hook form violations"] = function()
    local invalid = {
      "not json",
      "",
      "[]",
      "null",
      '"text"',
      '{"hooks": []}',
      '{"hooks": null}',
      '{"hooks": "x"}',
      '{"hooks": {"UserPromptSubmit": {}}}',
      '{"hooks": {"Stop": "x"}}',
      '{"hooks": {"UserPromptSubmit": [1]}}',
      '{"hooks": {"UserPromptSubmit": [{"matcher": "x"}]}}',
      '{"hooks": {"UserPromptSubmit": [{"hooks": "x"}]}}',
      '{"hooks": {"UserPromptSubmit": [{"hooks": ["x"]}]}}',
      '{"hooks": {"UserPromptSubmit": [{"hooks": [{"type": "command"}]}]}}',
      '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": 1}]}]}}',
    }
    for _, content in ipairs(invalid) do
      eq(hooks.parse(content), nil)
    end
  end,

  ["load checks existence then trust and reports statuses"] = function()
    local calls = {}
    local function deps(opts)
      return {
        filereadable = function(path)
          table.insert(calls, "readable:" .. path)
          return opts.readable and 1 or 0
        end,
        secure_read = function(path)
          table.insert(calls, "secure:" .. path)
          if opts.secure_error then error("trust failed") end
          return opts.content
        end,
        run = function() error("must not run") end,
      }
    end

    local absent = hooks.load("/project", deps({ readable = false }))
    eq(absent.status, "absent")
    eq(hooks.notice_lines("absent"), {})
    eq(calls, { "readable:/project/.claude/settings.json" })

    calls = {}
    local untrusted = hooks.load("/project", deps({ readable = true }))
    eq(untrusted.status, "untrusted")
    eq(calls, {
      "readable:/project/.claude/settings.json",
      "secure:/project/.claude/settings.json",
    })
    local trust_lines = hooks.notice_lines(untrusted.status)
    eq(#trust_lines, 1)
    assert(trust_lines[1]:find("[info]", 1, true), trust_lines[1])
    assert(trust_lines[1]:find(".claude/settings.json", 1, true), trust_lines[1])

    local thrown = hooks.load("/project", deps({ readable = true, secure_error = true }))
    eq(thrown.status, "untrusted")

    local invalid = hooks.load("/project", deps({ readable = true, content = "not json" }))
    eq(invalid.status, "invalid")
    local invalid_lines = hooks.notice_lines(invalid.status)
    eq(#invalid_lines, 1)
    assert(invalid_lines[1]:find("[ERROR]", 1, true), invalid_lines[1])

    local valid = hooks.load("/project", deps({ readable = true, content = read_fixture() }))
    eq(valid.status, "valid")
    eq(#valid.events.UserPromptSubmit, 2)
    eq(#valid.events.Stop, 1)
  end,

  ["run_command runs in cwd with CLAUDE_PROJECT_DIR and stdin"] = function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local stdin = '{"prompt":"hello"}'
    local command = 'printf "%s\\n" "$CLAUDE_PROJECT_DIR"; /bin/pwd; cat'
    local res = hooks.run_command({
      command = command,
      cwd = dir,
      stdin = stdin,
      timeout_ms = 5000,
    })
    assert(res.ok, vim.inspect(res))
    local expected = dir .. "\n" .. vim.fn.resolve(dir) .. "\n" .. stdin
    eq(res.stdout, expected)
  end,

  ["run_command reports exit failure and timeout"] = function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local failed = hooks.run_command({
      command = "exit 3",
      cwd = dir,
      stdin = "{}",
      timeout_ms = 5000,
    })
    eq(failed.ok, false)
    eq(failed.reason, "exit code 3")

    local started = (vim.uv or vim.loop).hrtime()
    local timed = hooks.run_command({
      command = "exec sleep 5",
      cwd = dir,
      stdin = "{}",
      timeout_ms = 100,
    })
    local elapsed_ms = ((vim.uv or vim.loop).hrtime() - started) / 1e6
    eq(timed.ok, false)
    eq(timed.reason, "timeout")
    assert(elapsed_ms < 3000, "timeout waited too long: " .. elapsed_ms)
  end,

  ["run_command succeeds for a hook that never reads stdin"] = function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    for _ = 1, 20 do
      local res = hooks.run_command({
        command = "echo '{\"decision\":\"allow\"}'",
        cwd = dir,
        stdin = string.rep("x", 200000),
        timeout_ms = 5000,
      })
      eq(res.ok, true)
      eq(vim.trim(res.stdout), '{"decision":"allow"}')
    end
  end,

  ["invalid timeouts fall back to the default"] = function()
    local seen = {}
    local deps = { run = function(spec) table.insert(seen, spec.timeout_ms); return { ok = true, stdout = "{}" } end }
    hooks.run_prompt({
      { command = "a", timeout = 0 },
      { command = "b", timeout = -3 },
    }, "p", "/project", deps)
    eq(seen, { 10000, 10000 })
  end,

  ["empty or whitespace stdout is a normal no-op for both events"] = function()
    for _, out in ipairs({ "", "  \n" }) do
      local deps = { run = function() return { ok = true, stdout = out } end }
      eq(hooks.run_prompt({ { command = "c", timeout = 10 } }, "p", "/p", deps), { status = "ok" })
      eq(hooks.run_stop({ { command = "s", timeout = 10 } }, {
        { role = "user", content = "U" },
      }, false, "/p", deps), { status = "ok", decision = "allow" })
    end
  end,

  ["run_prompt runs commands in order and joins additionalContext"] = function()
    local seen = {}
    local deps = {
      run = function(spec)
        table.insert(seen, spec)
        if spec.command == "c1" then
          return { ok = true, stdout = '{"hookSpecificOutput":{"additionalContext":"C1"}}' }
        elseif spec.command == "c2" then
          return { ok = true, stdout = "{}" }
        end
        return { ok = true, stdout = '{"hookSpecificOutput":{"additionalContext":"C2"}}' }
      end,
    }
    local result = hooks.run_prompt({
      { command = "c1", timeout = 2 },
      { command = "c2", timeout = 0.5 },
      { command = "c3", timeout = 10 },
    }, "line1\nline2", "/project", deps)
    eq(result, { status = "ok", context = "C1\n\nC2" })
    eq(#seen, 3)
    eq(seen[1].command, "c1")
    eq(seen[2].command, "c2")
    eq(seen[3].command, "c3")
    eq(seen[1].timeout_ms, 2000)
    eq(seen[2].timeout_ms, 500)
    eq(seen[3].timeout_ms, 10000)
    for _, spec in ipairs(seen) do
      eq(spec.cwd, "/project")
      eq(decode_stdin(spec), { prompt = "line1\nline2" })
    end
  end,

  ["run_prompt treats empty objects and missing fields as normal"] = function()
    local outputs = {
      "{}",
      '{"foo":1}',
      '{"hookSpecificOutput":{}}',
      '{"hookSpecificOutput":{"additionalContext":123}}',
      "null",
    }
    for _, stdout in ipairs(outputs) do
      local result = hooks.run_prompt({ { command = "c", timeout = 10 } }, "p", "/p", {
        run = function() return { ok = true, stdout = stdout } end,
      })
      eq(result.status, "ok")
      eq(result.context, nil)
    end
  end,

  ["run_prompt failure continues remaining commands and drops context"] = function()
    local seen = {}
    local outputs = {
      { ok = false, reason = "exit code 2" },
      { ok = true, stdout = '{"hookSpecificOutput":{"additionalContext":"DROPPED"}}' },
      { ok = true, stdout = '{"hookSpecificOutput":{"additionalContext":"OK"}}' },
    }
    local idx = 0
    local result = hooks.run_prompt({
      { command = "c1", timeout = 10 },
      { command = "c2", timeout = 10 },
      { command = "c3", timeout = 10 },
    }, "prompt", "/p", {
      run = function(spec)
        idx = idx + 1
        table.insert(seen, spec.command)
        return outputs[idx]
      end,
    })
    eq(seen, { "c1", "c2", "c3" })
    eq(result, { status = "failure", reason = "exit code 2" })
  end,

  ["run_prompt classifies stdin, timeout and invalid JSON output failures"] = function()
    local cases = {
      { res = { ok = false, reason = "stdin write failed" }, reason = "stdin write failed" },
      { res = { ok = false, reason = "timeout" }, reason = "timeout" },
      { res = { ok = true, stdout = "not json" }, reason = "invalid JSON output" },
    }
    for _, case in ipairs(cases) do
      local result = hooks.run_prompt({ { command = "c", timeout = 10 } }, "p", "/p", {
        run = function() return case.res end,
      })
      eq(result, { status = "failure", reason = case.reason })
    end
  end,

  ["run_stop writes transcript jsonl and deletes it after success"] = function()
    local messages = {
      { role = "user", content = "U1" },
      { role = "assistant", content = "A1" },
      { role = "user", content = "U2" },
    }
    local seen_stdin = {}
    local transcript_path
    local transcript_lines
    local deps = {
      run = function(spec)
        local stdin = decode_stdin(spec)
        table.insert(seen_stdin, stdin)
        transcript_path = stdin.transcript_path
        transcript_lines = vim.fn.readfile(transcript_path)
        return { ok = true, stdout = "{}" }
      end,
    }
    local result = hooks.run_stop({
      { command = "s1", timeout = 4 },
      { command = "s2", timeout = 10 },
    }, messages, false, "/project", deps)
    eq(result, { status = "ok", decision = "allow" })
    eq(#seen_stdin, 2)
    eq(seen_stdin[1].transcript_path, transcript_path)
    eq(seen_stdin[1].stop_hook_active, false)
    eq(seen_stdin[2].stop_hook_active, false)
    assert(transcript_path and transcript_path ~= "")
    eq(vim.fn.filereadable(transcript_path), 0)

    eq(#transcript_lines, 3)
    local first = vim.json.decode(transcript_lines[1])
    local second = vim.json.decode(transcript_lines[2])
    local third = vim.json.decode(transcript_lines[3])
    eq(first.type, "user")
    eq(first.message.content, "U1")
    eq(second.type, "assistant")
    eq(second.message.content, { { type = "text", text = "A1" } })
    eq(third.type, "user")
    eq(third.message.content, "U2")
  end,

  ["run_stop passes stop_hook_active true as JSON boolean"] = function()
    local seen
    local result = hooks.run_stop({ { command = "s", timeout = 10 } }, {
      { role = "user", content = "U" },
    }, true, "/project", {
      run = function(spec)
        seen = decode_stdin(spec)
        return { ok = true, stdout = "{}" }
      end,
    })
    eq(result.decision, "allow")
    eq(seen.stop_hook_active, true)
  end,

  ["run_stop aggregates block and failure results in declaration order"] = function()
    local calls = {}
    local function run_with(results)
      return function(spec)
        table.insert(calls, spec.command)
        return results[spec.command]
      end
    end

    local block = hooks.run_stop({
      { command = "a", timeout = 10 },
      { command = "b", timeout = 10 },
      { command = "c", timeout = 10 },
    }, { { role = "user", content = "U" } }, false, "/p", {
      run = run_with({
        a = { ok = true, stdout = "{}" },
        b = { ok = true, stdout = '{"decision":"block","reason":"R2"}' },
        c = { ok = true, stdout = '{"decision":"block","reason":"R3"}' },
      }),
    })
    eq(calls, { "a", "b", "c" })
    eq(block, { status = "ok", decision = "block", reason = "R2" })

    local empty_reason = hooks.run_stop({
      { command = "b", timeout = 10 },
    }, { { role = "user", content = "U" } }, false, "/p", {
      run = function() return { ok = true, stdout = '{"decision":"block"}' } end,
    })
    eq(empty_reason, { status = "ok", decision = "block", reason = "" })

    calls = {}
    local failure = hooks.run_stop({
      { command = "b", timeout = 10 },
      { command = "a", timeout = 10 },
      { command = "c", timeout = 10 },
    }, { { role = "user", content = "U" } }, false, "/p", {
      run = run_with({
        a = { ok = false, reason = "timeout" },
        b = { ok = true, stdout = '{"decision":"block","reason":"R"}' },
        c = { ok = true, stdout = "{}" },
      }),
    })
    eq(calls, { "b", "a", "c" })
    eq(failure, { status = "failure", reason = "timeout" })
  end,

  ["run_stop deletes the transcript on failure and timeout"] = function()
    local captured
    local deps = {
      run = function(spec)
        captured = decode_stdin(spec).transcript_path
        return { ok = true, stdout = "not json" }
      end,
    }
    local result = hooks.run_stop({ { command = "s", timeout = 10 } }, {
      { role = "user", content = "U" },
    }, false, "/p", deps)
    eq(result, { status = "failure", reason = "invalid JSON output" })
    assert(captured)
    eq(vim.fn.filereadable(captured), 0)

    local timed_path
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local timed = hooks.run_stop({ { command = "exec sleep 5", timeout = 0.05 } }, {
      { role = "user", content = "U" },
    }, false, dir, {
      run = function(spec)
        timed_path = decode_stdin(spec).transcript_path
        return hooks.run_command(spec)
      end,
    })
    eq(timed, { status = "failure", reason = "timeout" })
    assert(timed_path)
    eq(vim.fn.filereadable(timed_path), 0)
  end,

  ["run_stop without commands allows without running anything"] = function()
    local result = hooks.run_stop({}, { { role = "user", content = "U" } }, false, "/p", {
      run = function() error("must not run") end,
    })
    eq(result, { status = "ok", decision = "allow" })
  end,
}
