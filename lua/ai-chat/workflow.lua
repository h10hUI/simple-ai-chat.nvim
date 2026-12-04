local M = {}

local RESERVED = { COMPLETE = true, ABORT = true }

M.NOTICE = table.concat({
  "この workflow 中はコマンドを実行できません。",
  "コマンドの実行やファイル一覧・検索をユーザーに依頼しないでください（`@cmd:` / `@tree` / `@grep:` の依頼も不要です）。",
  "与えられた情報だけで判断し、足りない情報があれば出力にその旨を明記してください。",
}, "\n")

M.default = {
  max_steps = 10,
  steps = {
    {
      name = "plan",
      persona = "あなたは設計担当です。コードの変更方針を立てますが、実装コードは書きません。",
      instruction = "次のタスクについて、変更方針と対象ファイルを箇条書きで整理してください。コードは書かないでください。\n\n## タスク\n{task}",
    },
    {
      name = "implement",
      persona = "あなたは実装担当です。計画に従って、最小限の変更を実装します。",
      instruction = "次のタスクを、計画に従って実装してください。変更は SEARCH/REPLACE 形式で出してください。\n\n## タスク\n{task}\n\n## 計画\n{previous_response}",
      edits = true,
    },
    {
      name = "review",
      persona = "あなたはコードレビュー担当です。問題点の指摘のみを行い、コードの書き直しはしません。指摘にコードブロックは使わず、文章で書いてください。",
      instruction = "次のタスクに対する実装をレビューしてください。バグ、仕様の取りこぼし、既存コードとの不整合があれば具体的に指摘してください。コード中の `TODO:` コメントは未決定部分の意図的な印なので指摘しないでください。問題がなければ承認、修正が必要なら指摘を具体的に書いて却下してください。\n\n## 機械検査の結果（フェンス・SEARCH/REPLACE の整合性）\n{edit_check}\n\nここに挙がった問題は必ず指摘して却下してください。\n\n## タスク\n{task}\n\n## 実装\n{last_edit}",
      rules = {
        { marker = "APPROVE", next = "COMPLETE" },
        { marker = "REJECT", next = "fix" },
      },
    },
    {
      name = "fix",
      persona = "あなたは修正担当です。レビューの指摘を反映して実装を直します。",
      instruction = "レビューの指摘を反映して、変更を出し直してください。変更は SEARCH/REPLACE 形式で、元のファイルに対する変更全体を出してください（前回の実装との差分ではありません）。\n\n## タスク\n{task}\n\n## 前回の実装\n{last_edit}\n\n## レビューの指摘\n{previous_response}",
      next = "review",
      edits = true,
    },
  },
}

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- {task} などのテンプレート変数を展開する。未知の変数はそのまま残す。
function M.render(template, vars)
  return (template:gsub("{([%w_]+)}", function(key)
    local v = vars[key]
    if v == nil then return nil end
    return tostring(v)
  end))
end

M.EDIT_CHECK_OK = "問題は検出されませんでした。"

-- validate_edit の結果を `{edit_check}` 用の文字列にする
function M.format_edit_check(problems)
  if #problems == 0 then return M.EDIT_CHECK_OK end
  local lines = {}
  for _, p in ipairs(problems) do table.insert(lines, "- " .. p) end
  return table.concat(lines, "\n")
end

-- 最後に現れる単独行のマーカー `[NAME]` を取り出す。
-- 返り値: マーカーを除いた本文, マーカー名（無ければ nil）
function M.parse_marker(text)
  local lines = vim.split(text, "\n", { plain = true })
  for i = #lines, 1, -1 do
    local marker = lines[i]:match("^%[(%u[%u_]*)%]%s*$")
    if marker then
      table.remove(lines, i)
      return (table.concat(lines, "\n"):gsub("%s+$", "")), marker
    end
  end
  return text, nil
end

function M.find_step(def, name)
  for i, step in ipairs(def.steps) do
    if step.name == name then return i, step end
  end
  return nil
