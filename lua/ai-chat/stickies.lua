local M = {}

local commands = require("ai-chat.commands")

-- プロジェクトローカルの既定スティッキーだけを対象にする（ユーザー全体の既定は扱わない）。
M.PATH = ".ai-chat/stickies.yaml"

local EXACT = {
  ["@buf"] = true,
  ["@bufs"] = true,
  ["@sel"] = true,
  ["@diag"] = true,
  ["@tree"] = true,
}

-- 引数必須の型。引数は空白を含まない 1 文字以上でなければならない。
local WITH_ARG = { "@file:", "@grep:", "@skill:", "@tree:" }

-- 有効な 9 種のトークンか。@tree 単独は有効で、@tree: などの引数空は無効。
function M.is_valid_token(token)
  if type(token) ~= "string" then return false end
  if EXACT[token] then return true end
  for _, prefix in ipairs(WITH_ARG) do
    if token:sub(1, #prefix) == prefix then
      local arg = token:sub(#prefix + 1)
      return arg ~= "" and not arg:find("%s")
    end
  end
  return false
end

-- YAML のプレーンスカラー 1 個を読む。サブセット外なら nil。
-- 前後の空白を除き、前後を " で囲んだ場合は引用符を外す。
local function parse_scalar(raw)
  local value = vim.trim(raw)
  if value:sub(1, 1) == '"' then
    if #value < 2 or value:sub(-1) ~= '"' then return nil end
    local inner = value:sub(2, -2)
    -- エスケープを持ち込まないため、内側の " はサブセット外とする。
    if inner:find('"') then return nil end
    return inner
  end
  if value:sub(1, 1) == "'" then return nil end

  local first = value:sub(1, 1)
  -- ブロック・フロー・アンカー・タグ・リテラルなどの YAML インジケータ。
  if first == "[" or first == "{" or first == "&" or first == "*" or first == "!"
    or first == "|" or first == ">" or first == "#" or first == "%" then
    return nil
  end
  -- 先頭の - / ? / : は直後が空白ならインデント・マッピング記法。
  if (first == "-" or first == "?" or first == ":") and value:sub(2, 2):match("%s") then
    return nil
  end
  -- インラインコメントとマッピングはサブセット外。
  if value:find("%s#") or value:find(": ") then return nil end
  return value
end

-- サブセット YAML を読み、stickies の生トークン列を出現順で返す。
-- 空行・行コメント・stickies: キー・- 値 以外を含む場合は nil（ファイル全体が無効）。
function M.parse(lines)
  local items = {}
  local seen_key = false
  local in_stickies = false
  for _, line in ipairs(lines) do
    line = line:gsub("\r$", "") -- CRLF 対応
    if vim.trim(line) == "" then
      -- 空行は許容
    elseif line:match("^%s*#") then
      -- 行コメントは許容
    else
      local key_value = line:match("^%s*stickies:%s*(.*)$")
      if key_value ~= nil then
        if seen_key then return nil end
        seen_key = true
        in_stickies = true
        -- stickies: の行に値がある（インライン配列・マップ）記法はサブセット外。
        if key_value ~= "" then return nil end
      else
        -- 値なしの "-" も空値として扱い、トークン単位の警告にする。
        local raw = line:match("^%s*%-%s+(.*)$") or line:match("^%s*%-$") and ""
        if raw == nil or not in_stickies then return nil end
        local value = parse_scalar(raw)
        if value == nil then return nil end
        table.insert(items, value)
      end
    end
  end
  if not seen_key then return nil end
  return items
end

-- 生トークン列を検証する。有効トークンは出現順・初出のみ残す。
-- @cmd: は 1 回の cmd 警告、その他の無効トークンは 1 個ずつ token 警告にする。
function M.validate(raw_tokens)
  local tokens, seen, notices = {}, {}, {}
  local cmd = false
  for _, token in ipairs(raw_tokens) do
    if type(token) == "string" and token:find("^@cmd:") then
      cmd = true
    elseif M.is_valid_token(token) then
      if not seen[token] then
        seen[token] = true
        table.insert(tokens, token)
      end
    else
      table.insert(notices, { kind = "token", token = token })
    end
  end
  if cmd then table.insert(notices, 1, { kind = "cmd" }) end
  return { tokens = tokens, notices = notices }
end

-- 選択範囲なしで開いたセッションに @sel が既定スティッキーとして入っているときの警告。
M.SEL_WARNING = "[ERROR] @sel in " .. M.PATH .. " has no selection (open the chat from a visual selection)"

-- 警告種別を出力ペインの [ERROR] 行にする。/pin と同じ文言は commands と共有する。
function M.notice_lines(notices)
  local lines = {}
  for _, notice in ipairs(notices) do
    if notice.kind == "trust" then
      table.insert(lines, "[info] " .. M.PATH .. ": not trusted (run :trust in the file to enable)")
    elseif notice.kind == "syntax" then
      table.insert(lines, "[ERROR] " .. M.PATH .. ": unsupported YAML syntax")
    elseif notice.kind == "cmd" then
      table.insert(lines, commands.CMD_PIN_ERROR)
    elseif notice.kind == "token" then
      local shown = notice.token
      if type(shown) ~= "string" or shown == "" then shown = "<empty>" end
      table.insert(lines, "[ERROR] invalid sticky token: " .. shown)
    end
  end
  return lines
end

function M.default_deps()
  return {
    filereadable = vim.fn.filereadable,
    secure_read = vim.secure.read,
  }
end

-- <cwd>/.ai-chat/stickies.yaml を読む。存在しなければ空で警告なし。
-- trust 拒否・サブセット外は空にし、警告種別を notices に積む。
-- 返り値の status は absent / untrusted / malformed / valid。
function M.load(cwd, deps)
  deps = deps or M.default_deps()
  local path = cwd .. "/" .. M.PATH
  if deps.filereadable(path) ~= 1 then
    return { status = "absent", tokens = {}, notices = {} }
  end
  local ok, content = pcall(deps.secure_read, path)
  if not ok or content == nil then
    return { status = "untrusted", tokens = {}, notices = { { kind = "trust" } } }
  end
  local raw = M.parse(vim.split(content, "\n", { plain = true }))
  if raw == nil then
    return { status = "malformed", tokens = {}, notices = { { kind = "syntax" } } }
  end
  local result = M.validate(raw)
  result.status = "valid"
  return result
end

return M
