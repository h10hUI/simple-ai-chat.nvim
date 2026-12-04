local eq = require("helper").eq
local skills = require("ai-chat.skills")

local function tmpdir()
  local d = vim.fn.tempname()
  vim.fn.mkdir(d, "p")
  return d
end

local function write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile(vim.split(text, "\n", { plain = true }), path)
end

-- cwd/home を明示的に渡し、実環境の ~/.claude/skills に依存させない。
local function roots()
  return tmpdir(), tmpdir()
end

local function add_skill(root_dir, dir_name, name, description, body)
  local front = "---\n"
  if name then front = front .. "name: " .. name .. "\n" end
  if description then front = front .. "description: " .. description .. "\n" end
  front = front .. "---\n"
  write(root_dir .. "/" .. dir_name .. "/SKILL.md", front .. (body or "BODY"))
end

local function add_personal(home, dir_name, name, description, body)
  add_skill(home .. "/.claude/skills", dir_name, name, description, body)
end

local function add_project(cwd, dir_name, name, description, body)
  add_skill(cwd .. "/.claude/skills", dir_name, name, description, body)
end

return {
  ["scan: valid skills from both roots are sorted by directory name"] = function()
    local cwd, home = roots()
    add_personal(home, "pdf", "PDF Tools", "Read PDFs")
    add_project(cwd, "deploy", "Deploy", "Ship it")
    local list = skills.scan(cwd, home)
    eq(#list, 2)
    eq(list[1].key, "deploy")
    eq(list[1].source, "project")
    eq(list[2].key, "pdf")
    eq(list[2].source, "personal")
    eq(list[2].name, "PDF Tools")
    eq(list[2].description, "Read PDFs")
  end,

  ["scan: missing SKILL.md makes a directory invalid"] = function()
    local cwd, home = roots()
    vim.fn.mkdir(cwd .. "/.claude/skills/broken", "p")
    local list = skills.scan(cwd, home)
    eq(#list, 0)
  end,

  ["scan: missing name or description is invalid"] = function()
    local cwd, home = roots()
    add_project(cwd, "no-name", nil, "desc")
    add_project(cwd, "no-desc", "Name", nil)
    add_project(cwd, "ok", "Ok", "desc")
    local list = skills.scan(cwd, home)
    eq(#list, 1)
    eq(list[1].key, "ok")
  end,

  ["scan: missing front matter is invalid"] = function()
    local cwd, home = roots()
    write(cwd .. "/.claude/skills/plain/SKILL.md", "just a body")
    eq(skills.scan(cwd, home), {})
  end,

  ["scan: nested directories are not scanned"] = function()
    local cwd, home = roots()
    add_project(cwd, "outer", "Outer", "desc")
    write(cwd .. "/.claude/skills/outer/nested/SKILL.md", "---\nname: N\ndescription: d\n---\nB")
    local list = skills.scan(cwd, home)
    eq(#list, 1)
    eq(list[1].key, "outer")
  end,

  ["scan: personal wins when both roots have a valid skill"] = function()
    local cwd, home = roots()
    add_personal(home, "dup", "Personal", "p-desc", "PERSONAL-BODY")
    add_project(cwd, "dup", "Project", "j-desc", "PROJECT-BODY")
    local list = skills.scan(cwd, home)
    eq(#list, 1)
    eq(list[1].source, "personal")
    eq(list[1].body, "PERSONAL-BODY")
  end,

  ["scan: personal invalid falls back to a valid project skill"] = function()
    local cwd, home = roots()
    write(home .. "/.claude/skills/dup/SKILL.md", "---\nname: P\n---\nP")
    add_project(cwd, "dup", "Project", "j-desc", "PROJECT-BODY")
    local list = skills.scan(cwd, home)
    eq(#list, 1)
    eq(list[1].source, "project")
    eq(list[1].body, "PROJECT-BODY")
  end,

  ["resolve: body excludes the front matter"] = function()
    local cwd, home = roots()
    add_personal(home, "pdf", "PDF", "Read PDFs", "BODY LINE")
    local result = skills.resolve("pdf", cwd, home)
    eq(result.skill.body, "BODY LINE")
    eq(result.skill.name, "PDF")
    eq(result.skill.key, "pdf")
  end,

  ["resolve: unknown name"] = function()
    local cwd, home = roots()
    eq(skills.resolve("nope", cwd, home), { error = "unknown" })
  end,

  ["resolve: path-like names are unknown"] = function()
    local cwd, home = roots()
    eq(skills.resolve("../pdf", cwd, home), { error = "unknown" })
    eq(skills.resolve("a/b", cwd, home), { error = "unknown" })
  end,

  ["resolve: invalid skill returns a reason"] = function()
    local cwd, home = roots()
    add_project(cwd, "broken", "Broken", nil)
    local result = skills.resolve("broken", cwd, home)
    eq(result.error, "invalid")
    eq(result.reason, "missing front matter description")
  end,

  ["prompt_index: nil when there are no valid skills"] = function()
    local cwd, home = roots()
    eq(skills.prompt_index(cwd, home), nil)
  end,

  ["prompt_index: lists name, description and @skill token"] = function()
    local cwd, home = roots()
    add_personal(home, "pdf", "PDF Tools", "Read PDFs")
    local index = skills.prompt_index(cwd, home)
    assert(index:find("## 利用可能なスキル", 1, true), "missing heading")
    assert(index:find("@skill:pdf", 1, true), "missing token")
    assert(index:find("PDF Tools: Read PDFs", 1, true), "missing entry")
  end,

  ["valid_names: resolved directory names only"] = function()
    local cwd, home = roots()
    add_personal(home, "pdf", "PDF", "d")
    add_project(cwd, "deploy", "Deploy", "d")
    add_project(cwd, "broken", "Broken", nil)
    eq(skills.valid_names(cwd, home), { "deploy", "pdf" })
  end,

  ["list: marks same-name conflicts and the shadowed project entry"] = function()
    local cwd, home = roots()
    add_personal(home, "dup", "Personal", "p-desc")
    add_project(cwd, "dup", "Project", "j-desc")
    add_project(cwd, "only", "Only", "o-desc")
    local entries = skills.list(cwd, home)
    eq(#entries, 3)
    eq({ entries[1].key, entries[1].source, entries[1].conflict, entries[1].shadowed },
      { "dup", "personal", true, false })
    eq({ entries[2].key, entries[2].source, entries[2].conflict, entries[2].shadowed },
      { "dup", "project", true, true })
    eq({ entries[3].key, entries[3].source, entries[3].conflict, entries[3].shadowed },
      { "only", "project", false, false })
  end,

  ["summary_lines: none, conflict, and key vs name"] = function()
    local cwd, home = roots()
    eq(skills.summary_lines(cwd, home), { "", "--- skills ---", "(none)", "" })

    add_personal(home, "dup", "Personal", "p-desc")
    add_project(cwd, "dup", "Project", "j-desc")
    add_project(cwd, "dir-key", "Display Name", "d-desc")
    local lines = skills.summary_lines(cwd, home)
    local text = table.concat(lines, "\n")
    assert(text:find("Personal (personal, same name in project, @skill:dup): p-desc", 1, true), text)
    assert(text:find("Project (project, shadowed by personal, @skill:dup): j-desc", 1, true), text)
    assert(text:find("Display Name (project, @skill:dir-key): d-desc", 1, true), text)
  end,
  ["front matter: surrounding quotes are stripped"] = function()
    local cwd, home = roots()
    write(home .. "/.claude/skills/q/SKILL.md", '---\nname: "Quoted"\ndescription: \'Single\'\n---\nB')
    local list = skills.scan(cwd, home)
    eq(list[1].name, "Quoted")
    eq(list[1].description, "Single")
  end,

  ["collect: unset HOME skips personal root without error"] = function()
    local cwd = tmpdir()
    add_project(cwd, "p", "P", "pd")
    local orig = vim.env.HOME
    vim.env.HOME = nil
    local ok, list = pcall(skills.scan, cwd)
    vim.env.HOME = orig
    assert(ok, list)
    eq(#list, 1)
    eq(list[1].key, "p")
  end,

  ["resolve: both invalid reports both reasons"] = function()
    local cwd, home = roots()
    vim.fn.mkdir(home .. "/.claude/skills/foo", "p")
    add_project(cwd, "foo", nil, "d")
    local r = skills.resolve("foo", cwd, home)
    eq(r.error, "invalid")
    assert(r.reason:find("personal: SKILL.md not found", 1, true), r.reason)
    assert(r.reason:find("project: missing front matter name", 1, true), r.reason)
  end,

  ["prompt_index: collapses whitespace and caps description length"] = function()
    local cwd, home = roots()
    add_personal(home, "a", "A  Name", string.rep("x", 400))
    local text = skills.prompt_index(cwd, home)
    assert(text:find("- A Name: ", 1, true), text)
    assert(not text:find(string.rep("x", 301), 1, true), text)
  end,
  ["front matter: block scalars are joined into one line"] = function()
    local cwd, home = roots()
    write(
      home .. "/.claude/skills/b/SKILL.md",
      "---\nname: b\ndescription: |\n  line one\n\n  line two\nother: >-\n  folded\n  text\n---\nBODY"
    )
    local list = skills.scan(cwd, home)
    eq(#list, 1)
    eq(list[1].description, "line one line two")
    eq(list[1].body, "BODY")
  end,

  ["front matter: non-block indented line stays invalid"] = function()
    local cwd, home = roots()
    write(home .. "/.claude/skills/m/SKILL.md", "---\nname: m\ndescription: d\nmetadata:\n  k: v\n---\nB")
    eq(#skills.scan(cwd, home), 0)
    eq(skills.resolve("m", cwd, home).error, "invalid")
  end,

  ["front matter: empty block scalar is missing description"] = function()
    local cwd, home = roots()
    write(home .. "/.claude/skills/e/SKILL.md", "---\nname: e\ndescription: |\n---\nB")
    eq(skills.resolve("e", cwd, home).error, "invalid")
  end,
}
