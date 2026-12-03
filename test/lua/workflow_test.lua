local eq = require("helper").eq
local workflow = require("ai-chat.workflow")

local function def()
  return {
    max_steps = 5,
    steps = {
      { name = "a", persona = "p", instruction = "A {task}", edits = true },
      {
        name = "b",
        persona = "p",
        instruction = "B {previous_response} / {last_edit} / {iteration}",
        rules = {
          { marker = "APPROVE", next = "COMPLETE" },
          { marker = "REJECT", next = "c" },
          { marker = "STOP", next = "ABORT" },
        },
      },
      { name = "c", persona = "p", instruction = "C", next = "b", edits = true },
    },
  }
end

-- 応答を順に返す偽の env。requests に呼び出し内容を記録する。
-- 応答は文字列、または { text=..., usage=..., error=... }。
local function fake_env(responses, opts)
  opts = opts or {}
  local env = { requests = {}, printed = {}, edit_marks = 0, ended = false, huds = {}, finished = nil }
  local i = 0
  env.model_for = function() return "m" end
  env.request = function(step, text, cb)
    i = i + 1
    table.insert(env.requests, { step = step.name, text = text })
    local r = responses[i]
    if r and r.error then
      cb.on_error(r.error)
    elseif r then
      if type(r) == "table" then
        if r.usage then cb.on_usage(r.usage) end
        cb.on_complete(r.text)
      else
        cb.on_complete(r)
      end
    end
  end
  env.print = function(lines)
    for _, l in ipairs(lines) do table.insert(env.printed, l) end
  end
  env.mark_edit_start = function() env.edit_marks = env.edit_marks + 1 end
  env.is_cancelled = function() return opts.cancelled or false end
  env.hud = function(snapshot) table.insert(env.huds, vim.deepcopy(snapshot)) end
  env.finish = function(info) env.finished = info end
  env.candidates = function() return opts.candidates or { count = 0, files = {}, blocks = {} } end
  env.now = function() return opts.now or 0 end
  env.on_end = function() env.ended = true end
  return env
end

local function has_line(env, pattern)
  for _, l in ipairs(env.printed) do
    if l:find(pattern, 1, true) then return true end
  end
  return false
end

