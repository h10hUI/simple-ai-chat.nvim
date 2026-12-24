local eq = require("helper").eq
local context = require("ai-chat.context")
local skills = require("ai-chat.skills")

-- スキル解決だけを差し替え、実ファイルに依存せず展開結果を検証する。
local function with_resolve(impl, fn)
  local orig = skills.resolve
  skills.resolve = impl
  local ok, err = pcall(fn)
  skills.resolve = orig
  if not ok then error(err) end
end

local function temp_dir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  return dir
end

local function write_file(path, body)
  vim.fn.writefile({ body }, path)
end

local function fake_deps(run, now)
  return { run = run, now_ms = now or function() return 0 end }
end

-- 非同期の展開を待ち、(content, display_blocks) を返す。
local function build(prompt, state, deps, context_opts)
  local content, display
  context.build_user_content(prompt, state, deps, context_opts, function(c, d)
    assert(content == nil, "on_done called twice")
    content, display = c, d
  end)
  assert(vim.wait(5000, function() return content ~= nil end, 5), "expansion did not finish")
  return content, display
end

-- 既定の run をコルーチン内で実行し、結果を待つ。
local function run(...)
  local args = { ... }
  local value
  local co = coroutine.create(function() value = context.default_deps().run(unpack(args)) end)
  local _, start = assert(coroutine.resume(co))
  start(function(...) assert(coroutine.resume(co, ...)) end)
  assert(vim.wait(5000, function() return value ~= nil end, 5), "run did not finish")
  return value
end

-- git の全体オプション（-c）を読み飛ばしてサブコマンドを取り出す。
local function git_sub(argv)
  if argv[1] ~= "git" then return nil end
  if argv[2] == "-c" then return argv[4] end
  return argv[2]
end

local function git_available()
  return vim.fn.executable("git") == 1
end

local function run_git(dir, args)
  local cmd = { "git", "-C", dir }
  vim.list_extend(cmd, args)
  local out = vim.fn.system(cmd)
  assert(vim.v.shell_error == 0, "git failed: " .. table.concat(cmd, " ") .. "\n" .. out)
  return out
end

-- 非 ASCII 名を index に載せた一時リポジトリ。git add / commit は使わない。
local function non_ascii_repo()
  local dir = temp_dir()
  run_git(dir, { "init", "-q" })
  write_file(dir .. "/日本語.txt", "needle here")
  local hash = vim.fn.trim(run_git(dir, { "hash-object", "-w", "日本語.txt" }))
  run_git(dir, { "update-index", "--add", "--cacheinfo", "100644," .. hash .. ",日本語.txt" })
  run_git(dir, { "config", "core.quotePath", "true" })
  return dir
end

local function result(fields)
  return vim.tbl_extend("force", { code = 0, lines = {}, failed = false, timed_out = false }, fields)
end

