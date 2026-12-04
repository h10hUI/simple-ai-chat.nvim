# simple-ai-chat.nvim

A minimal, zero-dependency AI chat plugin for Neovim that talks to the
Anthropic Claude API (and Anthropic-compatible endpoints such as DeepSeek). UI
and keybindings are written in Lua. API communication
is handled by a Deno script spawned per request via `jobstart()`. No Neovim
plugin dependencies.

## Features

- Two-pane chat window (output + input) with streaming responses
- Context tokens for injecting code into prompts: `@buf`, `@bufs`, `@sel`, `@file:<path>` (with glob), `@tree`, `@tree:<dir>`, `@grep:<pattern>`, `@diag`, `` @cmd:`<command>` ``, `@skill:<name>`
- Sticky context pinned across the session (shown in the input pane's winbar)
- Slash commands: `/clear`, `/quit`, `/pin`, `/unpin`, `/model`, `/system`, `/retry`, `/compact`, `/skills`, `/workflow`
- Skills from Claude Code skill directories (`~/.claude/skills`, `.claude/skills`) via `@skill:<name>`, with a skill index in normal-chat system prompts
- `/model` with no arguments shows the current model (session override or configured default)
- `/retry` regenerates the last request without duplicating history; `/retry <text>` replaces the prompt
- `/compact` summarizes the conversation and carries the summary into later requests
- Workflows: run a plan → implement → review → fix loop with multiple personas
  (`/workflow`), with transitions decided by the plugin, not the AI
- Workflow progress HUD in the output winbar, an exit summary with diff
  candidates, and `R` to resume an aborted workflow from the held state
- Diff-and-apply for AI-generated code blocks, with SEARCH/REPLACE patch format
- Per-pair diff review with `gH` (adopt/reject each SEARCH/REPLACE pair)
- Completion in the input pane via `<C-x><C-o>` (`/` commands, `@` tokens, `@file:` paths, `@tree:` directories, `@skill:` names; no candidates after `@grep:`)
- LSP diagnostics integration (Neovim builtin LSP + coc.nvim)
- Per-model provider routing: switch between Claude and Anthropic-compatible
  endpoints (e.g. DeepSeek) with `/model`
- Automatic `~/.claude/CLAUDE.md` / `CLAUDE.md` / `.claude/CLAUDE.md` loading (with `@import` expansion) as system prompt
- Visual selection via `<leader>ac` automatically populates `@sel`

## Requirements

- Neovim >= 0.9
- [Deno](https://deno.com/) >= 1.40 on `PATH`
- `ANTHROPIC_API_KEY` environment variable
- API key environment variable for each additional provider (e.g.
  `DEEPSEEK_API_KEY`), if used

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "h10hUI/simple-ai-chat.nvim",
  lazy = false,
  config = function()
    require("ai-chat").setup({
      -- defaults shown; everything is optional
      model = "claude-sonnet-4-6",
      max_tokens = 8096,
      -- Route models to other Anthropic-compatible endpoints (default: none)
      providers = {
        -- {
        --   match = "^deepseek",
        --   base_url = "https://api.deepseek.com/anthropic",
        --   api_key_env = "DEEPSEEK_API_KEY",
        -- },
      },
      window = {
        width = 0.4,
        input_height = 5,
        side = "left",
      },
    })
  end,
}
```

On first run, the Deno script will fetch its npm dependencies automatically.

### Providers

Each `providers` entry has:

| Field | Description |
| --- | --- |
| `match` | Lua pattern tested against the model name |
| `base_url` | Anthropic-compatible endpoint URL |
| `api_key_env` | Name of the environment variable holding the API key |

Entries are evaluated in order and the first match wins. A model that matches
no entry is sent to Anthropic (`api.anthropic.com`) as before. The model name
is the one currently in effect, including changes made with `/model`.

For a matching provider, the Deno process is started with `--allow-net` limited
to the `base_url` host, and `ANTHROPIC_BASE_URL` / `ANTHROPIC_API_KEY` are set
for that process only. If `api_key_env` is unset or empty, the request is
aborted with an error (your `ANTHROPIC_API_KEY` is never sent to the provider).

Example with DeepSeek:

```lua
require("ai-chat").setup({
  providers = {
    {
      match = "^deepseek",
      base_url = "https://api.deepseek.com/anthropic",
      api_key_env = "DEEPSEEK_API_KEY",
    },
  },
})
```

```text
/model deepseek-flash
/model deepseek-v4-pro
/model claude-sonnet-4-6   ← back to Anthropic
```

Notes:

- Do not point `ANTHROPIC_BASE_URL` at a provider in your shell; it would also
  redirect other tools such as Claude Code. Keep the endpoint in `providers`
  and only export the provider's API key.
- `/clear` keeps the session model, so the provider keeps following the model
  set with `/model` until the chat is closed.
- DeepSeek models may spend tokens on thinking before the answer, so a very
  small `max_tokens` can yield an empty reply.

## Usage

### Global keymaps

| Key | Action |
| --- | --- |
| `<leader>ac` | Open chat / toggle focus between panes |
| `<leader>ac` (visual) | Open chat with selection pre-loaded as `@sel` |
| `<leader>aq` | Close chat |

User commands: `:AiChatOpen`, `:AiChatClose`, `:AiChatToggle`.

### Output pane keymaps

| Key | Action |
| --- | --- |
| `i` | Focus input pane |
| `<C-c>` | Stop streaming |
| `gp` | Pin the `@token` under cursor to sticky context |
| `ga` | Apply diff for code block at cursor |
| `gA` | Apply all code blocks sequentially |
| `gH` | Review each SEARCH/REPLACE pair at cursor (adopt `<CR>` / reject `q`) |
| `gy` | Yank code block at cursor |
| `]]` / `[[` | Jump to next/previous code block |
| `R` | Resume an aborted workflow from the held state |

The output pane's `R` is buffer-local; it does nothing unless the last workflow
ended with `ABORT`. It never re-expands `@` context, re-runs `@cmd`, or re-reads
the workflow definition.

### Input pane keymaps

| Key | Mode | Action |
| --- | --- | --- |
| `<CR>` | normal | Send |
| `<C-CR>` | insert | Send |
| `<C-c>` | normal/insert | Stop streaming |
| `<Esc>` | normal | Focus output pane |
| `<C-j>` | normal | Focus output pane |
| `<Up>` / `<Down>` | normal | Prompt history |
| `<C-x><C-o>` | insert | Complete `/` commands, `@` tokens, `@file:` paths, `@tree:` directories, and `@skill:` names (none after `@grep:`) |

Completion is provided through the input buffer's `omnifunc`. `<C-x><C-o>` is
pinned with a buffer-local `noremap` in the input pane, so global insert-mode
mappings (for example fzf-complete) cannot take it over; there is no other
extra keymap and no automatic popup. At the start of the first line, `/` offers
the slash command names. At a token boundary, `@` offers `@buf`, `@bufs`,
`@sel`, `@diag`, `@file:`, `@tree`, `@grep:`, `@cmd:`, and `@skill:`. After
`@file:` it completes file paths (including glob input) from the current
directory; after `@tree:` it completes directory paths; after `@skill:` it
completes the names of valid skills; after `@grep:` it offers nothing. See
[.claude/docs/input-completion-spec.md](.claude/docs/input-completion-spec.md).

### Context tokens

Reference these `@` tokens in your prompt and they are expanded into the
message sent to Claude:

| Token | Content |
| --- | --- |
| `@buf` | The buffer focused before opening chat |
| `@bufs` | All loaded regular buffers (visible or hidden) |
| `@sel` | Last visual selection (auto-populated when chat is opened from visual mode) |
| `@file:<path>` | Contents of the given file. With `*`, `?`, `[...]`, or `{...}`, expands as a glob (files only) |
| `@tree` / `@tree:<dir>` | Sorted file list of the working directory or a cwd-relative subdirectory (git-aware, `.gitignore` respected) |
| `@grep:<pattern>` | Search results from the working directory using POSIX extended regular expressions |
| `@diag` | LSP diagnostics of the original buffer (Neovim builtin LSP + coc.nvim) |
| `` @cmd:`<command>` `` | Output of an external command (run via `sh -c`, 10s timeout; not pinnable) |
| `@skill:<name>` | Body of `~/.claude/skills/<name>/SKILL.md` or `<cwd>/.claude/skills/<name>/SKILL.md` (front matter stripped) |

Example:

```
@diag fix all the errors please
@file:lua/ai-chat/*.lua explain how these modules fit together
@tree:doc list the documentation
@grep:build_user_content where is this used?
@cmd:`git diff --staged` write a commit message for this
@skill:pdf summarize this PDF
```

`@cmd` runs the command with `sh -c` in Neovim's cwd when you send the prompt
and attaches its stdout/stderr (a non-zero exit code is noted). The output is
also shown in the output pane right after your prompt. It times out after 10
seconds and is truncated at 100,000 bytes. Use backticks when the command
contains spaces; a bare `@cmd:ls` also works. `@cmd` cannot be pinned, because
pinned tokens would re-run on every send.

`@file:` with glob syntax expands in path order (files only, directories
skipped) and attaches each matching file whole. It caps at 20 files / 200 KB
and appends `[truncated: N file(s) omitted]`; no match yields
`[Error: no files match: <pattern>]`. Single paths keep the original behavior.
See [.claude/docs/file-glob-spec.md](.claude/docs/file-glob-spec.md).

`@tree` lists files under the working directory and `@tree:<dir>` under a
cwd-relative subdirectory. Inside a git repository it uses `git ls-files`
(tracked plus untracked non-ignored files); otherwise it walks directories
with `.git` and `node_modules` excluded. The list is flat and path-sorted, caps
at 2,000 entries / 100 KB, and prints `(no files)` when empty.
`@grep:<pattern>` searches the working directory as POSIX extended regular
expressions (`git grep` inside repositories, falling back to `grep`), prints
matches, and prints `(no matches)` when empty. Both stop after 10 seconds and
append `[timeout after 10s]`; their results also appear in the output pane.
`@tree` / `@grep:` can be pinned; `@cmd` cannot. See
[.claude/docs/tree-grep-context-spec.md](.claude/docs/tree-grep-context-spec.md).

The AI never runs commands or explores the filesystem itself. The built-in
system prompt tells it to ask you to include `` @cmd:`...` ``, `@tree`, or
`@grep:<pattern>` when it needs command output, a file list, or search
results.

### Skills

Skills are read from `~/.claude/skills/<name>/SKILL.md` (personal) and
`<cwd>/.claude/skills/<name>/SKILL.md` (project), one level deep. A skill is
valid when its front matter has a non-empty `name` and `description`. The token
key is the directory name; personal skills win over project skills with the
same name (an invalid personal skill falls back to a valid project one).

`@skill:<name>` expands the skill body (front matter excluded) into a
`<context @skill:name>` block. Unknown or invalid names produce an
`[Error: ...]` marker and the prompt is still sent. Duplicate tokens expand
once. Skill bodies are never added automatically.

When at least one valid skill exists, normal-chat requests get an
`## 利用可能なスキル` index (names, descriptions, and how to ask for
`@skill:<name>`) in the system prompt. Workflow steps and `/compact`
summarization never receive it. `/skills` lists the available skills with
their source (and flags same-name conflicts). See
[.claude/docs/skills-spec.md](.claude/docs/skills-spec.md).

### Sticky context

Tokens can be pinned to apply automatically on every send. Pinned tokens are
shown on the winbar above the input pane (e.g. `📌 @buf @diag`). Tokens
already present in the prompt body are not duplicated.

- `/pin @buf @diag` — add
- `/unpin @buf` — remove one
- `/unpin` — clear all
- `gp` (output pane) — pin the token under cursor

### Slash commands

Type these in the input pane:

| Command | Action |
| --- | --- |
| `/clear` | Clear conversation history and summary (output pane keeps its log) |
| `/quit` | Close chat |
| `/pin <tokens...>` | Add tokens to sticky context |
| `/unpin [tokens...]` | Remove (or clear all if no args) |
| `/model [name]` | Switch model for the session (no arguments: show the current model) |
| `/system <text>` | Append additional system prompt for the session |
| `/retry [text]` | Regenerate the last request; with `text`, replace the last prompt |
| `/compact` | Summarize the conversation and continue with that summary |
| `/skills` | List available skills with their source (personal / project) |
| `/workflow [name] <task>` | Run a workflow (see below). Without arguments, list workflows |

`/retry` re-sends the stored user message without duplicating it in the
history; the previous assistant reply is replaced. `/retry <text>` trims `text`
and sends it through the normal path (sticky context and `@` expansion run
again), replacing the last user message. If there is no previous request, it
prints `[ERROR] /retry: no previous request`. While a request or workflow is
running, `/retry` is ignored like any other send.

`/compact` asks the model to summarize the current conversation with a
dedicated system prompt. On success it stores the summary, clears the
conversation history, and later normal-chat / `/retry` requests include it as
`## これまでの会話の要約`. Workflow steps never receive the summary. An empty
summary, extra arguments, or an empty history produce an error. `/clear` drops
the summary too. See [.claude/docs/retry-spec.md](.claude/docs/retry-spec.md) and
[.claude/docs/compact-spec.md](.claude/docs/compact-spec.md).

### Workflows

`/workflow` runs a sequence of steps, each one an independent request with its
own persona. The built-in `default` workflow is
plan → implement → review → (fix → review)…, ending when the reviewer
approves or `max_steps` (default 10) is reached.

```
/workflow @file:lua/ai-chat/job.lua add a timeout
/workflow review @buf review this buffer
/workflow @cmd:`git diff` @cmd:`deno task test` fix the failing test
```

- If the first word matches a workflow name it selects that workflow;
  otherwise the whole text is the task for `default`.
- `@` context tokens (including `@cmd`, `@tree`, and `@grep:`) and sticky
  context are expanded once, when the workflow starts. The AI cannot run
  commands or explore during a workflow, so put any command output, file
  lists, or search results it needs in the task (for example
  `` @cmd:`git diff` ``, `@tree`, or `@grep:<pattern>`).
- Transitions are decided by the plugin: a step with `rules` must end with a
  marker line such as `[APPROVE]` / `[REJECT]`. A missing or unknown marker
  aborts the workflow.
- Press `<C-c>` to stop. Edits are never applied automatically: use `ga` /
  `gA`. After a workflow, `gA` only applies the blocks from the last step that
  produced edits, so superseded blocks from earlier iterations are skipped.
- While it runs, the output pane's winbar shows
  `▶ <workflow> · <step> · <n>/<max> · <MM:SS> · usage ...`. It ends as
  `✓ COMPLETE · <n> steps · <MM:SS>` or `✗ ABORT (<reason>)` and stays there
  until the next `/workflow`, `/clear`, or closing the chat. Hiding and
  re-showing the output pane restores it.
- When it ends, a summary is appended: the result and reason, the last rule
  marker, elapsed time and cumulative usage, and the diff candidates
  (`適用候補`) with their target files plus a `gA` hint. If there are candidates
  and the current window is one of the chat panes, the `gA` review queue opens;
  if you are elsewhere you only get a notification. Nothing is applied
  automatically.
- Press `R` in the output pane to resume an `ABORT`ed workflow from the held
  state. API errors, user stops, and missing/unknown markers retry the failed
  step; `max_steps` asks for a new limit (default: current + 10) and continues
  from the next unexecuted step. The held state survives normal chat sends and
  is discarded by the next `/workflow`, `/clear`, or closing the chat.

Define workflows globally in `setup()` or per project in
`<cwd>/.ai-chat/workflows.lua`. Project definitions override global ones, which
override the built-in `default`, by name (a workflow is replaced as a whole).
The project file is loaded through `vim.secure.read()`, so Neovim asks you to
trust it first.

```lua
-- <project>/.ai-chat/workflows.lua  (or `workflows = { ... }` in setup())
return {
  review = {
    max_steps = 4,
    steps = {
      { name = "review", persona = "You are a code reviewer.", instruction = "{task}" },
    },
  },
}
```

Step fields: `name`, `persona`, `instruction` (required); `model`, `rules`
(`{ marker = "APPROVE", next = "COMPLETE" }`), `next`, `edits` (optional).
`instruction` can use `{task}`, `{previous_response}`, `{last_edit}` (output of
the latest `edits = true` step) and `{iteration}`. `next` / rule targets are a
step name, `COMPLETE` or `ABORT`. See [.claude/docs/workflow-spec.md](.claude/docs/workflow-spec.md).

### Diff and apply

The plugin sends a built-in system prompt that instructs Claude to return
code edits as SEARCH/REPLACE blocks:

````
```typescript:src/foo.ts
<<<<<<< SEARCH
const x = 1;
=======
const x = 2;
>>>>>>> REPLACE
```
````

A code block without SEARCH/REPLACE markers is treated as a whole-file
replacement. Multiple SEARCH/REPLACE pairs can live inside a single code
block.

When you press `ga` on a code block, a new tab opens with a vimdiff view:
left = current file, right = result after applying the patch. Edit the right
pane to selectively reject hunks (`do` pulls from the left, undoing that
change), then press `<CR>` to commit. Press `q` to cancel. Use `]]` / `[[` to
jump between hunks inside the diff tab as well.

If the code block targets a path that does not exist, the file (and its
parent directories) is created on apply.

With `gH` on a block that contains multiple SEARCH/REPLACE pairs, each pair is
shown in its own vimdiff tab in order. Press `<CR>` to adopt the pair or `q` to
reject it; `]]` / `[[` move between hunks. A pair whose SEARCH text is not
found is rejected and the review continues. Structural marker errors abort
before any tab opens. Nothing is written until all pairs are decided, and the
file is written once only if at least one pair was adopted. Closing a tab by
any means other than `<CR>` / `q` aborts without writing. `ga` / `gA` are
unchanged. Blocks without SEARCH/REPLACE markers fall back to the `ga`
whole-file diff. See [.claude/docs/hunk-apply-spec.md](.claude/docs/hunk-apply-spec.md).

### CLAUDE.md auto-loading

On each send, the following are appended to the system prompt (before any
`/system` text):

1. `~/.claude/CLAUDE.md` (user-global)
2. `<cwd>/CLAUDE.md`, or `<cwd>/.claude/CLAUDE.md` if the former is absent

Parent-directory CLAUDE.md files are not loaded. `@path` imports inside
CLAUDE.md are expanded recursively (max depth 5): paths are relative to the
importing file, `~/` and absolute paths work, and `@...` inside code spans /
fenced blocks is left alone. Missing files and circular imports are left as-is.
Other files under `.claude/` are only loaded when imported this way.

This follows the convention used by Claude Code.

## Architecture

```
Neovim (Lua)
  │
  ├── UI & keymaps         (lua/ai-chat/chat.lua, plugin/ai-chat.lua)
  ├── Context expansion    (lua/ai-chat/context.lua)
  ├── CLAUDE.md loading    (lua/ai-chat/claude_md.lua)
  ├── Slash commands       (lua/ai-chat/commands.lua)
  ├── Completion           (lua/ai-chat/completion.lua)
  ├── Workflows            (lua/ai-chat/workflow.lua)
  ├── Diff & apply         (lua/ai-chat/diff.lua)
  └── jobstart() → Deno    (lua/ai-chat/job.lua)
          │ stdin:  JSON { model, system, messages, max_tokens }
          │ stdout: text deltas + "\n[DONE]\n"
          ▼
       Deno script         (deno/main.ts, deno/api.ts)
          └── Anthropic API / compatible endpoint (@anthropic-ai/sdk) streaming
```

The Deno process is spawned per request and exits when the stream finishes.
All conversation state lives in Lua.

See [.claude/docs/overview.md](.claude/docs/overview.md) for the full specification,
[.claude/docs/deepseek-provider-spec.md](.claude/docs/deepseek-provider-spec.md) for the provider
routing design, [.claude/docs/cmd-context-spec.md](.claude/docs/cmd-context-spec.md) for the
`@cmd` context token, [.claude/docs/file-glob-spec.md](.claude/docs/file-glob-spec.md) for
`@file:` globs, [.claude/docs/tree-grep-context-spec.md](.claude/docs/tree-grep-context-spec.md)
for `@tree` / `@grep:`, [.claude/docs/workflow-spec.md](.claude/docs/workflow-spec.md) for
workflows, [.claude/docs/retry-spec.md](.claude/docs/retry-spec.md) for `/retry`,
[.claude/docs/compact-spec.md](.claude/docs/compact-spec.md) for `/compact`,
[.claude/docs/skills-spec.md](.claude/docs/skills-spec.md) for `@skill:`,
[.claude/docs/hunk-apply-spec.md](.claude/docs/hunk-apply-spec.md) for `gH`, and
[.claude/docs/input-completion-spec.md](.claude/docs/input-completion-spec.md) for input
completion.

## License

MIT — see [LICENSE](LICENSE).
