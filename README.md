# simple-ai-chat.nvim

A minimal, zero-dependency AI chat plugin for Neovim that talks to the
Anthropic Claude API (and Anthropic-compatible endpoints such as DeepSeek).
UI and keybindings are written in Lua; API communication is handled by a Deno
script spawned per request via `jobstart()`. No Neovim plugin dependencies.

## Features

- Two-pane chat window (output + input) with streaming responses
- Explicit context tokens: `@buf`, `@bufs`, `@sel`, `@file:`, `@tree`, `@grep:`, `@diag`, `@cmd:`, `@skill:`
- Sticky context pinned across the session
- Diff-and-apply for AI-generated code (SEARCH/REPLACE), with per-pair review (`gH`)
- Slash commands: `/retry`, `/compact`, `/model`, `/skills`, `/workflow`, ...
- Workflows: a plan → implement → review → fix loop with multiple personas,
  where the plugin (not the AI) decides transitions
- Skills (`SKILL.md`) via `@skill:<name>`
- Input completion with `<C-x><C-o>`
- Per-model provider routing (Claude / DeepSeek / other Anthropic-compatible endpoints)
- Automatic `CLAUDE.md` loading with `@import` expansion
- Project hooks from `.claude/settings.json` (`UserPromptSubmit` / `Stop`) for normal chat
- Hide/restore chat without losing the session; `/quit` discards it

## Requirements