end

-- 定義の検証。問題があればメッセージを、無ければ nil を返す。
function M.validate(def)
  if type(def) ~= "table" then return "definition must be a table" end
  if def.max_steps ~= nil and (type(def.max_steps) ~= "number" or def.max_steps < 1) then
    return "max_steps must be a positive number"
  end
  if type(def.steps) ~= "table" or #def.steps == 0 then
    return "steps must be a non-empty list"
  end
  local names = {}
  for i, step in ipairs(def.steps) do
    local where = "steps[" .. i .. "]"
    if type(step) ~= "table" then return where .. " must be a table" end
    if type(step.name) ~= "string" or step.name == "" then return where .. ".name is required" end
    if RESERVED[step.name] then return where .. ".name must not be " .. step.name end
    if names[step.name] then return "duplicate step name: " .. step.name end
    names[step.name] = true
    if type(step.persona) ~= "string" then return where .. ".persona is required" end
    if type(step.instruction) ~= "string" then return where .. ".instruction is required" end
  end
  local function check_target(target, where)
    if type(target) ~= "string" then return where .. " must be a string" end
    if not RESERVED[target] and not names[target] then
      return where .. ": unknown step '" .. target .. "'"
    end
  end
  for _, step in ipairs(def.steps) do
    if step.next ~= nil then
      local err = check_target(step.next, "step '" .. step.name .. "'.next")
      if err then return err end
    end
    if step.rules ~= nil then
      if type(step.rules) ~= "table" or #step.rules == 0 then
        return "step '" .. step.name .. "'.rules must be a non-empty list"
      end
      for j, rule in ipairs(step.rules) do
        local where = "step '" .. step.name .. "'.rules[" .. j .. "]"
        if type(rule) ~= "table" or type(rule.marker) ~= "string" or not rule.marker:match("^%u[%u_]*$") then
          return where .. ".marker must be an upper-case name"
        end
        local err = check_target(rule.next, where .. ".next")
        if err then return err end
      end
    end
  end
  return nil
end

-- step の instruction を展開し、rules があればマーカー出力の指示を末尾に足す。
function M.build_instruction(step, vars)
  local text = M.render(step.instruction, vars)
  if step.rules and #step.rules > 0 then
    local markers, seen = {}, {}
    for _, rule in ipairs(step.rules) do
      if not seen[rule.marker] then
        seen[rule.marker] = true
        table.insert(markers, "[" .. rule.marker .. "]")
      end
    end
    text = text
      .. "\n\n最後の行に、次のいずれか 1 つだけを単独の行として出力してください：\n"
      .. table.concat(markers, " / ")
  end
  return text
end

-- 次の遷移先を決める。返り値: 遷移先（step 名 / "COMPLETE" / "ABORT"）, ABORT の理由
function M.next_step(def, step, marker)
  local target
  if step.rules then
    if not marker then
      return "ABORT", "no marker found in step '" .. step.name .. "'"
    end
    for _, rule in ipairs(step.rules) do
      if rule.marker == marker then
        target = rule.next
        break
      end
    end
    if not target then
      return "ABORT", "unknown marker [" .. marker .. "] in step '" .. step.name .. "'"
    end
  elseif step.next then
    target = step.next
  else
    local idx = M.find_step(def, step.name)
    local following = idx and def.steps[idx + 1]
    target = following and following.name or "COMPLETE"
  end
  if target == "ABORT" then
    return "ABORT", "step '" .. step.name .. "' requested ABORT"
  end
  if target == "COMPLETE" then return "COMPLETE" end
  if not M.find_step(def, target) then
    return "ABORT", "unknown step '" .. target .. "'"
  end
  return target
end

-- ビルトイン < グローバル < ローカル の順にマージする。
-- 返り値: { [name] = { def = ..., source = "builtin"|"global"|"local" } }
function M.merge(global, localdefs)
  local map = {}
  local function add(source, defs)
    for name, def in pairs(defs or {}) do
      map[name] = { def = def, source = source }
    end
  end
  add("builtin", { default = M.default })
  add("global", global)
  add("local", localdefs)
  return map
