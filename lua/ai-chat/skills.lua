local M = {}

local SKILL_FILE = "SKILL.md"

-- home を省略した場合は環境変数から補う（呼び出し側は通常 cwd だけを渡す）。
local function roots(cwd, home)
  home = home or vim.env.HOME
  local list = {}
  if type(home) == "string" and home ~= "" then
    table.insert(list, { source = "personal", dir = home .. "/.claude/skills" })
  end
  table.insert(list, { source = "project", dir = cwd .. "/.claude/skills" })
  return list
end

-- 前後の対になった引用符を外す。
local function unquote(value)
  local q = value:match("^([\"'])")
  if q and #value >= 2 and value:sub(-1) == q then
    return value:sub(2, -2)
  end
  return value
end

-- 改行・連続空白を 1 つの空白にまとめ、system / 一覧で行が崩れないようにする。
local function one_line(text, max)
  text = text:gsub("%s+", " ")
  if max and vim.fn.strchars(text) > max then
    text = vim.fn.strcharpart(text, 0, max) .. "…"
  end
  return text
end

-- トークンのキーはディレクトリ名だけを受け付ける。パス操作を混ぜない。
local function is_simple_name(name)
  return type(name) == "string" and name ~= "" and name ~= "." and name ~= ".."
    and not name:find("[/\\]")
end

-- front matter は行頭 `key: value` と `|` / `>` のブロックスカラーだけを読む。それ以外のインデント行は無効にする。
local function parse_front_matter(lines)
  if #lines == 0 or vim.trim(lines[1]) ~= "---" then
    return nil, "missing front matter"
  end
  local close
  for i = 2, #lines do
    if vim.trim(lines[i]) == "---" then
      close = i
      break
    end
  end
  if not close then return nil, "unterminated front matter" end

  local meta = {}
  local i = 2
  while i < close do
    local line = lines[i]
    if line:match("^%s+%S") then
      return nil, "unsupported multi-line front matter"
    end
    local key, value = line:match("^([%w_-]+):%s*(.*)$")
    i = i + 1
    if key and value:match("^[|>][+-]?%s*$") then
      -- ブロックスカラー: 直後のインデント行（空行を含む）を空白 1 つで連結する。
      local parts = {}
      while i < close and (lines[i] == "" or lines[i]:match("^%s")) do
        local text = vim.trim(lines[i])
        if text ~= "" then table.insert(parts, text) end
        i = i + 1
      end
      meta[key] = table.concat(parts, " ")
    elseif key then
      meta[key] = unquote(vim.trim(value))
    end
  end

  return {
    name = meta.name,
    description = meta.description,
    body = table.concat(lines, "\n", close + 1),
  }
end

local function read_skill(root_dir, dir_name)
  local dir = root_dir .. "/" .. dir_name
  if vim.fn.isdirectory(dir) ~= 1 then return nil end

  local path = dir .. "/" .. SKILL_FILE
  if vim.fn.filereadable(path) ~= 1 then
    return { valid = false, reason = SKILL_FILE .. " not found", path = path }
  end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or type(lines) ~= "table" then
    return { valid = false, reason = SKILL_FILE .. " is not readable", path = path }
  end

  local meta, err = parse_front_matter(lines)
  if not meta then
    return { valid = false, reason = err, path = path }
  end
  local display_name = vim.trim(meta.name or "")
  local description = vim.trim(meta.description or "")
  if display_name == "" then
    return { valid = false, reason = "missing front matter name", path = path }
  end
  if description == "" then
    return { valid = false, reason = "missing front matter description", path = path }
  end

  return {
    valid = true,
    display_name = display_name,
    description = description,
    body = meta.body,
    path = path,
  }
end

local function sorted_keys(all)
  local set = {}
  for name in pairs(all.personal) do set[name] = true end
  for name in pairs(all.project) do set[name] = true end
  local names = {}
  for name in pairs(set) do table.insert(names, name) end
  table.sort(names)
  return names
end

-- personal に有効な同名スキルがあればそれを、なければ project の有効な同名を返す。
local function selected(all, name)
  local personal = all.personal[name]
  if personal and personal.valid then return personal end
  local project = all.project[name]
  if project and project.valid then return project end
  return nil
end