- Neovim >= 0.9
- [Deno](https://deno.com/) >= 1.40 on `PATH`
- `ANTHROPIC_API_KEY` environment variable
- API key environment variable for each additional provider (e.g. `DEEPSEEK_API_KEY`), if used

Run `:checkhealth ai-chat` to check them.

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "h10hUI/simple-ai-chat.nvim",
  lazy = false,
  config = function()
    require("ai-chat").setup({})
  end,
}
```

Without lazy.nvim, add the plugin to your `runtimepath` and call
`require("ai-chat").setup({})`. On first run, the Deno script fetches its npm
dependencies automatically.

## Configuration

`setup()` is optional; defaults are shown below.

```lua
require("ai-chat").setup({
  model = "claude-sonnet-4-6", -- default model (change per session with /model)
  max_tokens = 8192,           -- max output tokens per request
  window = {
    width = 0.4,               -- fraction of the editor width
    input_height = 5,          -- input pane height (lines)
    side = "left",
  },
  context = {
    -- Limits for @file: globs (a single @file:<path> is not limited)
    file_glob = {
      max_files = 20,
      max_bytes = 200000,      -- total size in bytes
    },
  },
  -- Route models to other Anthropic-compatible endpoints (see Providers)
  providers = {
    -- { match = "^deepseek", base_url = "https://api.deepseek.com/anthropic", api_key_env = "DEEPSEEK_API_KEY" },
  },
  -- Extra workflows for /workflow (see Workflows)
  workflows = {},
  deno_script = nil,           -- nil: use the plugin's deno/main.ts
})
```

To keep your own mappings for `<leader>ac` / `<leader>aq`, disable the
defaults before the plugin loads:

```lua
vim.g.ai_chat_default_keymaps = 0
```

`0` (or `false`) disables the defaults; leaving it unset or setting any other
value keeps them. User commands (`:AiChatOpen` etc.) are always created, so you
can map them to any keys you like:

```lua
vim.g.ai_chat_default_keymaps = 0
vim.keymap.set("n", "<leader>cc", "<Cmd>AiChatToggle<CR>", { desc = "ai-chat: toggle" })
vim.keymap.set("n", "<leader>cq", "<Cmd>AiChatClose<CR>", { desc = "ai-chat: close" })
vim.keymap.set("x", "<leader>cc", ":AiChatSel<CR>", { desc = "ai-chat: open with the selected lines" })
```

## Quick start

1. Press `<leader>ac` to open the chat. Type in the lower pane and send with `<CR>` (normal mode) or `<C-CR>` (insert mode).
2. Attach context with `@` tokens: `@buf explain this code`, `@file:src/main.ts find the bug`.
3. When Claude returns a code block, press `ga` on it in the output pane to review the diff and apply it.
4. `<leader>aq` hides the chat. Open it again with `<leader>ac` to restore the
   same session (history, sticky context, draft, running jobs, workflow state).
   Use `/quit` when you want to discard the session.

## Usage

### Keymaps

**Global**

| Key | Action |
| --- | --- |
| `<leader>ac` | Open chat / toggle focus between panes |
| `<leader>ac` (visual) | Open chat with the selection as `@sel` |
| `<leader>aq` | Hide chat (session and buffers are kept) |

User commands: `:AiChatOpen` (open / restore), `:AiChatClose` (hide), `:AiChatToggle` (open / restore / toggle focus), `:[range]AiChatSel` (open with the lines in the range as `@sel`).

`:AiChatSel` always takes whole lines, because a `:` range has no columns. The
default visual `<leader>ac` keeps the exact characters you selected.

Hiding closes only the input/output windows. Buffers, session state and running
requests or workflows stay alive; a hidden completion sends one INFO
`vim.notify`. Restoring reattaches the existing buffers to new windows in the
current tab without reloading stickies or resetting state. `/quit` destroys the
session (windows, buffers, state, running job). See
[hide-restore-spec.md](.claude/docs/hide-restore-spec.md).

The global keymaps are not created when `vim.g.ai_chat_default_keymaps = 0` is
set before the plugin loads. User commands are always available.

**Output pane**

| Key | Action |
| --- | --- |
| `i` | Focus input pane |
| `<C-c>` | Stop streaming, or cancel while `@` tokens are expanding |
| `gp` | Pin the `@token` under the cursor |
| `ga` | Apply the code block at the cursor (diff) |
| `gA` | Apply all code blocks, one after another |
| `gH` | Review each SEARCH/REPLACE pair (adopt `<CR>` / reject `q`) |
| `gy` | Yank the code block |
| `]]` / `[[` | Next / previous code block |
| `R` | Resume an aborted workflow |

**Input pane**

| Key | Mode | Action |
| --- | --- | --- |
| `<CR>` | normal | Send |
| `<C-CR>` | insert | Send |
| `<C-c>` | normal/insert | Stop streaming, or cancel while `@` tokens are expanding |
| `<Esc>` / `<C-j>` | normal | Focus output pane |
| `<Up>` / `<Down>` | normal | Prompt history |
| `<C-x><C-o>` | insert | Complete (see below) |

### Completion

`<C-x><C-o>` completes:

| At | Candidates |
| --- | --- |
| start of the first line `/` | slash command names |
| `@` | the nine token names |
| `@file:` | file paths (glob input is kept) |
| `@tree:` | directories |
| `@skill:` | valid skill names |
| `@grep:` / `@cmd:` | none |

It uses the buffer's `omnifunc`; `<C-x><C-o>` is pinned buffer-locally so global
mappings (e.g. fzf-complete) cannot take it over. There is no automatic popup.
See [input-completion-spec.md](.claude/docs/input-completion-spec.md).

### Context tokens

Reference `@` tokens in your prompt; they are expanded into the message.

| Token | Content | Pin |
| --- | --- | --- |
| `@buf` | The buffer focused before opening chat | ✓ |
| `@bufs` | All regular buffers that are listed or shown in a window. Listed but unloaded ones (e.g. added with `:badd`) are read from disk | ✓ |
| `@sel` | Last visual selection (auto-set when opened from visual mode or with `:AiChatSel`) | ✓ |
| `@file:<path>` | File contents. With `*` `?` `[...]` `{...}`: glob (files only, 20 files / 200 KB max by default); add `!<pattern>` to exclude files | ✓ |
| `@tree` / `@tree:<dir>` | File list of the working directory or a subdirectory (git-aware) | ✓ |
| `@grep:<pattern>` | Search results (POSIX extended regex; no spaces in the pattern) | ✓ |
| `@diag` | LSP diagnostics of the original buffer (builtin LSP + coc.nvim) | ✓ |
| `` @cmd:`<command>` `` | Output of an external command (`sh -c`) | ✗ |
| `@skill:<name>` | Body of a skill's `SKILL.md` | ✓ |

```
@diag fix all the errors please
@file:lua/ai-chat/*.lua explain how these modules fit together
@file:src/**/*.ts!*test*!*.d.ts review these files
@tree:lua list the modules
@grep:build_user_content where is this used?
@cmd:`git diff --staged` write a commit message for this
@skill:pdf summarize this PDF
```

- All expansion happens when you send. `@cmd` / `@tree` / `@grep:` results are
  also shown in the output pane.
- `@cmd`, `@tree` and `@grep:` run one at a time in the background, so Neovim stays
  usable. The request is sent when they finish; `<C-c>` cancels it.
- `@cmd`, `@tree` and `@grep:` stop after 10 seconds (`[timeout after 10s]`).
  Output limits: `@cmd` 100 KB, `@tree` 2,000 entries / 100 KB, `@grep:` 500 lines / 100 KB.
- Exclude files from a glob with `!<pattern>` (repeatable). A pattern without `/` is
  compared with the file name (`!*test*`), one with `/` with the whole path
  (`!*/node_modules/*`). Matching is case-sensitive, and excluded files do not
  count toward the limits.
- The `@file:` glob limits can be changed with `context.file_glob` in `setup()`.
  Values must be numbers of 1 or more; invalid values show a warning and fall back to the default.
- `@cmd` cannot be pinned (it would re-run on every send).
- The AI never runs commands or explores the filesystem itself. It asks you to
  include `` @cmd:`...` ``, `@tree` or `@grep:` when it needs that information.

Details: [cmd-context-spec.md](.claude/docs/cmd-context-spec.md),
[file-glob-spec.md](.claude/docs/file-glob-spec.md),
[tree-grep-context-spec.md](.claude/docs/tree-grep-context-spec.md).

### Sticky context

Pinned tokens are attached to every send and shown in the input pane's winbar
(e.g. `📌 @buf @diag`). Tokens already in the prompt are not duplicated. They
last for the session (kept while hidden; reset by `/quit` or a new session).

| Action | How |
| --- | --- |
| Add | `/pin @buf @diag`, or `gp` on a token in the output pane |
| Remove one | `/unpin @buf` |
| Clear all | `/unpin` |

A project can ship default stickies in `<cwd>/.ai-chat/stickies.yaml`. They seed
the session when the chat opens:

```yaml
# .ai-chat/stickies.yaml
stickies:
  - "@buf"
  - "@file:lua/ai-chat/chat.lua"
  - "@tree:lua"
```

- Only a small YAML subset is read (`stickies:` + `- value` items, `#` comments).
  Anything else ignores the whole file with a warning.
- Invalid tokens (including `@cmd:` and arguments containing spaces) are skipped
  one by one with a warning. `@sel` only has content in a session opened from a selection (otherwise a warning is shown).
- Read once when a new session is created, through Neovim's trust check.
  Restoring a hidden chat does not reload them. `/pin` / `/unpin` never write
  back to the file.

Details: [default-stickies-spec.md](.claude/docs/default-stickies-spec.md).

### Slash commands

| Command | Action |
| --- | --- |
| `/clear` | Clear conversation history, summary and workflow state (the output log stays) |
| `/quit` | Discard the session and close its windows/buffers |
| `/pin <tokens...>` | Add tokens to sticky context |
| `/unpin [tokens...]` | Remove tokens (all if none given) |
| `/model [name]` | Switch the session model; without a name, show the current one |
| `/system <text>` | Set an extra system prompt for the session |
| `/retry [text]` | Regenerate the last request; with `text`, replace the last prompt |
| `/compact` | Summarize the conversation and continue with the summary |
| `/skills` | List available skills with their source (personal / project) |
| `/workflow [name] <task>` | Run a workflow; without arguments, list workflows |

- **`/retry`** re-sends the stored prompt without re-expanding `@` tokens or
  re-running `@cmd`, and replaces the last reply. `/retry <text>` goes through
  the normal path (sticky + `@` expansion run again). See [retry-spec.md](.claude/docs/retry-spec.md).
- **`/compact`** summarizes the history, clears it, and adds the summary to
  later normal-chat / `/retry` requests. Workflow steps never get it.
  See [compact-spec.md](.claude/docs/compact-spec.md).
- While a request or workflow is running, `/retry` and `/compact` are ignored like any send.

## Advanced

### Providers

Each `providers` entry has `match` (Lua pattern tested against the model
name), `base_url` (Anthropic-compatible endpoint) and `api_key_env` (name of the
environment variable holding the key).

- The first matching entry wins. No match → Anthropic (`api.anthropic.com`).
- The model name is the one in effect, including changes made with `/model`.
- The provider's key is passed to the Deno process only. If `api_key_env` is
  unset, the request fails; your `ANTHROPIC_API_KEY` is never sent to the provider.

```text
/model deepseek-flash
/model claude-sonnet-4-6   ← back to Anthropic
```

Notes:

- Do not point `ANTHROPIC_BASE_URL` at a provider in your shell (it would also
  redirect tools such as Claude Code). Keep the endpoint in `providers`.
- `/clear` keeps the session model; it is kept while hidden and resets when the session is discarded (`/quit`).
- DeepSeek models may think before answering, so a very small `max_tokens` can
  yield an empty reply.

See [deepseek-provider-spec.md](.claude/docs/deepseek-provider-spec.md).

### Skills

`@skill:<name>` expands the body of a Claude Code skill. Skills are never
triggered automatically.

- Sources (one level deep): `~/.claude/skills/<name>/SKILL.md` (personal) and
  `<cwd>/.claude/skills/<name>/SKILL.md` (project). Personal wins on a name clash.
- A skill is valid when its front matter has a non-empty `name` and `description`.
- Normal-chat requests include an index of valid skills in the system prompt.
  Workflow steps and `/compact` do not.

See [skills-spec.md](.claude/docs/skills-spec.md).

### Workflows

`/workflow` runs a sequence of steps; each is an independent request with its
own persona. The built-in `default` is plan → implement → review → (fix → review)…
until the reviewer approves or `max_steps` (default 10) is reached.

```
/workflow @file:lua/ai-chat/job.lua add a timeout
/workflow review @buf review this buffer
/workflow @cmd:`git diff` @cmd:`deno task test` fix the failing test
```

- If the first word is a workflow name, that workflow is used; otherwise the
  whole text is the task for `default`.
- `@` tokens and sticky context are expanded **once**, at the start. The AI
  cannot run commands during a workflow, so put what it needs in the task.
- Transitions are decided by the plugin: a step with `rules` ends with a marker
  line such as `[APPROVE]` / `[REJECT]`; a missing or unknown marker aborts.
- `<C-c>` stops it. Edits are **never applied automatically**; use `ga` / `gA`.
  After a workflow, `gA` covers only the blocks from the last editing step.

**Progress and results**

| What | Where |
| --- | --- |
| Progress | Output winbar: `▶ <workflow> · <step> · <n>/<max> · <MM:SS> · usage ...` |
| Result | `✓ COMPLETE · <n> steps · <MM:SS>` or `✗ ABORT (<reason>)` |
| Summary | Appended on exit: result, last marker, time, usage, diff candidates |
| Review | If there are candidates and you are in a chat pane, the `gA` queue opens (hidden: notification only) |
| Resume | `R` in the output pane after an `ABORT` |

`R` retries the failed step (API error, stop, bad marker). For `max_steps` it
asks for a new limit (default: current + 10) and continues with the next step.
It never re-expands `@` tokens, re-runs `@cmd`, or reloads definitions. The held
state is dropped by the next `/workflow`, `/clear`, or `/quit` (hiding keeps it).

**Defining workflows**

Define them in `setup({ workflows = ... })` or per project in
`<cwd>/.ai-chat/workflows.lua`. Priority: project > global > built-in `default`
(a same-name workflow is replaced as a whole). The project file goes through
`vim.secure.read()`, so Neovim asks you to trust it first.

```lua
-- <project>/.ai-chat/workflows.lua
return {
  review = {
    max_steps = 4,
    steps = {
      { name = "review", persona = "You are a code reviewer.", instruction = "{task}" },
    },
  },
}
```

| Step field | |
| --- | --- |
| `name`, `persona`, `instruction` | required |
| `model`, `rules`, `next`, `edits` | optional (`rules`: `{ marker = "APPROVE", next = "COMPLETE" }`) |

`instruction` may use `{task}`, `{previous_response}`, `{last_edit}`,
`{edit_check}` and `{iteration}`. `next` and rule targets are a step name,
`COMPLETE` or `ABORT`. See [workflow-spec.md](.claude/docs/workflow-spec.md).

### Diff and apply

The built-in system prompt tells Claude to return edits as SEARCH/REPLACE blocks:

````
```typescript:src/foo.ts
<<<<<<< SEARCH
const x = 1;
=======
const x = 2;
>>>>>>> REPLACE
```
````

- A block may hold several pairs. A block without markers replaces the whole file.
- A non-empty SEARCH that matches more than once in the target is not applied
  (the first match is not replaced). The error reports the match count and asks
  for surrounding context to make the SEARCH unique. An empty SEARCH is exempt
  and still creates content.
- A path that names a loaded buffer is applied to that buffer: SEARCH matching,
  the left side of the diff, edit checks and the apply all use the buffer
  contents (including unsaved edits). The buffer stays modified and the file on
  disk is not written. Paths without a loaded buffer are read and written on disk.
- A target path that does not exist is created (with parent directories) on apply.

| Key | Behavior |
| --- | --- |
| `ga` | Opens a vimdiff tab (left: current, right: result). Edit the right side to drop hunks, `<CR>` applies, `q` cancels, `]]` / `[[` jump between hunks |
| `gA` | The same, for every block in turn |
| `gH` | One tab per SEARCH/REPLACE pair: `<CR>` adopts, `q` rejects. Nothing is written until all pairs are decided, and the file is written once |

See [hunk-apply-spec.md](.claude/docs/hunk-apply-spec.md).

### CLAUDE.md auto-loading

On every send, these are added to the system prompt (before any `/system` text):

1. `~/.claude/CLAUDE.md` (user-global)
2. `<cwd>/CLAUDE.md`, or `<cwd>/.claude/CLAUDE.md` if the former is absent

- Parent-directory files are not loaded.
- `@path` imports inside CLAUDE.md are expanded recursively (max depth 5).
  Paths are relative to the importing file; `~/` and absolute paths work;
  code spans / fenced blocks are left alone; missing files and cycles are left as-is.
- Other files under `.claude/` are loaded only when imported this way.

See [claude-md-import-spec.md](.claude/docs/claude-md-import-spec.md).

### Project hooks (.claude/settings.json)

Normal chat executes Claude Code command hooks declared in the project's
`.claude/settings.json` (only `hooks.UserPromptSubmit` and `hooks.Stop`):

- The file is read on every normal send after the same trust check as default
  stickies (`filereadable` → `vim.secure.read`). `matcher` is ignored; only
  entries with `type: "command"` run, in declaration order. `timeout` is in
  seconds (default 10).
- A missing file is silent. An untrusted file prints an `[info]` line; invalid
  JSON or hook shape prints an `[ERROR]` line. In both cases hooks are skipped
  and the send continues.
- `UserPromptSubmit` receives `{"prompt": ...}` on stdin and appends
  `hookSpecificOutput.additionalContext` to the end of the user message
  (blank-line separated, not the system prompt) and shows it in the output pane.
- `Stop` runs only after a normally completed response and receives
  `{"transcript_path": ..., "stop_hook_active": ...}` (a temporary jsonl of the
  current history, deleted afterward). A `decision: "block"` response is
  retried once: the first reply stays, `reason` is added as a user message, and
  the resent `Stop` receives `stop_hook_active: true`; a second block is ignored.
- Hook failures (non-zero exit, stdin write failure, timeout, non-empty invalid JSON
  output; empty output is a normal no-op) print `[ERROR] hook <Event>: <reason>` and never stop the send or reply.
- `/retry`, `/workflow` steps, and `/compact` never run hooks.

See [hooks-spec.md](.claude/docs/hooks-spec.md).

## How it works

```
Neovim (Lua)
  │
  ├── UI & keymaps         (lua/ai-chat/chat.lua, plugin/ai-chat.lua)
  ├── Context expansion    (lua/ai-chat/context.lua)
  ├── CLAUDE.md loading    (lua/ai-chat/claude_md.lua)
  ├── Slash commands       (lua/ai-chat/commands.lua)
  ├── Completion           (lua/ai-chat/completion.lua)
  ├── Skills               (lua/ai-chat/skills.lua)
  ├── Hooks                (lua/ai-chat/hooks.lua)
  ├── Workflows            (lua/ai-chat/workflow.lua)
  ├── Diff & apply         (lua/ai-chat/diff.lua)
  ├── Health check         (lua/ai-chat/health.lua)
  └── jobstart() → Deno    (lua/ai-chat/job.lua)
          │ stdin:  JSON { model, system, messages, max_tokens }
          │ stdout: text deltas + "\n[DONE]\n"
          ▼
       Deno script         (deno/main.ts, deno/api.ts)
          └── Anthropic API / compatible endpoint (@anthropic-ai/sdk) streaming
```

The Deno process is spawned per request and exits when the stream finishes.
All conversation state lives in Lua.

## Development

```sh
nvim --headless -u NONE -l test/lua/run.lua   # Lua tests (from the repository root)
cd deno && deno task fmt && deno task lint
```

## Documentation

- `:help ai-chat` inside Neovim ([doc/ai-chat.txt](doc/ai-chat.txt))
- [Full specification](.claude/docs/overview.md)
- Per-feature specs: [.claude/docs/](.claude/docs/)

## License

MIT — see [LICENSE](LICENSE).