end

-- <cwd>/.ai-chat/workflows.lua を読む（vim.secure.read で trust 確認を通す）。
-- 返り値: テーブル / nil（無い・拒否）, エラーメッセージ（評価に失敗した場合）
function M.load_local()
  local path = vim.fn.getcwd() .. "/.ai-chat/workflows.lua"
  if vim.fn.filereadable(path) == 0 then return nil end
  local content = vim.secure.read(path)
  if not content then return nil end
  local chunk, err = (loadstring or load)(content, "@" .. path)
  if not chunk then return nil, err end
  local ok, result = pcall(chunk)
  if not ok then return nil, tostring(result) end
  if type(result) ~= "table" then return nil, "must return a table" end
  return result
end

function M.resolve(opts)
  local localdefs, err = M.load_local()
  return M.merge(opts.workflows, localdefs), err
end

function M.list_lines(map)
  local names = vim.tbl_keys(map)
  table.sort(names)
  local lines = { "", "--- workflows ---" }
  for _, name in ipairs(names) do
    table.insert(lines, ("  %s (%s)"):format(name, map[name].source))
  end
  table.insert(lines, "")
  return lines
end

-- `/workflow` の引数を (workflow 名, task) に分ける。引数が空なら nil。
function M.parse_args(full_rest, map)
  local text = trim(full_rest or "")
  if text == "" then return nil end
  local first, rest = text:match("^(%S+)%s*(.*)$")
  if map[first] then return first, trim(rest) end
  return "default", text
end

-- 経過秒数を MM:SS にする。
function M.format_elapsed(seconds)
  local s = math.max(0, math.floor(seconds or 0))
  return ("%02d:%02d"):format(math.floor(s / 60), s % 60)
end

-- HUD / サマリ用の usage 表記。既存の usage 行と同じ順序・省略規則にする。
function M.format_usage(usage)
  usage = usage or {}
  local parts = { "input=" .. (usage.input or 0) }
  if usage.cached_read and usage.cached_read > 0 then
    table.insert(parts, "cached_read=" .. usage.cached_read)
  end
  if usage.cached_write and usage.cached_write > 0 then
    table.insert(parts, "cached_write=" .. usage.cached_write)
  end
  table.insert(parts, "output=" .. (usage.output or 0))
  return table.concat(parts, " ")
end

-- 開始時に出す step チェーン。rules はマーカーと遷移先を併記する。
function M.step_chain(def)
  local parts = {}
  for _, step in ipairs(def.steps) do
    local label = step.name
    if step.rules and #step.rules > 0 then
      local rules = {}
      for _, rule in ipairs(step.rules) do
        table.insert(rules, rule.marker .. "→" .. rule.next)
      end
      label = label .. " (" .. table.concat(rules, " / ") .. ")"
    elseif step.next then
      label = label .. " (→" .. step.next .. ")"
    end
    table.insert(parts, label)
  end
  return table.concat(parts, " → ")
end

-- HUD スナップショットを出力 winbar 用の 1 行にする。
function M.hud_text(hud)
  if not hud then return "" end
  if hud.status == "live" then
    return ("▶ %s · %s · %d/%d · %s · usage %s"):format(
      hud.name,
      hud.step or "-",
      hud.count,
      hud.limit,
      M.format_elapsed(hud.elapsed),
      M.format_usage(hud.usage)
    )
  elseif hud.status == "complete" then
    return ("✓ COMPLETE · %d steps · %s"):format(hud.count, M.format_elapsed(hud.elapsed))
  elseif hud.status == "abort" then
    return ("✗ ABORT (%s)"):format(hud.reason or "")
  end
  return ""
end

