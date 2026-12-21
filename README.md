# IntelliJ LSP for Neovim — ⚠️ EXPERIMENTAL ⚠️

https://github.com/user-attachments/assets/54f27900-c93a-4399-b78f-ac0a93856244

A Neovim client for the `intellij-server` bundle: indexing, navigation, diagnostics, completion,
quick fixes and refactorings, type and call hierarchy, formatting, file templates, run/debug and
git for Java and Kotlin from a single server. Requires Neovim 0.12+ and about 2 GB of free memory
for the server, more while a Maven or Gradle import runs beside it.

The plugin supports the latest Neovim release and the one before it, today 0.13 and 0.12, the same
pair nvim-dap supports. On Ubuntu 26.04 LTS, whose apt package is 0.11, install Neovim from the
[release tarball or AppImage](https://github.com/neovim/neovim/releases) or from Homebrew.

The plugin itself is Apache 2.0 licensed. The `intellij-server` bundle it downloads is a separate
JetBrains product with its own license (`EULA.txt` inside the bundle), which the plugin asks you to
accept on first start. Every server build starts with a free 30-day trial; after that it needs an
IntelliJ IDEA Ultimate subscription.

## Project status

⚠️ **This project is in pre-alpha.** ⚠️

Expect rough edges: features may be incomplete or broken, and configuration options, commands and
key mappings can change between releases without a deprecation period. Please report what breaks,
but do not depend on it for daily work yet.

The `intellij-server` bundle is now released and requires a license, so the plugin supports
licensing (trial, JetBrains Account, activation code, license server) even though the plugin
itself is still pre-alpha.

At this stage we can't make promises about the roadmap or the pace of development, so features and
release timing may shift as the project evolves.

## Quick start

No option is required. With nothing configured the plugin downloads the published
`intellij-server` bundle for your platform on first start, detects Maven, Gradle, Bazel or JPS
projects, and analyzes your code with the JDK your project configures.

The download uses `curl`. The Linux bundle is extracted with `tar`. The macOS and Windows bundles
are zip archives, extracted with `unzip`, or with bsdtar when `unzip` is not on `PATH`. macOS ships
both. Windows has no `unzip`, but Windows 10 1803 and Windows Server 2019 onwards ship `curl` and
bsdtar (`C:\Windows\System32\tar.exe`), which the plugin then uses. On an older Windows, or if
extraction fails there, add a folder with `unzip` to `PATH`, such as `C:\Program Files\Git\usr\bin`
from Git for Windows, and restart Neovim.

With lazy.nvim, save this as a new file `lua/plugins/intellij-lsp.lua` inside your Neovim config
directory (if your lazy.nvim setup imports the `plugins` directory), or add it as one more entry to
the plugin list you pass to `require('lazy').setup({ ... })` in your `init.lua`. Your config
directory is what `:echo stdpath('config')` prints: `~/.config/nvim` on macOS and Linux,
`~/AppData/Local/nvim` on Windows.

```lua
{
  'JetBrains/intellij-lsp.nvim',
  dependencies = { 'mfussenegger/nvim-dap' }, -- optional: run and debug
  ---@module 'intellij-lsp'
  ---@type IntellijLspConfig
  opts = {},
}
```

Do not lazy-load the plugin on `ft = { 'java', 'kotlin' }`. Running `nvim` inside a project
directory starts the import from the build file (`pom.xml`, `build.gradle`, ...) before any source
file is open, and that only works if the plugin is loaded at startup. Loading it costs a few
milliseconds; a project with no build file and no Java or Kotlin buffer starts no server.

Two options you may need early on. They go inside the same `opts` table of the spec above, so
replace that table with this one:

```lua
opts = {
  server_path = '~/intellij-server/bin/intellij-server', -- use your own bundle instead of downloading
  default_sdk = '/path/to/jdk-21',                       -- JDK for projects that do not configure their own
}
```

Then open a Java or Kotlin file and run `:checkhealth intellij-lsp`.

### First start

Before the first server starts, the plugin asks for your region, shows the bundle's EULA (`a`
accepts), and asks whether to send usage statistics. The answers are stored and asked once;
`:IntellijLspLicense setup` asks again.

