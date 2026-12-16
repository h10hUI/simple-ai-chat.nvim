local M = {}

local handlers = {}

function handlers.clear(state, _, _, ctx)
  state.messages = {}
  state.last_prompt = nil
  state.summary = nil
  state.workflow_edit_start = nil
  state.hud = nil
  state.resume = nil
  state.resume_pending = nil
  ctx.append_output_lines({ "", "--- cleared ---", "" })
  ctx.update_output_winbar()
end

function handlers.quit(_, _, _, ctx)
  ctx.destroy()
end

local function contains(list, v)
  for _, x in ipairs(list) do
    if x == v then return true end
  end
  return false
end

-- スティッキーに固定できるトークンか。@cmd は送信のたびに再実行されるため固定不可。
-- /pin と gp（chat.pin）の両入口がこの述語を共有する。
function M.is_pinnable(token)
  return not token:find("^@cmd:")
end

-- /pin と既定スティッキー読み込み（stickies.notice_lines）が共有する拒否文言。
M.CMD_PIN_ERROR = "[ERROR] @cmd cannot be pinned"

function handlers.pin(state, args, _, ctx)
  for _, t in ipairs(args) do
    if not M.is_pinnable(t) then
      ctx.append_output_lines({ "", M.CMD_PIN_ERROR, "" })
    elseif not contains(state.stickies, t) then
      table.insert(state.stickies, t)
    end
  end
  ctx.update_winbar()
end

function handlers.unpin(state, args, _, ctx)
  if #args == 0 then
    state.stickies = {}
  else
    local set = {}
    for _, a in ipairs(args) do set[a] = true end
    local new = {}
    for _, t in ipairs(state.stickies) do
      if not set[t] then table.insert(new, t) end
    end
    state.stickies = new
  end
  ctx.update_winbar()
end

function handlers.model(state, args, _, ctx)
  if #args == 0 then
    ctx.append_output_lines({ "", "--- model: " .. ctx.current_model() .. " ---", "" })
    return
  end
  state.session_model = args[1]
  ctx.append_output_lines({ "", "--- model: " .. args[1] .. " ---", "" })
end

function handlers.system(state, _, rest, ctx)
  state.system = rest or ""
  local display = state.system
  if display == "" then display = "(cleared)" end
  ctx.append_output_lines({ "", "--- system: " .. display .. " ---", "" })
end

function handlers.workflow(_, _, _, ctx, full_rest)
  ctx.run_workflow(full_rest)
end

function handlers.retry(_, _, _, ctx, full_rest)
  ctx.retry(full_rest)
end

function handlers.compact(_, _, _, ctx, full_rest)
  ctx.compact(full_rest)
end

function handlers.skills(_, _, _, ctx)
  ctx.append_output_lines(ctx.list_skills())
end

-- 入力補完用に、登録済みコマンド名を昇順で返す。
function M.names()
  local names = {}
  for name in pairs(handlers) do
    table.insert(names, name)
  end
  table.sort(names)
  return names
end

function M.handle(prompt, state, ctx)
  local first_line = prompt:match("^([^\n]*)")
  local cmd, rest = first_line:match("^/(%S+)%s*(.*)$")
  if not cmd then return false end

  local handler = handlers[cmd]
  if not handler then
    ctx.append_output_lines({ "", "[ERROR] unknown command: /" .. cmd, "" })
    return true
  end

  local args = {}
  for arg in (rest or ""):gmatch("%S+") do
    table.insert(args, arg)
  end

  -- 複数行のプロンプトでも 2 行目以降を含めた「コマンド名以降の全文」
  local full_rest = prompt:match("^/%S+[ \t]*(.*)$") or ""

  handler(state, args, rest or "", ctx, full_rest)
  return true
end

return M