-- 各探索元の直下ディレクトリを走査し、有効・無効を問わず SKILL.md を持つ候補を集める。
-- nested ディレクトリや親ディレクトリは見ない。
function M.collect(cwd, home)
  local result = { personal = {}, project = {} }
  for _, root in ipairs(roots(cwd, home)) do
    if vim.fn.isdirectory(root.dir) == 1 then
      local ok, names = pcall(vim.fn.readdir, root.dir)
      if not ok or type(names) ~= "table" then names = {} end
      table.sort(names)
      for _, dir_name in ipairs(names) do
        local read_ok, skill = pcall(read_skill, root.dir, dir_name)
        if read_ok and skill then
          skill.key = dir_name
          skill.source = root.source
          result[root.source][dir_name] = skill
        end
      end
    end
  end
  return result
end

-- 解決済みの有効スキルを名前順で返す（一覧・補完・system で共有）。
function M.scan(cwd, home)
  local all = M.collect(cwd, home)
  local out = {}
  for _, name in ipairs(sorted_keys(all)) do
    local skill = selected(all, name)
    if skill then
      table.insert(out, {
        key = name,
        name = skill.display_name,
        description = skill.description,
        body = skill.body,
        path = skill.path,
        source = skill.source,
      })
    end
  end
  return out
end

-- `@skill:<name>` の解決。成功時は skill、失敗時は error（unknown / invalid）。
function M.resolve(name, cwd, home)
  if not is_simple_name(name) then return { error = "unknown" } end

  local all = M.collect(cwd, home)
  local skill = selected(all, name)
  if skill then
    return {
      skill = {
        key = name,
        name = skill.display_name,
        description = skill.description,
        body = skill.body,
        path = skill.path,
        source = skill.source,
      },
    }
  end

  local personal = all.personal[name]
  local project = all.project[name]
  if personal or project then
    local reasons = {}
    if personal and personal.reason then table.insert(reasons, "personal: " .. personal.reason) end
    if project and project.reason then table.insert(reasons, "project: " .. project.reason) end
    local reason = #reasons == 1 and reasons[1]:gsub("^%a+: ", "") or table.concat(reasons, "; ")
    return { error = "invalid", reason = reason }
  end
  return { error = "unknown" }
end

-- 通常チャットの system にだけ載せるスキル一覧。有効なスキルが 0 件なら nil。
function M.prompt_index(cwd, home)
  local list = M.scan(cwd, home)
  if #list == 0 then return nil end

  local lines = {
    "## 利用可能なスキル",
    "",
    "次のスキルを利用できます。ユーザーがスキルを使いたいときは、回答でユーザーに `@skill:<name>` を含むプロンプトの送信を依頼してください。スキル本文は送信時に展開されます。",
    "",
  }
  for _, skill in ipairs(list) do
    table.insert(lines, ("- %s: %s（`@skill:%s`）"):format(
      one_line(skill.name, 80), one_line(skill.description, 300), skill.key))
  end
  return table.concat(lines, "\n")
end

-- 入力補完の候補。解決済みの有効スキルのディレクトリ名。
function M.valid_names(cwd, home)
  local names = {}
  for _, skill in ipairs(M.scan(cwd, home)) do
    table.insert(names, skill.key)
  end
  return names
end

-- /skills の表示用。両探索元の有効スキルを名前順・personal → project 順で返す。
function M.list(cwd, home)
  local all = M.collect(cwd, home)
  local entries = {}
  for _, name in ipairs(sorted_keys(all)) do
    local personal = all.personal[name]
    local project = all.project[name]
    local conflict = personal and personal.valid and project and project.valid
    if personal and personal.valid then
      table.insert(entries, {
        key = name,
        name = personal.display_name,
        description = personal.description,
        source = "personal",
        conflict = conflict and true or false,
        shadowed = false,
      })
    end
    if project and project.valid then
      table.insert(entries, {
        key = name,
        name = project.display_name,
        description = project.description,
        source = "project",
        conflict = conflict and true or false,
        shadowed = conflict and true or false,
      })
    end
  end
  return entries
end

function M.summary_lines(cwd, home)
  local entries = M.list(cwd, home)
  local lines = { "", "--- skills ---" }
  if #entries == 0 then
    table.insert(lines, "(none)")
  else
    for _, entry in ipairs(entries) do
      local label = entry.source
      if entry.conflict and entry.source == "personal" then
        label = label .. ", same name in project"
      end
      if entry.shadowed then label = label .. ", shadowed by personal" end
      if entry.key ~= entry.name then
        label = label .. ", @skill:" .. entry.key
      end
      table.insert(lines, ("- %s (%s): %s"):format(entry.name, label, entry.description))
    end
  end
  table.insert(lines, "")
  return lines
end

return M