return {
  ["extract_token_keys: simple tokens"] = function()
    eq(context.extract_token_keys("@buf @sel explain"), { ["@buf"] = true, ["@sel"] = true })
  end,

  ["extract_token_keys: file and diag"] = function()
    eq(
      context.extract_token_keys("@file:lua/ai-chat/job.lua @diag"),
      { ["@file:lua/ai-chat/job.lua"] = true, ["@diag"] = true }
    )
  end,

  ["extract_token_keys: backtick cmd"] = function()
    eq(
      context.extract_token_keys("@cmd:`git diff --stat` summarize"),
      { ["@cmd:`git diff --stat`"] = true }
    )
  end,

  ["extract_token_keys: unknown token is ignored"] = function()
    eq(context.extract_token_keys("@unknown hello"), {})
  end,

  ["extract_token_keys: duplicates collapse"] = function()
    eq(context.extract_token_keys("@buf @buf"), { ["@buf"] = true })
  end,

  ["extract_token_keys: skill tokens"] = function()
    eq(
      context.extract_token_keys("@skill:pdf explain @skill:deploy"),
      { ["@skill:pdf"] = true, ["@skill:deploy"] = true }
    )
  end,

  ["extract_token_keys: skill trailing punctuation is not part of the name"] = function()
    eq(
      context.extract_token_keys("use @skill:pdf. and (@skill:deploy), @skill:."),
      { ["@skill:pdf"] = true, ["@skill:deploy"] = true }
    )
  end,

  ["extract_token_keys: duplicate skill expands once"] = function()
    eq(context.extract_token_keys("@skill:pdf @skill:pdf"), { ["@skill:pdf"] = true })
  end,

  ["build_user_content: skill fences the body under a context block"] = function()
    with_resolve(function(name)
      eq(name, "pdf")
      return { skill = {
        key = "pdf",
        name = "PDF",
        description = "d",
        body = "BODY",
        path = "/x/SKILL.md",
        source = "personal",
      } }
    end, function()
      local content = build("@skill:pdf explain this", {})
      assert(content:find("<context @skill:pdf>", 1, true), content)
      assert(content:find("```markdown:/x/SKILL.md", 1, true), content)
      assert(content:find("BODY", 1, true), content)
      assert(content:find("\n\n@skill:pdf explain this", 1, true), content)
    end)
  end,

  ["build_user_content: unknown skill yields an error marker and keeps the prompt"] = function()
    with_resolve(function()
      return { error = "unknown" }
    end, function()
      local content = build("@skill:nope hello", {})
      assert(content:find("[Error: unknown skill: nope]", 1, true), content)
      assert(content:find("hello", 1, true), content)
    end)
  end,

  ["build_user_content: invalid skill includes the reason"] = function()
    with_resolve(function()
      return { error = "invalid", reason = "missing front matter name" }
    end, function()
      local content = build("@skill:broken hi", {})
      assert(content:find("[Error: invalid skill: broken: missing front matter name]", 1, true), content)
      assert(content:find("hi", 1, true), content)
    end)
  end,

  ["extract_token_keys: tree and grep tokens"] = function()
    eq(
      context.extract_token_keys("@tree @tree:lua @grep:foo.bar"),
      { ["@tree"] = true, ["@tree:lua"] = true, ["@grep:foo.bar"] = true }
    )
  end,

  ["extract_token_keys: @tree followed by token characters is not standalone"] = function()
    eq(context.extract_token_keys("@trees @tree.lua"), {})
  end,

  ["extract_token_keys: duplicate tree tokens collapse"] = function()
    eq(context.extract_token_keys("@tree @tree"), { ["@tree"] = true })
  end,

  ["build_user_content: glob expands files sorted and skips directories"] = function()
    local dir = temp_dir()
    vim.fn.mkdir(dir .. "/sub", "p")
    write_file(dir .. "/b.txt", "B")
    write_file(dir .. "/a.txt", "A")
    write_file(dir .. "/sub/c.txt", "C")
    local content = build("@file:" .. dir .. "/* done", {})
    assert(content:find("<context @file:" .. dir .. "/*>", 1, true), content)
    local a = content:find(dir .. "/a.txt", 1, true)
    local b = content:find(dir .. "/b.txt", 1, true)
    assert(a and b and a < b, content)
    assert(content:find("c.txt", 1, true) == nil, content)
  end,

  ["build_user_content: existing path with glob chars is read as a single file"] = function()
    local dir = temp_dir()
    vim.fn.mkdir(dir .. "/[id]", "p")
    write_file(dir .. "/[id]/page.tsx", "PAGE")
    local content = build("@file:" .. dir .. "/[id]/page.tsx x", {})
    assert(content:find("PAGE", 1, true), content)
    assert(content:find("no files match", 1, true) == nil, content)
  end,

  ["build_user_content: glob excludes by file name and by path"] = function()
    local dir = temp_dir()
    vim.fn.mkdir(dir .. "/test", "p")
    for _, name in ipairs({ "a.ts", "a.test.ts", "b.d.ts", "Test.ts", "test/c.ts" }) do
      write_file(dir .. "/" .. name, "x")
    end
    local function files(suffix)
      local content = build("@file:" .. dir .. "/**/*.ts" .. suffix, {})
      local found = {}
      for path in content:gmatch("```%w*:([^\n]+)") do table.insert(found, path:sub(#dir + 2)) end
      table.sort(found)
      return found
    end
    -- `/` なし: ファイル名だけに一致。フォルダ名の test や大文字の Test は残る。
    local prev = vim.o.ignorecase
    vim.o.ignorecase = true
    local ok, result = pcall(files, "!*test*")
    vim.o.ignorecase = prev
    assert(ok, result)
    eq(result, { "Test.ts", "a.ts", "b.d.ts", "test/c.ts" })
    -- 複数指定と {a,b}
    eq(files("!*test*!*.d.ts"), { "Test.ts", "a.ts", "test/c.ts" })
    eq(files("!*.{test,d}.ts"), { "Test.ts", "a.ts", "test/c.ts" })
    -- `/` あり: パス全体に一致
    eq(files("!*/test/*"), { "Test.ts", "a.test.ts", "a.ts", "b.d.ts" })
    -- 空の除外は無視する
    eq(#files("!"), 5)
  end,

  ["build_user_content: path exclude covers a leading relative directory"] = function()
    local dir = temp_dir()
    vim.fn.mkdir(dir .. "/node_modules", "p")
    write_file(dir .. "/node_modules/x.ts", "X")
    write_file(dir .. "/a.ts", "A")
    local cwd = vim.fn.getcwd()
    vim.cmd.cd(vim.fn.fnameescape(dir))
    local ok, content = pcall(build, "@file:**/*.ts!*/node_modules/*", {})
    vim.cmd.cd(vim.fn.fnameescape(cwd))
    assert(ok, content)
    assert(content:find(":a.ts", 1, true), content)
    assert(content:find("x.ts", 1, true) == nil, content)
  end,

  ["build_user_content: ! inside a character class is not an exclude"] = function()
    local dir = temp_dir()
    for _, name in ipairs({ "!1.txt", "a1.txt", "b1.txt", "b2.txt" }) do
      write_file(dir .. "/" .. name, "x")
    end
    -- `[!b]` は Neovim の glob() と同じく「`!` か `b`」。否定は `[^b]`。
    local content = build("@file:" .. dir .. "/*.txt![!b]*", {})
    assert(content:find("/a1.txt\n", 1, true), content)
    assert(content:find("/!1.txt\n", 1, true) == nil, content)
    assert(content:find("/b1.txt\n", 1, true) == nil, content)
    content = build("@file:" .. dir .. "/*.txt![^b]*!*2*", {})
    assert(content:find("/b1.txt\n", 1, true), content)
    assert(content:find("/a1.txt\n", 1, true) == nil, content)
    assert(content:find("/b2.txt\n", 1, true) == nil, content)
  end,

  ["build_user_content: excluded files do not count toward the limit"] = function()
    local dir = temp_dir()
    for _, name in ipairs({ "1.test.ts", "2.ts", "3.ts" }) do write_file(dir .. "/" .. name, "x") end
    local opts = { file_glob = { max_files = 2 } }
    local content = build("@file:" .. dir .. "/*.ts!*test*", {}, nil, opts)
    assert(content:find("/3.ts\n", 1, true), content)
    assert(content:find("[truncated:", 1, true) == nil, content)
  end,

  ["build_user_content: glob exclude errors are reported"] = function()
    local dir = temp_dir()
    write_file(dir .. "/a.ts", "A")
    local all = "@file:" .. dir .. "/*.ts!*"
    local content = build(all, {})
    assert(content:find("[Error: no files match: " .. dir .. "/*.ts!*]", 1, true), content)
    content = build("@file:" .. dir .. "/*.ts!{a", {})
    assert(content:find("[Error: invalid exclude pattern: {a]", 1, true), content)
  end,

  ["build_user_content: existing file names containing ! are read as is"] = function()
    local dir = temp_dir()
    write_file(dir .. "/a!b.txt", "PLAIN")
    write_file(dir .. "/[x]!b.txt", "BRACKET")
    assert(build("@file:" .. dir .. "/a!b.txt", {}):find("PLAIN", 1, true))
    assert(build("@file:" .. dir .. "/[x]!b.txt", {}):find("BRACKET", 1, true))
  end,

  ["build_user_content: glob with no matches yields an error marker"] = function()
    local pattern = "/nonexistent-" .. vim.fn.tempname() .. "/*.xyz"
    local content = build("@file:" .. pattern, {})
    assert(content:find("[Error: no files match: " .. pattern .. "]", 1, true), content)
  end,

  ["build_user_content: glob keeps only whole files that fit"] = function()
    local dir = temp_dir()
    write_file(dir .. "/a.txt", string.rep("x", 150000))
    write_file(dir .. "/b.txt", string.rep("y", 150000))
    local content = build("@file:" .. dir .. "/*.txt", {})
    assert(content:find(dir .. "/a.txt", 1, true), content)
    assert(content:find(dir .. "/b.txt", 1, true) == nil, content)
    assert(content:find("[truncated: 1 file(s) omitted]", 1, true), content)
  end,

  ["build_user_content: glob stops at the file count limit"] = function()
    local dir = temp_dir()
    for i = 1, 21 do
      write_file(dir .. "/" .. string.format("%02d.txt", i), "x")
    end
    local content = build("@file:" .. dir .. "/*.txt", {})
    assert(content:find("[truncated: 1 file(s) omitted]", 1, true), content)
    assert(content:find("20.txt", 1, true), content)
    assert(content:find("21.txt", 1, true) == nil, content)
  end,

  ["build_user_content: glob uses the configured file count limit"] = function()
    local dir = temp_dir()
    for i = 1, 3 do write_file(dir .. "/" .. i .. ".txt", "x") end
    local opts = { file_glob = { max_files = 2 } }
    local content = build("@file:" .. dir .. "/*.txt", {}, nil, opts)
    assert(content:find(dir .. "/2.txt", 1, true), content)
    assert(content:find(dir .. "/3.txt", 1, true) == nil, content)
    assert(content:find("[truncated: 1 file(s) omitted]", 1, true), content)
  end,

  ["build_user_content: a fractional file count limit is never exceeded"] = function()
    local dir = temp_dir()
    for i = 1, 2 do write_file(dir .. "/" .. i .. ".txt", "x") end
    local opts = { file_glob = { max_files = 1.5 } }
    local content = build("@file:" .. dir .. "/*.txt", {}, nil, opts)
    assert(content:find("[truncated: 1 file(s) omitted]", 1, true), content)
  end,

  ["build_user_content: glob uses the configured byte limit"] = function()
    local dir = temp_dir()
    write_file(dir .. "/a.txt", string.rep("x", 150000))
    write_file(dir .. "/b.txt", string.rep("y", 150000))
    local prompt = "@file:" .. dir .. "/*.txt"
    local raised = build(prompt, {}, nil, { file_glob = { max_bytes = 300000 } })
    assert(raised:find(dir .. "/b.txt", 1, true))
    assert(raised:find("[truncated:", 1, true) == nil)
    local lowered = build(prompt, {}, nil, { file_glob = { max_bytes = 149999 } })
    assert(lowered:find("[truncated: 2 file(s) omitted]", 1, true), lowered)
  end,

  ["build_user_content: glob expands $ENV in one context block"] = function()
    local dir = temp_dir()
    write_file(dir .. "/a.txt", "A")
    local name = "TAKT_GLOB_ENV_PROBE"
    local prev = vim.fn.getenv(name)
    vim.fn.setenv(name, dir)
    local ok, err = pcall(function()
      local content = build("@file:$" .. name .. "/*.txt done", {})
      assert(content:find("<context @file:$" .. name .. "/*.txt>", 1, true), content)
      assert(content:find(dir .. "/a.txt", 1, true), content)
      local _, count = content:gsub("<context @file:", "")
      eq(count, 1)
    end)
    vim.fn.setenv(name, prev == vim.NIL and "" or prev)
    if not ok then error(err) end
  end,

  ["build_user_content: single non-glob file has no size limit"] = function()
    local dir = temp_dir()
    local path = dir .. "/big.txt"
    write_file(path, string.rep("x", 250000))
    local content = build("@file:" .. path, {})
    assert(content:find(string.rep("x", 100), 1, true), content)
    assert(not content:find("[truncated:", 1, true), content)
  end,

  ["build_user_content: non-glob missing file keeps the legacy error"] = function()
    local path = "/nonexistent-" .. vim.fn.tempname() .. ".txt"
    local content = build("@file:" .. path, {})
    assert(content:find("[Error reading file: " .. path .. "]", 1, true), content)
  end,

  ["build_user_content: tree uses git and sorts paths"] = function()
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      if git_sub(argv) == "ls-files" then
        return result({ code = 0, lines = { "b.txt", "a.txt" } })
      end
      error("unexpected: " .. table.concat(argv, " "))
    end)
    local content, display = build("@tree", {}, deps)
    assert(content:find("<context @tree>", 1, true), content)
    local a = content:find("a.txt", 1, true)
    local b = content:find("b.txt", 1, true)
    assert(a and b and a < b, content)
    assert(#display == 1 and display[1]:find("─── @tree", 1, true), display[1])
  end,

  ["build_user_content: @tree:<dir> passes the dir to git"] = function()
    local target
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      target = argv[#argv]
      return result({ code = 0, lines = { "lua/ai-chat/chat.lua" } })
    end)
    local content = build("@tree:lua", {}, deps)
    eq(target, "lua")
    assert(content:find("lua/ai-chat/chat.lua", 1, true), content)
  end,

  ["build_user_content: tree falls back to a Lua walk without git"] = function()
    local dir = temp_dir()
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local ok, err = pcall(function()
      write_file(dir .. "/x.txt", "x")
      vim.fn.mkdir(dir .. "/node_modules", "p")
      write_file(dir .. "/node_modules/y.txt", "y")
      vim.fn.mkdir(dir .. "/.git", "p")
      write_file(dir .. "/.git/z.txt", "z")
      local deps = fake_deps(function(argv)
        if git_sub(argv) == "rev-parse" then
          return result({ code = 128, lines = {} })
        end
        error("unexpected: " .. table.concat(argv, " "))
      end)
      local content = build("@tree", {}, deps)
      assert(content:find("x.txt", 1, true), content)
      assert(content:find("y.txt", 1, true) == nil, content)
      assert(content:find("z.txt", 1, true) == nil, content)
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
  end,

  ["build_user_content: tree empty directory yields (no files)"] = function()
    local dir = temp_dir()
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local ok, err = pcall(function()
      local deps = fake_deps(function()
        return result({ code = 128, lines = {} })
      end)
      local content = build("@tree", {}, deps)
      assert(content:find("(no files)", 1, true), content)
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
  end,

  ["build_user_content: tree timeout appends the marker"] = function()
    local deps = fake_deps(function()
      return result({ timed_out = true, code = -1, lines = {} })
    end)
    local content = build("@tree", {}, deps)
    assert(content:find("[timeout after 10s]", 1, true), content)
  end,

  ["build_user_content: non-git tree stops at the injected deadline"] = function()
    local dir = temp_dir()
    for _, name in ipairs({ "a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt" }) do
      write_file(dir .. "/" .. name, name)
    end
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local ok, err = pcall(function()
      local t = 0
      local deps = fake_deps(function()
        return result({ code = 128, lines = {} })
      end, function()
        t = t + 2500
        return t
      end)
      local content = build("@tree", {}, deps)
      assert(content:find("a.txt", 1, true), content)
      assert(content:find("b.txt", 1, true), content)
      assert(content:find("c.txt", 1, true) == nil, content)
      assert(content:find("f.txt", 1, true) == nil, content)
      assert(content:find("[timeout after 10s]", 1, true), content)
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
  end,

  ["build_user_content: @tree keeps real non-ASCII paths under core.quotePath=true"] = function()
    if not git_available() then return end
    local dir = non_ascii_repo()
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local ok, err = pcall(function()
      local content = build("@tree", {})
      assert(content:find("日本語.txt", 1, true), content)
      assert(content:find("\\346\\227\\245", 1, true) == nil, content)
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
  end,

  ["build_user_content: @grep keeps real non-ASCII paths under core.quotePath=true"] = function()
    if not git_available() then return end
    local dir = non_ascii_repo()
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local ok, err = pcall(function()
      local content = build("@grep:needle", {})
      assert(content:find("日本語.txt:1:needle here", 1, true), content)
      assert(content:find("\\346\\227\\245", 1, true) == nil, content)
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
  end,

  ["build_user_content: tree truncates to the entry limit"] = function()
    local lines = {}
    for i = 1, 2001 do table.insert(lines, string.format("f%05d.txt", i)) end
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      return result({ code = 0, lines = lines })
    end)
    local content = build("@tree", {}, deps)
    assert(content:find("[truncated: 1 entries omitted]", 1, true), content)
    assert(content:find("f02001.txt", 1, true) == nil, content)
  end,

  ["build_user_content: tree truncates to the byte limit"] = function()
    local lines = {}
    for i = 1, 1500 do
      table.insert(lines, string.format("%05d-", i) .. string.rep("x", 90))
    end
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      return result({ code = 0, lines = lines })
    end)
    local content = build("@tree", {}, deps)
    assert(content:find("[truncated: ", 1, true), content)
    assert(content:find(" entries omitted]", 1, true), content)
    assert(content:find(lines[1], 1, true), content)
    assert(not content:find(lines[1500], 1, true), content)
  end,

  ["build_user_content: grep uses git grep and shows matches"] = function()
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      if git_sub(argv) == "grep" then
        return result({ code = 0, lines = { "lua/a.lua:3:foo bar" } })
      end
      error("unexpected: " .. table.concat(argv, " "))
    end)
    local content, display = build("@grep:foo", {}, deps)
    assert(content:find("<context @grep:foo>", 1, true), content)
    assert(content:find("lua/a.lua:3:foo bar", 1, true), content)
    assert(display[1]:find("─── @grep:foo", 1, true), display[1])
  end,

  ["build_user_content: grep no matches yields (no matches)"] = function()
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      return result({ code = 1, lines = {} })
    end)
    local content = build("@grep:nope", {}, deps)
    assert(content:find("(no matches)", 1, true), content)
  end,

  ["build_user_content: invalid grep pattern yields an error marker"] = function()
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      if git_sub(argv) == "grep" then
        return result({ code = 128, lines = {} })
      end
      return result({ code = 2, lines = {} })
    end)
    local content = build("@grep:[", {}, deps)
    assert(content:find("[Error running search: []", 1, true), content)
  end,

  ["build_user_content: grep falls back to grep outside git"] = function()
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 128, lines = {} })
      end
      if argv[1] == "grep" then
        return result({ code = 0, lines = { "./x.txt:1:hit" } })
      end
      error("unexpected: " .. table.concat(argv, " "))
    end)
    local content = build("@grep:hit", {}, deps)
    assert(content:find("x.txt:1:hit", 1, true), content)
    assert(content:find("./x.txt", 1, true) == nil, content)
  end,

  ["build_user_content: grep works outside git with real grep"] = function()
    local dir = temp_dir()
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local ok, err = pcall(function()
      write_file(dir .. "/hit.txt", "needle here")
      local content = build("@grep:needle", {})
      assert(content:find("hit.txt:1:needle here", 1, true), content)
    end)
    vim.fn.chdir(prev)
    if not ok then error(err) end
  end,

  ["build_user_content: grep truncates to the line limit"] = function()
    local lines = {}
    for i = 1, 501 do table.insert(lines, "f:" .. i .. ":x") end
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      return result({ code = 0, lines = lines })
    end)
    local content = build("@grep:x", {}, deps)
    assert(content:find("[truncated: output limit reached]", 1, true), content)
  end,

  ["build_user_content: grep truncates to the byte limit"] = function()
    local long = string.rep("y", 2000)
    local lines = {}
    for i = 1, 100 do table.insert(lines, "f:" .. i .. ":" .. long) end
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      return result({ code = 0, lines = lines })
    end)
    local content = build("@grep:y", {}, deps)
    assert(content:find("[truncated: output limit reached]", 1, true), content)
    assert(content:find(lines[1], 1, true), content)
    assert(not content:find(lines[100], 1, true), content)
  end,

  ["build_user_content: grep timeout appends the marker"] = function()
    local deps = fake_deps(function()
      return result({ timed_out = true, code = -1, lines = {} })
    end)
    local content = build("@grep:x", {}, deps)
    assert(content:find("[timeout after 10s]", 1, true), content)
  end,

  ["default_run stops collecting at the line limit without timing out"] = function()
    local r = run({ "sh", "-c", "yes x" }, 3000, { max_lines = 5, max_bytes = 1000 })
    eq(#r.lines, 5)
    eq(r.truncated, true)
    eq(r.timed_out, false)
  end,

  ["default_run stops collecting at the byte limit without timing out"] = function()
    local r = run(
      { "sh", "-c", "yes " .. string.rep("x", 100) }, 3000, { max_lines = 1000, max_bytes = 1000 })
    eq(#r.lines, 9)
    eq(r.truncated, true)
    eq(r.timed_out, false)
  end,

  ["default_run drops a single long line over the byte limit without timing out"] = function()
    local r = run(
      { "sh", "-c", "head -c 200000 /dev/zero | tr '\\0' x" }, 3000, { max_lines = 1000, max_bytes = 1000 })
    eq(#r.lines, 0)
    eq(r.truncated, true)
    eq(r.timed_out, false)
  end,

  ["default_run keeps preceding lines while dropping a long line"] = function()
    local r = run(
      { "sh", "-c", "printf 'ok1\\n'; head -c 200000 /dev/zero | tr '\\0' x" }, 3000,
      { max_lines = 1000, max_bytes = 1000 })
    eq(#r.lines, 1)
    eq(r.lines[1], "ok1")
    eq(r.truncated, true)
    eq(r.timed_out, false)
  end,

  ["default_run rejects a concatenated partial line over the byte limit"] = function()
    local r = run(
      { "sh", "-c", "head -c 800 /dev/zero | tr '\\0' x; sleep 0.2; head -c 800 /dev/zero | tr '\\0' x" }, 3000,
      { max_lines = 1000, max_bytes = 1000 })
    eq(#r.lines, 0)
    eq(r.truncated, true)
    eq(r.timed_out, false)
  end,

  ["build_user_content: grep truncation marker wins when a long line is dropped"] = function()
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      return result({ code = 0, lines = {}, truncated = true })
    end)
    local content = build("@grep:x", {}, deps)
    assert(content:find("[truncated: output limit reached]", 1, true), content)
    assert(content:find("(no matches)", 1, true) == nil, content)
    assert(content:find("[Error running search:", 1, true) == nil, content)
  end,

  ["build_user_content: @grep passes the collection limit to git grep"] = function()
    local observed
    local deps = fake_deps(function(argv, _, limit)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      observed = limit
      return result({ code = 1, lines = {} })
    end)
    build("@grep:x", {}, deps)
    assert(observed and observed.max_lines and observed.max_bytes, vim.inspect(observed))
  end,

  ["build_user_content: @grep passes the collection limit to the grep fallback"] = function()
    local observed
    local deps = fake_deps(function(argv, _, limit)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 128, lines = {} })
      end
      if argv[1] == "grep" then
        observed = limit
        return result({ code = 1, lines = {} })
      end
      error("unexpected: " .. table.concat(argv, " "))
    end)
    build("@grep:x", {}, deps)
    assert(observed and observed.max_lines and observed.max_bytes, vim.inspect(observed))
  end,

  ["build_user_content: @tree passes no collection limit"] = function()
    local observed = "unset"
    local deps = fake_deps(function(argv, _, limit)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      if git_sub(argv) == "ls-files" then
        observed = limit
        return result({ code = 0, lines = { "a.txt" } })
      end
      error("unexpected: " .. table.concat(argv, " "))
    end)
    build("@tree", {}, deps)
    eq(observed, nil)
  end,

  ["build_user_content: grep truncation wins over a non-zero exit code"] = function()
    local deps = fake_deps(function(argv)
      if git_sub(argv) == "rev-parse" then
        return result({ code = 0, lines = { "true" } })
      end
      return result({ code = 143, lines = { "a.txt:1:x" }, truncated = true })
    end)
    local content = build("@grep:x", {}, deps)
    assert(content:find("[truncated: output limit reached]", 1, true), content)
    assert(content:find("[Error running search:", 1, true) == nil, content)
    assert(content:find("a.txt:1:x", 1, true), content)
  end,

  ["async: returns before the command ends and calls back once"] = function()
    local calls, content = 0, nil
    context.build_user_content("@cmd:`sleep 0.2; echo late` go", {}, nil, nil, function(c)
      calls = calls + 1
      content = c
    end)
    eq(calls, 0)
    assert(vim.wait(5000, function() return calls > 0 end, 5), "not finished")
    vim.wait(50)
    eq(calls, 1)
    assert(content:find("late", 1, true), content)
  end,

  ["async: without async tokens the callback runs before returning"] = function()
    local content
    context.build_user_content("plain", {}, nil, nil, function(c, d)
      content = c
      eq(d, {})
    end)
    eq(content, "plain")
  end,

  ["async: commands run one at a time and keep the token order"] = function()
    local dir = temp_dir()
    local log = dir .. "/log"
    local content, display = build(
      ("@cmd:`sleep 0.2; echo first >> %s; echo out1` @cmd:`echo second >> %s; echo out2`"):format(log, log), {})
    eq(vim.fn.readfile(log), { "first", "second" })
    assert(content:find("out1.*out2"), content)
    eq(#display, 2)
    assert(display[1]:find("out1", 1, true), display[1])
    assert(display[2]:find("out2", 1, true), display[2])
  end,

  ["async: buffer contents and cwd are those at the time of the call"] = function()
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "before" })
    local dir, other = vim.fn.resolve(temp_dir()), temp_dir()
    local prev = vim.fn.getcwd()
    vim.fn.chdir(dir)
    local content
    context.build_user_content("@cmd:`sleep 0.1` @cmd:`pwd` @buf", { origin_win = vim.api.nvim_get_current_win() }, nil, nil,
      function(c) content = c end)
    vim.fn.chdir(other)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "after" })
    local done = vim.wait(5000, function() return content ~= nil end, 5)
    vim.fn.chdir(prev)
    assert(done, "not finished")
    assert(content:find("\n" .. dir .. "\n", 1, true), content)
    assert(content:find("before", 1, true), content)
    assert(not content:find("after", 1, true), content)
  end,

  ["async: cancel stops the running command and later ones, without a callback"] = function()
    local dir = temp_dir()
    local called = false
    local handle = context.build_user_content(
      ("@cmd:`sleep 0.2; touch %s/a` @cmd:`touch %s/b`"):format(dir, dir), {}, nil, nil,
      function() called = true end)
    vim.wait(50)
    handle.cancel()
    handle.cancel()
    vim.wait(400)
    eq(called, false)
    eq(vim.fn.readdir(dir), {})
  end,

  ["async: @cmd joins stdout and stderr and reports the exit code"] = function()
    local _, display = build("@cmd:`echo err >&2; echo out; exit 3`", {})
    eq(display, { "─── $ echo err >&2; echo out; exit 3\nout\nerr\n[exit code: 3]\n───" })
  end,

  ["async: @cmd output over the limit is cut"] = function()
    local _, display = build("@cmd:`head -c 300000 /dev/zero | tr '\\0' x`", {})
    local body = display[1]:match("\n(x+)\n")
    eq(#body, 100000)
    assert(display[1]:find("\n[truncated]\n", 1, true), "marker missing")
  end,

  ["async: a Lua error in one token does not stop the others"] = function()
    local runs = 0
    local deps = fake_deps(function(argv)
      runs = runs + 1
      if runs == 1 then error("boom") end
      if git_sub(argv) == "rev-parse" then return result({ lines = { "true" } }) end
      return result({ lines = { "a.lua:1:hit" } })
    end)
    local content, display = build("@tree @grep:hit", {}, deps)
    assert(content:find("[Error expanding @tree: ", 1, true), content)
    assert(content:find("a.lua:1:hit", 1, true), content)
    eq(#display, 1)
  end,

  ["async: directory walk yields to the event loop"] = function()
    local dir = temp_dir()
    for i = 1, 5 do write_file(dir .. "/" .. i .. ".txt", "x") end
    local clock = 0
    local deps = fake_deps(function() return result({ code = 128 }) end, function()
      clock = clock + 15
      return clock
    end)
    local content
    context.build_user_content("@tree:" .. dir, {}, deps, nil, function(c) content = c end)
    eq(content, nil)
    assert(vim.wait(5000, function() return content ~= nil end, 5), "not finished")
    for i = 1, 5 do assert(content:find("/" .. i .. ".txt", 1, true), content) end
  end,

  ["async: directory walk follows links to directories and skips missing ones"] = function()
    local dir, target = temp_dir(), temp_dir()
    write_file(target .. "/inner.txt", "x")
    assert(vim.loop.fs_symlink(target, dir .. "/link"))
    local deps = fake_deps(function() return result({ code = 128 }) end)
    assert(build("@tree:" .. dir, {}, deps):find("/link/inner.txt", 1, true), "link not followed")
    assert(build("@tree:" .. dir .. "/none", {}, deps):find("(no files)", 1, true), "must be empty")
  end,

  ["default_run waits for the process to exit after a timeout"] = function()
    local file = temp_dir() .. "/log"
    local r = run({ "sh", "-c", ("trap 'sleep 0.2; echo end > %s; exit' TERM; while :; do sleep 0.05; done"):format(file) }, 100)
    eq(r.timed_out, true)
    eq(vim.fn.readfile(file), { "end" })
  end,

  ["default_run keeps partial output on timeout"] = function()
    local r = run({ "sh", "-c", "echo a; printf b; sleep 5" }, 200)
    eq(r.timed_out, true)
    eq(r.lines, { "a", "b" })
  end,

  ["async: an error in a synchronous token does not stop the others"] = function()
    with_resolve(function() error("boom") end, function()
      local content = build("@skill:x @cmd:`printf '%s' o k`", {})
      assert(content:find("[Error expanding @skill:x: ", 1, true), content)
      assert(content:find("\nok\n", 1, true), content)
    end)
  end,

  ["async: a stalled directory read ends at the deadline"] = function()
    local uv = vim.uv or vim.loop
    local orig = uv.fs_scandir
    local callbacks = {}
    uv.fs_scandir = function(_, cb)
      table.insert(callbacks, cb)
      return { cancel = function() end }
    end
    local clock = 0
    local deps = fake_deps(function() return result({ code = 128 }) end, function()
      clock = clock + 3200
      return clock
    end)
    local ok, err = pcall(function()
      for _ = 1, 4 do
        clock = 0
        assert(build("@tree:/tmp", {}, deps):find("[timeout after 10s]", 1, true), "marker missing")
      end
      -- 返ってこない読み取りは 2 件までしか残さない。
      eq(#callbacks, 2)
      for _, cb in ipairs(callbacks) do cb("ECANCELED") end
    end)
    uv.fs_scandir = orig
    assert(ok, err)
    local dir = temp_dir()
    write_file(dir .. "/back.txt", "x")
    local content = build("@tree:" .. dir, {}, fake_deps(function() return result({ code = 128 }) end))
    assert(content:find("back.txt", 1, true), content)
  end,
}
