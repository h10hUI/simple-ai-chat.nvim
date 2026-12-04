local M = {}

-- 補完する @ トークン。extract_tokens が認識する 9 種類と一致させる。
local TOKENS = { "@buf", "@bufs", "@sel", "@diag", "@file:", "@tree", "@grep:", "@cmd:", "@skill:" }

local FILE_PREFIX = "@file:"
local TREE_PREFIX = "@tree:"
local GREP_PREFIX = "@grep:"
local SKILL_PREFIX = "@skill:"

-- カーソル前の文字列を文脈に分類する純粋関数。
-- before: 現在行の先頭からカーソルまで
-- is_first_line: カーソルがバッファの 1 行目にあるか
-- 返り値: kind ("command" | "file" | "tree" | "skill" | "token" | "none"), start（0 始まりのバイト位置）
function M.classify(before, is_first_line)
  before = before or ""

  -- command: 1 行目のみ。先頭の空白を許し、`/` の直後から補完する。
  if is_first_line and before:match("^%s*/%S*$") then
    local pos = before:find("/", 1, true)
    return "command", pos
  end

  -- 末尾の非空白トークンを見る。
  local tok_start = before:find("%S+$")
  local tok = tok_start and before:sub(tok_start) or ""

  -- file: @file: の後ろ。token より先に判定する。
  if tok_start and tok:sub(1, #FILE_PREFIX) == FILE_PREFIX then
    return "file", (tok_start - 1) + #FILE_PREFIX
  end

  -- tree: @tree: の後ろはディレクトリ候補。token より先に判定する。
  if tok_start and tok:sub(1, #TREE_PREFIX) == TREE_PREFIX then
    return "tree", (tok_start - 1) + #TREE_PREFIX
  end

  -- grep: @grep: の後ろは候補を出さない（パターン入力のため）。
  if tok_start and tok:sub(1, #GREP_PREFIX) == GREP_PREFIX then
    return "none", -3
  end

  -- skill: @skill: の後ろ。token より先に判定する。
  if tok_start and tok:sub(1, #SKILL_PREFIX) == SKILL_PREFIX then
    return "skill", (tok_start - 1) + #SKILL_PREFIX
  end

  -- token: `@` が行頭または空白の直後にあり、9 種類のいずれかの接頭辞であること。
  if tok_start and tok:sub(1, 1) == "@" then
    local at_boundary = tok_start == 1 or before:sub(tok_start - 1, tok_start - 1):match("%s")
    if at_boundary then
      for _, t in ipairs(TOKENS) do
        if t:sub(1, #tok) == tok then
          return "token", tok_start - 1
        end
      end
    end
  end

  return "none", -3
end

-- 文脈と入力済み prefix から候補を列挙する。
function M.candidates(kind, prefix, deps)
  deps = deps or M.default_deps()
  prefix = prefix or ""
  local out = {}

  if kind == "command" then
    for _, name in ipairs(deps.command_names()) do
      if name:sub(1, #prefix) == prefix then
        table.insert(out, name)
      end
    end
  elseif kind == "token" then
    for _, t in ipairs(TOKENS) do
      if t:sub(1, #prefix) == prefix then
        table.insert(out, t)
      end
    end
  elseif kind == "file" then
    for _, path in ipairs(deps.file_complete(prefix)) do
      -- extract_tokens は @file:(%S+) で解析するため、空文字と空白を含む候補は出さない。
      if path ~= "" and not path:find("%s") then
        table.insert(out, path)
      end
    end
  elseif kind == "tree" then
    for _, path in ipairs(deps.dir_complete(prefix)) do
      -- extract_tokens は @tree:(%S+) で解析するため、空文字と空白を含む候補は出さない。
      if path ~= "" and not path:find("%s") then
        table.insert(out, path)
      end
    end
  elseif kind == "skill" then
    for _, name in ipairs(deps.skill_names()) do
      -- extract_tokens は @skill:(%S+) で解析するため、空文字と空白を含む候補は出さない。
      if name ~= "" and not name:find("%s") and name:sub(1, #prefix) == prefix then
        table.insert(out, name)
      end
    end
  end

  return out
end

function M.default_deps()
  return {
    command_names = function()
      return require("ai-chat.commands").names()
    end,
    file_complete = function(prefix)
      return vim.fn.getcompletion(prefix, "file")
    end,
    dir_complete = function(prefix)
      return vim.fn.getcompletion(prefix, "dir")
    end,
    skill_names = function()
      return require("ai-chat.skills").valid_names(vim.fn.getcwd())
    end,
  }
end

-- 入力バッファの omnifunc。<C-x><C-o> から呼ばれる。
function M.omnifunc(findstart, base)
  local line = vim.api.nvim_get_current_line()
  local col = vim.fn.col(".") -- 1 始まりのバイト位置（挿入位置）
  local before = line:sub(1, col - 1)
  local kind, start = M.classify(before, vim.fn.line(".") == 1)

  if findstart == 1 then
    return start
  end
  if kind == "none" then
    return {}
  end
  return M.candidates(kind, base or "", M.default_deps())
end

return M