To skip the screens, for dotfiles shared across machines or for Neovim without a UI (`--headless`,
CI), set all three:

```lua
opts = {
  accept_eula = true,    -- after reading EULA.txt in the downloaded bundle
  region = 'europe',     -- africa, americas, apac, china, europe, middle_east, oceania
  data_sharing = 'none', -- full, anonymous, none
},
```

Headless Neovim cannot show the screens: it starts no server without `accept_eula = true`, and uses
the server's defaults (no region, no usage statistics) for the other two unless they are set.

Without a license, the server then starts but answers nothing, and the plugin offers to activate one
once per session: sign in with a JetBrains Account, start the 30-day trial, enter an activation
code, or use a license server. `:IntellijLspLicense` offers it again, or once licensed shows the
license and lets you change, remove or sign out; `:IntellijLspLicense <Tab>` lists the subcommands.
Over SSH the sign-in runs in a terminal, where you paste the code the sign-in page shows
(`:IntellijLspLicense login --code`). A license that is lost, enters its grace period or is about
to end (a trial with 7 days, then 1 day left) is announced once, and
`require('intellij-lsp').license()` puts it in your statusline (`IJ trial 5d`, `IJ unlicensed`).
Without a license, a note at the end of each buffer's first line says so, `grr`, `CTRL-]` and `K` open
the activation float naming what you asked for, and `gra` offers one action: activate a license.

`:checkhealth intellij-lsp` shows each running server's license and the consent it was started
with; `:help intellij-lsp-licensing` covers the rest, including the environment variables that
license the server from outside.

## Setup

Every option with its default. Copy this into your config and change what you need; an empty
`setup({})` also works and downloads the server bundle on first start.

Where it goes depends on your plugin manager. With lazy.nvim, do not call `setup()` yourself: put
the keys you want inside the `opts` table of the spec from the quick start, and lazy.nvim passes them
to `setup()`. With any other manager, or with no plugin manager, put this call in the `init.lua` of
your Neovim config directory (or a Lua file it requires) after the plugin is on your `runtimepath`.

```lua
require('intellij-lsp').setup({
  -- Server ------------------------------------------------------------------
  server_path = nil,              -- path to bin/intellij-server; nil downloads the published bundle
  server_download = true,         -- download and cache the bundle when server_path is unset
  accept_eula = nil,              -- true accepts the bundle's EULA.txt without asking; nil asks
  region = nil,                   -- africa|americas|apac|china|europe|middle_east|oceania; nil asks
  data_sharing = nil,             -- usage statistics: "full"|"anonymous"|"none"; nil asks
  license_hint = true,            -- without a license, say so at the end of each buffer's first line
  jvm_args = nil,                 -- extra JVM options for the server process
  filetypes = { 'java', 'kotlin' }, -- filetypes that start the server

  -- Project -----------------------------------------------------------------
  build_tool = nil,               -- force an importer: "maven", "gradle", "bazel", "jps"; "" skips import
  default_sdk = nil,              -- JDK home used to analyze your code (not to run the server)
  projects = {},                  -- explicitly configured projects when auto-detection is not enough

  -- Completion --------------------------------------------------------------
  autotrigger = true,             -- open the completion menu on "."
  completeopt = nil,              -- add menuone,fuzzy,noinsert to 'completeopt'; false keeps yours
  word_triggers = true,           -- also request completion while typing identifiers
  completion_delay = 100,         -- ms after the first letter of a word before asking the server
  enter_accepts_completion = true, -- <CR> accepts the selected completion

  -- Editor ------------------------------------------------------------------
  references = true,              -- grr opens a live-previewing reference list
  inlay_hints = true,             -- parameter and type hints
  inlay_hint_settings = nil,      -- merged over the built-in hint defaults
  folding = true,                 -- fold with the server's folding ranges
  document_highlight = true,      -- highlight the identifier under the cursor after 'updatetime'
  signature_help = true,          -- parameter popup when typing ( or , inside a call
  on_attach = nil,                -- function(client, bufnr), run after the plugin's own setup of each buffer
  keymaps = true,                 -- <leader> maps for hierarchy, symbols, run and debug; { prefix = '<localleader>' } moves them, false drops them
  format_on_save = false,         -- run IntelliJ's formatter on every write (:IntellijLspFormat by hand)
  file_templates = true,          -- offer IntelliJ file templates for a new, empty .java/.kt file
  intellij_extensions = true,     -- opt into the intellij/ protocol extensions: lazy quick fixes, variants, conflicts
  decompiler = true,              -- open jar:/jrt: URIs as decompiled source
  rename_files = false,           -- register :IntellijLspRename {path}
  colorscheme = true,             -- apply the bundled islands-dark scheme unless you set your own (turns on termguicolors)
  nowrap = false,                 -- set 'nowrap' like IntelliJ's default

  -- Messages ----------------------------------------------------------------
  progress = 'auto',              -- import and indexing progress on one line in the message area; 'auto' steps aside when another plugin shows LSP progress (e.g. fidget.nvim)
  build_output = 'on_failure',    -- open the output panel during import: 'always' | 'on_failure' | 'never'
  single_key_select = true,       -- answer numbered prompts with a bare digit

  -- Git, run, debug ---------------------------------------------------------
  git = true,                     -- :IntellijGitStatus, :IntellijGitDiff, :IntellijGitLog, :IntellijGitBranches
  run = true,                     -- run the main class at the cursor (needs nvim-dap)
  test = true,                    -- run and debug tests: lenses, <leader>rt / <leader>dt, results (needs run)
  debug = true,                   -- breakpoints, stepping, debug panel (needs run and nvim-dap)
})
```