local function last_rule_text(last_rules)
  if not last_rules then return "last rule: (none)" end
  if not last_rules.marker then
    return ("last rule: %s (no marker)"):format(last_rules.step)
  end
  return ("last rule: %s [%s] → %s"):format(last_rules.step, last_rules.marker, last_rules.target)
end

-- 終了サマリ。COMPLETE / ABORT を同じ関数・同じ info から作る。
function M.summary_lines(info)
  local count = info.count or 0
  local lines = { "", ("--- workflow: %s (%d steps) ---"):format(info.result, count) }
  if info.result == "ABORT" then
    table.insert(lines, info.reason or "")
  else
    table.insert(lines, "reason: (none)")
  end
  table.insert(lines, last_rule_text(info.last_rules))
  table.insert(lines, ("elapsed: %s / usage: %s"):format(
    M.format_elapsed(info.elapsed), M.format_usage(info.usage)))
  local candidates = info.candidates or { count = 0, files = {} }
  local files = (#candidates.files > 0) and table.concat(candidates.files, ", ") or "(none)"
  table.insert(lines, ("適用候補: %d ブロック / 対象ファイル: %s"):format(candidates.count, files))
  if candidates.count >= 1 then
    table.insert(lines, "gA で適用候補を確認できます（自動適用はしません）。")
  else
    table.insert(lines, "gA で確認できる変更ブロックはありません。")
  end
  table.insert(lines, "")
  return lines
end

-- ABORT の内部理由。復帰位置の決定にだけ使う。
function M.abort_kind(step, marker)
  if not step.rules or #step.rules == 0 then return "abortRequested" end
  if not marker then return "markerMissing" end
  for _, rule in ipairs(step.rules) do
    if rule.marker == marker then
      if rule.next == "ABORT" then return "abortRequested" end
      return nil
    end
  end
  return "markerMissing"
end

-- workflow の実行ループ。
-- env:
--   model_for(step)                  step で使うモデル名
--   request(step, user_text, cb)     1 回のリクエスト。cb = { on_complete(text), on_error(msg), on_usage(usage) }
--   print(lines)                     出力ペインへの追記
--   mark_edit_start()                gA の対象範囲の起点を記録
--   check_edit(text)                 edits step の出力の機械検査。問題の説明のリストを返す（任意）
--   is_cancelled()                   ユーザーが中断したか
--   hud(snapshot)                    HUD スナップショットの通知（任意）
--   finish(info)                     終了通知（任意）
--   candidates()                     適用候補（任意）
--   now()                            現在時刻（任意。既定 os.time）
--   on_end()                         終了通知（任意）
-- opts（復帰用、任意）:
--   start_index, is_retry, count, max_steps, vars, elapsed_base, usage_base
function M.run(def, name, task, env, opts)
  opts = opts or {}
  local max_steps = opts.max_steps or def.max_steps or 10
  local now = env.now or os.time
  local started_at = now() - (opts.elapsed_base or 0)

  local vars = {
    task = task,
    previous_response = "",
    last_edit = "",
    edit_check = "",
    iteration = 0,
  }
  if opts.vars then
    for k, v in pairs(opts.vars) do vars[k] = v end
    vars.task = task
  end
  local count = opts.count or 0
  local usage = { input = 0, output = 0, cached_read = 0, cached_write = 0 }
  if opts.usage_base then
    for k, v in pairs(opts.usage_base) do usage[k] = v end
  end

  local finished = false
  local current_step, current_index, current_vars_before
  local last_rules

  local function snapshot(status)
    return {
      status = status,
      name = name,
      step = current_step and current_step.name or nil,
      count = count,
      limit = max_steps,
      elapsed = math.max(0, now() - started_at),
      usage = vim.deepcopy(usage),
    }
  end

  local function emit_hud(status)
    if env.hud then env.hud(snapshot(status)) end
  end

  local function finish(result, reason, kind)
    if finished then return end
    finished = true
    local candidates = env.candidates and env.candidates() or { count = 0, files = {}, blocks = {} }
    local elapsed = math.max(0, now() - started_at)
    local hud = {
      status = result == "COMPLETE" and "complete" or "abort",
      name = name,
      step = current_step and current_step.name or nil,
      count = count,
      limit = max_steps,
      elapsed = elapsed,
      usage = vim.deepcopy(usage),
      reason = reason,
    }
    local info = {
      result = result,
      reason = reason,
      reason_kind = kind,
      name = name,
      def = def,
      task = task,
      count = count,
      max_steps = max_steps,
      elapsed = elapsed,
      usage = vim.deepcopy(usage),
      last_rules = last_rules,
      candidates = candidates,
      hud = hud,
    }
    if result == "ABORT" and current_index and def.steps[current_index] then
      info.resume = {
        name = name,
        def = def,
        task = task,
        index = current_index,
        count = count,
        max_steps = max_steps,
        reason_kind = kind,
        vars = vim.deepcopy(current_vars_before or vars),
      }
    end
    env.print(M.summary_lines(info))
    if env.finish then env.finish(info) end
    if env.on_end then env.on_end() end
  end

  local run_step
  run_step = function(step, index, is_retry)
    current_step = step
    current_index = index
    current_vars_before = {
      task = vars.task,
      previous_response = vars.previous_response,
      last_edit = vars.last_edit,
      edit_check = vars.edit_check,
      iteration = vars.iteration,
    }
    if not is_retry then
      if count >= max_steps then
        return finish("ABORT", ("max_steps (%d) reached"):format(max_steps), "maxSteps")
      end
      count = count + 1
    end
    vars.iteration = count
    local heading = ("### [%d/%d] %s (%s)"):format(count, max_steps, step.name, env.model_for(step))
    if is_retry then heading = heading .. " (再開)" end
    env.print({ "", heading, "" })
    emit_hud("live")
    if step.edits then env.mark_edit_start() end

    local handled = false
    env.request(step, M.build_instruction(step, vars), {
      on_usage = function(u)
        if type(u) ~= "table" then return end
        usage.input = usage.input + (u.input_tokens or 0)
        usage.output = usage.output + (u.output_tokens or 0)
        usage.cached_read = usage.cached_read + (u.cache_read_input_tokens or 0)
        usage.cached_write = usage.cached_write + (u.cache_creation_input_tokens or 0)
        emit_hud("live")
      end,
      on_complete = function(text)
        if handled then return end
        handled = true
        local body, marker = M.parse_marker(text)
        vars.previous_response = body
        if step.edits then
          vars.last_edit = body
          if env.check_edit then
            vars.edit_check = M.format_edit_check(env.check_edit(body))
            if vars.edit_check ~= M.EDIT_CHECK_OK then
              env.print(vim.split("\n[edit check]\n" .. vars.edit_check .. "\n", "\n", { plain = true }))
            end
          end
        end
        local target, reason = M.next_step(def, step, marker)
        if step.rules then
          last_rules = { step = step.name, marker = marker, target = target }
        end
        if target == "COMPLETE" then
          finish("COMPLETE")
        elseif target == "ABORT" then
          finish("ABORT", reason, M.abort_kind(step, marker))
        else
          local next_index, next_step = M.find_step(def, target)
          run_step(next_step, next_index, false)
        end
      end,
      on_error = function(msg)
        if handled then return end
        handled = true
        if env.is_cancelled() then
          finish("ABORT", "stopped by user", "userStop")
        else
          finish("ABORT", "error: " .. msg, "apiError")
        end
      end,
    })
  end

  local start_index = opts.start_index or 1
  local first = def.steps[start_index]
  if not first then
    finish("ABORT", "invalid resume position", "abortRequested")
    return
  end
  if opts.start_index then
    env.print({ "", ("--- workflow: %s (resume) ---"):format(name) })
  else
    env.print({ "", ("--- workflow: %s ---"):format(name), M.step_chain(def) })
  end
  run_step(first, start_index, opts.is_retry == true)
end

return M