return {
  ["render: expands known vars and keeps unknown"] = function()
    eq(workflow.render("{task} {unknown} {iteration}", { task = "T", iteration = 2 }), "T {unknown} 2")
  end,

  ["render: replacement containing % is safe"] = function()
    eq(workflow.render("{task}", { task = "100%s %1" }), "100%s %1")
  end,

  ["parse_marker: takes the last marker line"] = function()
    local body, marker = workflow.parse_marker("text\n[REJECT]\nmore\n[APPROVE]\n")
    eq(marker, "APPROVE")
    eq(body, "text\n[REJECT]\nmore")
  end,

  ["parse_marker: no marker"] = function()
    local body, marker = workflow.parse_marker("just text [APPROVE] inline")
    eq(marker, nil)
    eq(body, "just text [APPROVE] inline")
  end,

  ["parse_marker: allows trailing whitespace"] = function()
    local _, marker = workflow.parse_marker("x\n[APPROVE]  ")
    eq(marker, "APPROVE")
  end,

  ["parse_marker: lower-case brackets are not markers"] = function()
    local _, marker = workflow.parse_marker("[x]\n[link]")
    eq(marker, nil)
  end,

  ["build_instruction: appends marker instruction for rules"] = function()
    local d = def()
    local text = workflow.build_instruction(d.steps[2], { previous_response = "P", last_edit = "E", iteration = 2 })
    assert(text:find("B P / E / 2", 1, true))
    assert(text:find("[APPROVE] / [REJECT] / [STOP]", 1, true))
  end,

  ["build_instruction: no marker instruction without rules"] = function()
    local d = def()
    eq(workflow.build_instruction(d.steps[1], { task = "T" }), "A T")
  end,

  ["next_step: rules match"] = function()
    local d = def()
    eq({ workflow.next_step(d, d.steps[2], "APPROVE") }, { "COMPLETE" })
    eq({ workflow.next_step(d, d.steps[2], "REJECT") }, { "c" })
  end,

  ["next_step: missing or unknown marker aborts"] = function()
    local d = def()
    local t1, r1 = workflow.next_step(d, d.steps[2], nil)
    eq(t1, "ABORT")
    assert(r1:find("no marker", 1, true))
    local t2, r2 = workflow.next_step(d, d.steps[2], "NOPE")
    eq(t2, "ABORT")
    assert(r2:find("unknown marker", 1, true))
  end,

  ["next_step: rule next = ABORT"] = function()
    local d = def()
    eq((workflow.next_step(d, d.steps[2], "STOP")), "ABORT")
  end,

  ["next_step: explicit next, array order, and end of steps"] = function()
    local d = def()
    eq((workflow.next_step(d, d.steps[3], nil)), "b")
    eq((workflow.next_step(d, d.steps[1], nil)), "b")
    local last = { steps = { { name = "x", persona = "p", instruction = "i" } } }
    eq((workflow.next_step(last, last.steps[1], nil)), "COMPLETE")
  end,

  ["validate: accepts builtin default"] = function()
    eq(workflow.validate(workflow.default), nil)
  end,

  ["validate: rejects bad definitions"] = function()
    assert(workflow.validate({}))
    assert(workflow.validate({ steps = {} }))
    assert(workflow.validate({ steps = { { name = "a", persona = "p" } } }))
    assert(workflow.validate({
      steps = {
        { name = "a", persona = "p", instruction = "i" },
        { name = "a", persona = "p", instruction = "i" },
      },
    }))
    assert(workflow.validate({ steps = { { name = "a", persona = "p", instruction = "i", next = "zzz" } } }))
    assert(workflow.validate({
      steps = { { name = "a", persona = "p", instruction = "i", rules = { { marker = "lower", next = "COMPLETE" } } } },
    }))
    assert(workflow.validate({ steps = { { name = "COMPLETE", persona = "p", instruction = "i" } } }))
    assert(workflow.validate({ max_steps = 0, steps = { { name = "a", persona = "p", instruction = "i" } } }))
  end,

  ["merge: builtin < global < local with sources"] = function()
    local g = { default = { steps = {} }, shared = { steps = { 1 } }, only_global = {} }
    local l = { shared = { steps = { 2 } }, only_local = {} }
    local map = workflow.merge(g, l)
    eq(map.default.source, "global")
    eq(map.shared.source, "local")
    eq(map.shared.def, { steps = { 2 } })
    eq(map.only_global.source, "global")
    eq(map.only_local.source, "local")
    eq(workflow.merge(nil, nil).default.source, "builtin")
  end,

  ["parse_args: name and task"] = function()
    local map = workflow.merge({ review = {} }, nil)
    eq({ workflow.parse_args("review check this\nsecond line", map) }, { "review", "check this\nsecond line" })
    eq({ workflow.parse_args("fix the bug", map) }, { "default", "fix the bug" })
    eq({ workflow.parse_args("review", map) }, { "review", "" })
    eq({ workflow.parse_args("   ", map) }, {})
  end,

  ["list_lines: sorted with sources"] = function()
    local map = workflow.merge({ zeta = {}, alpha = {} }, nil)
    eq(workflow.list_lines(map), {
      "",
      "--- workflows ---",
      "  alpha (global)",
      "  default (builtin)",
      "  zeta (global)",
      "",
    })
  end,

  ["run: approve on first review completes"] = function()
    local env = fake_env({ "plan-ish", "ok\n[APPROVE]" })
    workflow.run(def(), "t", "TASK", env)
    eq(#env.requests, 2)
    eq(env.requests[1].text, "A TASK")
    assert(has_line(env, "--- workflow: COMPLETE (2 steps) ---"))
    eq(env.ended, true)
    eq(env.edit_marks, 1)
  end,

  ["run: reject loops through fix and review, passing last_edit"] = function()
    local env = fake_env({ "impl1", "bad\n[REJECT]", "impl2", "good\n[APPROVE]" })
    workflow.run(def(), "t", "TASK", env)
    eq(
      vim.tbl_map(function(r) return r.step end, env.requests),
      { "a", "b", "c", "b" }
    )
    assert(env.requests[2].text:find("B impl1 / impl1 / 2", 1, true))
    assert(env.requests[4].text:find("B impl2 / impl2 / 4", 1, true))
    assert(has_line(env, "--- workflow: COMPLETE (4 steps) ---"))
    eq(env.edit_marks, 2)
  end,

  ["run: edit_check is computed for edits steps and passed to review"] = function()
    local d = def()
    d.steps[2].instruction = "B {edit_check}"
    local env = fake_env({ "impl", "ok\n[APPROVE]" })
    env.check_edit = function(text)
      eq(text, "impl")
      return { "fence broken" }
    end
    workflow.run(d, "t", "TASK", env)
    assert(env.requests[2].text:find("- fence broken", 1, true))
    assert(has_line(env, "- fence broken"))
  end,

  ["run: edit_check is empty without check_edit, ok text when clean"] = function()
    local d = def()
    d.steps[2].instruction = "B[{edit_check}]"
    local env = fake_env({ "impl", "ok\n[APPROVE]" })
    workflow.run(d, "t", "TASK", env)
    assert(env.requests[2].text:find("B[]", 1, true))
    local env2 = fake_env({ "impl", "ok\n[APPROVE]" })
    env2.check_edit = function() return {} end
    workflow.run(d, "t", "TASK", env2)
    assert(env2.requests[2].text:find(workflow.EDIT_CHECK_OK, 1, true))
  end,

  ["run: step without marker aborts"] = function()
    local env = fake_env({ "impl", "no marker here" })
    workflow.run(def(), "t", "TASK", env)
    assert(has_line(env, "--- workflow: ABORT (2 steps) ---"))
    assert(has_line(env, "no marker found in step 'b'"))
    eq(env.ended, true)
  end,

  ["run: max_steps aborts a rejecting loop"] = function()
    local d = def()
    d.max_steps = 3
    local env = fake_env({ "impl", "[REJECT]", "impl", "[REJECT]" })
    workflow.run(d, "t", "TASK", env)
    eq(#env.requests, 3)
    assert(has_line(env, "--- workflow: ABORT (3 steps) ---"))
    assert(has_line(env, "max_steps (3) reached"))
  end,

  ["run: request error aborts once"] = function()
    local env = fake_env({ { error = "boom" } })
    workflow.run(def(), "t", "TASK", env)
    assert(has_line(env, "--- workflow: ABORT (1 steps) ---"))
    assert(has_line(env, "error: boom"))
  end,

  ["run: cancelled error reports user stop"] = function()
    local env = fake_env({ { error = "deno exited with code 143" } }, { cancelled = true })
    workflow.run(def(), "t", "TASK", env)
    assert(has_line(env, "stopped by user"))
  end,

  ["run: builtin default completes on approve"] = function()
    local env = fake_env({ "plan", "impl", "fine\n[APPROVE]" })
    workflow.run(workflow.default, "default", "TASK", env)
    eq(
      vim.tbl_map(function(r) return r.step end, env.requests),
      { "plan", "implement", "review" }
    )
    assert(has_line(env, "--- workflow: COMPLETE (3 steps) ---"))
  end,

  ["format_elapsed: MM:SS with floor and clamp"] = function()
    eq(workflow.format_elapsed(0), "00:00")
    eq(workflow.format_elapsed(65), "01:05")
    eq(workflow.format_elapsed(3600), "60:00")
    eq(workflow.format_elapsed(-5), "00:00")
  end,

  ["format_usage: same order and omission as the usage line"] = function()
    eq(workflow.format_usage({ input = 10, output = 2 }), "input=10 output=2")
    eq(
      workflow.format_usage({ input = 10, output = 2, cached_read = 3, cached_write = 4 }),
      "input=10 cached_read=3 cached_write=4 output=2"
    )
    eq(workflow.format_usage(nil), "input=0 output=0")
  end,

  ["step_chain: renders rules and explicit next"] = function()
    eq(
      workflow.step_chain(workflow.default),
      "plan → implement → review (APPROVE→COMPLETE / REJECT→fix) → fix (→review)"
    )
  end,

  ["hud_text: live, complete, abort, nil"] = function()
    eq(workflow.hud_text(nil), "")
    eq(
      workflow.hud_text({
        status = "live",
        name = "w",
        step = "s",
        count = 1,
        limit = 5,
        elapsed = 65,
        usage = { input = 10, output = 2 },
      }),
      "▶ w · s · 1/5 · 01:05 · usage input=10 output=2"
    )
    eq(workflow.hud_text({ status = "complete", count = 3, elapsed = 4 }), "✓ COMPLETE · 3 steps · 00:04")
    eq(workflow.hud_text({ status = "abort", reason = "error: boom" }), "✗ ABORT (error: boom)")
  end,

  ["abort_kind: maps abort causes"] = function()
    eq(workflow.abort_kind({}, nil), "abortRequested")
    eq(workflow.abort_kind({ rules = { { marker = "A", next = "B" } } }, nil), "markerMissing")
    eq(workflow.abort_kind({ rules = { { marker = "A", next = "ABORT" } } }, "A"), "abortRequested")
    eq(workflow.abort_kind({ rules = { { marker = "A", next = "B" } } }, "Z"), "markerMissing")
    eq(workflow.abort_kind({ rules = { { marker = "A", next = "B" } } }, "A"), nil)
  end,

  ["run: emits live HUD per step and final complete HUD"] = function()
    local env = fake_env({ "plan-ish", "ok\n[APPROVE]" })
    workflow.run(def(), "t", "TASK", env)
    eq(#env.huds, 2)
    eq(env.huds[1].status, "live")
    eq(env.huds[1].step, "a")
    eq(env.huds[1].count, 1)
    eq(env.huds[2].step, "b")
    eq(env.huds[2].count, 2)
    eq(env.finished.result, "COMPLETE")
    eq(env.finished.hud.status, "complete")
    eq(env.finished.hud.count, 2)
  end,

  ["run: accumulates usage across steps and reports it in the summary"] = function()
    local env = fake_env({
      { text = "impl", usage = { input_tokens = 10, output_tokens = 2 } },
      { text = "ok\n[APPROVE]", usage = { input_tokens = 5, output_tokens = 1 } },
    })
    workflow.run(def(), "t", "TASK", env)
    eq(env.finished.usage, { input = 15, output = 3, cached_read = 0, cached_write = 0 })
    assert(has_line(env, "elapsed: 00:00 / usage: input=15 output=3"))
  end,

  ["run: abort captures resume position and pre-failure vars"] = function()
    local env = fake_env({ "impl", "bad text" })
    workflow.run(def(), "t", "TASK", env)
    local info = env.finished
    eq(info.result, "ABORT")
    eq(info.reason_kind, "markerMissing")
    eq(info.hud.status, "abort")
    eq(info.hud.reason, "no marker found in step 'b'")
    eq(info.resume.index, 2)
    eq(info.resume.count, 2)
    eq(info.resume.vars.previous_response, "impl")
    eq(info.last_rules.step, "b")
    eq(info.last_rules.marker, nil)
  end,

  ["run: abort causes map to reason kinds"] = function()
    local api = fake_env({ { error = "boom" } })
    workflow.run(def(), "t", "TASK", api)
    eq(api.finished.reason_kind, "apiError")
    eq(api.finished.resume.index, 1)

    local stopped = fake_env({ { error = "x" } }, { cancelled = true })
    workflow.run(def(), "t", "TASK", stopped)
    eq(stopped.finished.reason_kind, "userStop")

    local unknown = fake_env({ "impl", "wat\n[NOPE]" })
    workflow.run(def(), "t", "TASK", unknown)
    eq(unknown.finished.reason_kind, "markerMissing")

    local explicit = { steps = { { name = "a", persona = "p", instruction = "A", next = "ABORT" } } }
    local req = fake_env({ "x" })
    workflow.run(explicit, "t", "TASK", req)
    eq(req.finished.reason_kind, "abortRequested")
    eq(req.finished.resume.index, 1)
  end,

  ["run: summary shows last rule, candidates, and gA guidance"] = function()
    local env = fake_env({ "impl", "ok\n[APPROVE]" }, {
      candidates = { count = 2, files = { "a.lua", "b.lua" } },
    })
    workflow.run(def(), "t", "TASK", env)
    assert(has_line(env, "reason: (none)"))
    assert(has_line(env, "last rule: b [APPROVE] → COMPLETE"))
    assert(has_line(env, "適用候補: 2 ブロック / 対象ファイル: a.lua, b.lua"))
    assert(has_line(env, "gA で適用候補を確認できます（自動適用はしません）。"))
    eq(env.finished.candidates.count, 2)

    local none = fake_env({ "impl", "ok\n[APPROVE]" })
    workflow.run(def(), "t", "TASK", none)
    assert(has_line(none, "last rule: b [APPROVE] → COMPLETE"))
    assert(has_line(none, "適用候補: 0 ブロック / 対象ファイル: (none)"))
    assert(has_line(none, "gA で確認できる変更ブロックはありません。"))
  end,

  ["run: resume re-executes the failed step with (再開) and pre-failure vars"] = function()
    local first = fake_env({ "impl", "bad" })
    workflow.run(def(), "t", "TASK", first)
    local r = first.finished.resume

    local second = fake_env({ "ok\n[APPROVE]" })
    workflow.run(def(), "t", "TASK", second, {
      start_index = r.index,
      is_retry = true,
      count = r.count,
      max_steps = r.max_steps,
      vars = r.vars,
    })
    eq(#second.requests, 1)
    eq(second.requests[1].step, "b")
    assert(second.requests[1].text:find("B impl / impl / 2", 1, true))
    assert(has_line(second, "### [2/5] b (m) (再開)"))
    assert(has_line(second, "--- workflow: t (resume) ---"))
    assert(not has_line(second, "a → b"))
    assert(has_line(second, "--- workflow: COMPLETE (2 steps) ---"))
    eq(second.finished.count, 2)
  end,

  ["run: max_steps resume starts the unexecuted next step as a new step"] = function()
    local d = {
      max_steps = 1,
      steps = {
        { name = "a", persona = "p", instruction = "A" },
        { name = "b", persona = "p", instruction = "B{previous_response}" },
      },
    }
    local first = fake_env({ "A-out" })
    workflow.run(d, "t", "T", first)
    eq(#first.requests, 1)
    local info = first.finished
    eq(info.reason_kind, "maxSteps")
    local r = info.resume
    eq(r.index, 2)
    eq(r.count, 1)
    eq(r.vars.previous_response, "A-out")

    local second = fake_env({ "B-result" })
    workflow.run(d, "t", "T", second, {
      start_index = r.index,
      is_retry = false,
      count = r.count,
      max_steps = 5,
      vars = r.vars,
    })
    eq(second.requests[1].step, "b")
    assert(second.requests[1].text:find("BA-out", 1, true))
    assert(has_line(second, "### [2/5] b (m)"))
    assert(not has_line(second, "(再開)"))
    assert(has_line(second, "--- workflow: t (resume) ---"))
    assert(has_line(second, "--- workflow: COMPLETE (2 steps) ---"))
  end,
}