Then `:checkhealth intellij-lsp`.

## Shortcuts

All mappings are buffer-local: the editor mappings exist only in buffers this server serves, the
panel mappings only inside their panel. Everything else (`CTRL-]` for definition, `K`, `gra`, `grn`,
`]d`, ...) is Neovim's built-in LSP behaviour.

The `<leader>` maps below can move to another prefix if they clash with your own:

```lua
keymaps = { prefix = '<localleader>' },  -- <localleader>rr, <localleader>ts, <localleader>b, ...
```

`keymaps = false` installs none of them; the `:IntellijLsp*` commands and the Run / Debug code
lenses work either way.

Every launch, test or not, is built first by the project's build tool. The server runs that
build itself, as part of the launch, so its output appears in the panel before the program's.

### Tests

JUnit 4, JUnit 5 and TestNG tests, in Java and Kotlin, get a Run Test and a Debug Test lens on
each test class and test method. `<leader>rt` (`:IntellijLspTest`) runs the test method the cursor
is in, or the whole class when the cursor is elsewhere in it. `<leader>dt`
(`:IntellijLspTestDebug`) does the same under the debugger, so breakpoints hit.

The tests run on IntelliJ's own test runner, with results in the output panel: `✓` passed,
`✗` failed with the expected and actual values and the stack trace, `○` skipped, then a summary
line. Failed tests also go to the quickfix list (`:copen`), each on the line that asserted.
`<leader>rT` (`:IntellijLspTestLast`) runs the last test run again.

### In a Java or Kotlin buffer

