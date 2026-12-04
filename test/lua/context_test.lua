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
      local content = context.build_user_content("@skill:pdf explain this", {})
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
      local content = context.build_user_content("@skill:nope hello", {})
      assert(content:find("[Error: unknown skill: nope]", 1, true), content)
      assert(content:find("hello", 1, true), content)
    end)
  end,

  ["build_user_content: invalid skill includes the reason"] = function()
    with_resolve(function()
      return { error = "invalid", reason = "missing front matter name" }
    end, function()
      local content = context.build_user_content("@skill:broken hi", {})
      assert(content:find("[Error: invalid skill: broken: missing front matter name]", 1, true), content)
      assert(content:find("hi", 1, true), content)
    end)
  end,
}