| Key | Action |
|---|---|
| `CTRL-]` | go to definition, into libraries and the JDK too (`CTRL-T` jumps back) |
| `<CR>` (insert mode) | accept the selected completion; opens a line when no menu is visible |
| `grr` | browse references with a live preview |
| `<leader>ts` / `<leader>tu` | type hierarchy: subtypes / supertypes of the class at the cursor |
| `<leader>ci` / `<leader>co` | call hierarchy: incoming / outgoing calls of the method at the cursor |
| `<leader>ws` | search workspace symbols (classes, methods, fields) |
| `(` or `,` (insert mode) | opens the parameter popup for the call being typed |
| `gra` | IntelliJ's intentions and quick fixes; variants and live templates are handled in place |
| `<leader>rr` | run the main at the cursor: of its class, else the file's top-level Kotlin `main` |
| `<leader>rl` | run the code lens on the current line (Run / Debug above a `main`, Run Test / Debug Test above a test) |
| `<leader>rd` | debug the main at the cursor, as `<leader>rr` picks it |
| `<leader>rt` | run the test at the cursor: the test method around it, else its class |
| `<leader>dt` | debug the test at the cursor |
| `<leader>rT` | run the last test run again |
| `<leader>b` | toggle a breakpoint on this line |
| `<leader>B` | breakpoint with a condition |
| `<leader>dc` | continue |
| `<leader>dn` / `<leader>di` / `<leader>do` | step over / into / out |
| `<leader>dq` | stop the debug session |
| `<leader>de` | evaluate the expression at the cursor (works on a visual selection too) |
| `<leader>dw` | watch the expression at the cursor |
| `<leader>dv` | open the debug panel (call stack, locals, watches) |

### Reference list (`grr`)

| Key | Action |
|---|---|
| `j` / `k` | step; the editor window previews that reference |
| `<CR>` | jump to the reference and close the list |
| `q` / `<Esc>` | close and return to where `grr` was pressed |

References inside libraries and the JDK are ordinary rows: stepping onto one previews the decompiled
class (or its attached sources), and `<CR>` jumps into it. This needs `decompiler = true` (the
default); with it off, those rows are listed but cannot be opened.

### Output panel (`:IntellijLspOutput`, runs, builds)

| Key | Action |
|---|---|
| `<CR>` | open the file a stack frame or compiler message refers to |
| `<C-c>` | stop the build, or the running program |
| `q` / `<Esc>` | close the panel; the program keeps running |

### Debug panel (`<leader>dv`)

| Key | Action |
|---|---|
| `j` / `k` | step the frame list; the editor previews each frame's source |
| `<CR>` | jump to the frame, or expand/collapse the variable under the cursor |
| `<Tab>`, `zo` / `zc` / `za` | expand or collapse the variable under the cursor |
| `c` / `n` / `i` / `o` | continue / step over / step into / step out |
| `e` | evaluate an expression (prompts) |
| `w` | add a watch (prompts) |
| `dd` | remove the watch under the cursor |
| `q` / `<Esc>` | close the panel |

### `:IntellijGitStatus`

| Key | Action |
|---|---|
| `j` / `k` | step; the editor shows that entry's diff |
| `<CR>` | open the file and close the list |
| `R` | refresh |
| `q` / `<Esc>` | close and return to where you were |

### `:IntellijGitDiff`

Neovim's own diff mode: `]c` / `[c` (or IntelliJ's `F7` / `Shift+F7`) move between hunks and
`do` takes the other side of a hunk. The revision pane is read-only, so `dp` is intercepted and
explains why.

The diff panes use the colours of IntelliJ's diff viewer. A deleted line is grey in the old pane,
and the changed words inside a line get a stronger colour. Each pane has a header with its
revision, and unchanged lines fold into one `⋯ N unchanged lines` bar. When your config does not set
'diffopt', the first diff switches it from `inline:char` to `inline:word`, because IntelliJ
highlights by words.

### `:IntellijGitLog`

| Key | Action |
|---|---|
| `j` / `k` | step; the editor shows that commit's affected files |
| `<CR>` | open the commit detail view |
| `/` | filter by message text |
| `a` | filter by author |
| `f` | filter by path |
| `r` | set a revision range |
| `c` | clear all filters |
| `b` | switch branch |
| `+` | load more commits |
| `R` | refresh |
| `q` / `<Esc>` | close and return to where you were |

### Commit detail view (from the log)

| Key | Action |
|---|---|
| `j` / `k` | step the file list; both diff panes refresh to show that file |
| `<CR>` | open the same diff in its own tab (`q` closes the tab) |
| `o` | open the file as it is now, on disk |
| `q` / `<Esc>` | close and return to where you were |

### `:IntellijGitBranches`

| Key | Action |
|---|---|
| `<CR>` | check out the selected branch |
| `R` | refresh |
| `q` / `<Esc>` | close and return to where you were |
