# AGENTS.md

Notes for anyone (human or agent) changing this repository. The README is the user manual; this file
covers how the code is put together and how to work on it.

## What this is

A Neovim client for JetBrains' `intellij-server` bundle: one LSP server that serves Java and Kotlin
with IntelliJ's indexing, inspections, completion, refactorings, run/debug and test running. The
plugin is pure Lua, has no required dependencies, and uses `mfussenegger/nvim-dap` (optional) for
run, test and debug. It is pre-alpha: options, commands and maps may change without deprecation.

The server is a separate, licensed JetBrains product. The plugin downloads a pinned bundle, asks for
region / EULA / data-sharing consent before the first start, and drives the server's licensing
protocol (trial, JetBrains Account, activation code, license server). An unlicensed server starts
but answers nothing, which the plugin turns into a visible hint instead of silent empty results.

## Respect the user's setup

People install this plugin into Neovim configs they have spent years tuning. A good experience out
of the box matters, but never at the cost of overriding or breaking what they already have. Every
change has to work for someone with a minimal config and for someone with a heavy one.

- **Never overwrite a choice the user made.** Change a global option only while the user has not
  set it (`nvim_get_option_info2(...).was_set`, as `theme.lua` does for 'termguicolors' and
  `git/diff.lua` for 'diffopt'). Append to list options instead of assigning
  (`setup_completeopt`). Apply the bundled colorscheme only when no other is active
  (`vim.g.colors_name`).
- **Scope everything to what the plugin serves.** Keymaps are buffer-local to the buffers this
  server attaches to (so `grr` elsewhere keeps the user's own LSP), and new maps hang off the
  configurable prefix in `keymaps.lua`, never a bare key in the user's namespace.
- **Every feature has an off switch.** A new behaviour gets a `setup()` option, and the `:IntellijLsp*`
  command keeps working with the map turned off. The user's `on_attach` runs after the plugin's.
- **Wrap, don't replace, shared hooks.** When taking over something global such as `vim.ui.select`,
  keep the previous value as the fallback and restore it on teardown (`select.lua`). Step aside
  when another plugin already does the job (`progress = 'auto'` with fidget.nvim).
- **Highlights lose to the user.** Define groups with `default = true` and link to standard groups
  rather than hard-coding colours, so any colorscheme and any `:highlight` override wins.
- **Be quiet and cheap.** Report into the message area rather than opening windows unasked, load
  modules lazily on first use, and start no server where there is no Java, Kotlin or build file.
  `setup()` must be safe to call more than once (plugin managers re-run specs).
- **No surprises on first start.** Defaults should work with an empty `setup({})`; anything the
  user must decide (consent, license) is asked once, explained, and can be preset in config.

The same goes for contributors: repository tooling is opt-in and must not change a developer's
global git or Neovim configuration.

## Supported Neovim

The latest release and the one before it, the same pair nvim-dap supports: today **0.12 and 0.13**.
`M.MIN_NVIM` in `lua/intellij-lsp/init.lua` is the floor, and `setup()` refuses to start below it.

- Do not add workarounds for versions below the floor; they were removed on purpose (see `165311b`).
- Do not call private `vim.lsp.*` / `vim.lsp.util._*` functions. 0.13 removed some that older code
  relied on (`position.lua` exists because of that). Prefer public API that exists on both versions.
- When dropping or adding a version, update `MIN_NVIM`, the README, `doc/intellij-lsp.txt`, the
  health check and the CI matrix in `.github/workflows/tests.yml` together.

## Layout

```
plugin/intellij-lsp.lua      guard only; nothing starts until require('intellij-lsp').setup()
colors/islands-dark.lua      :colorscheme entry point, delegates to intellij-lsp.theme
doc/intellij-lsp.txt         :help file
lua/intellij-lsp/
  init.lua                   setup(), config defaults, the IntellijLspConfig type, user commands
  client.lua                 vim.lsp.start config: root detection, capabilities, settings,
                             init options, and RESPONSE_FIXES (see below)
  launch.lua                 server command line and environment
  server_bundles.lua         pinned server version, URLs, sizes, sha256 per OS/arch
  server_download.lua        download, verify, extract, cache the bundle
  consent.lua, eula.lua      region / EULA / data-sharing before the first start
  licensing.lua              the jetbrains/licensing/* protocol (state + requests)
  activation.lua, license.lua, signin.lua
                             activation float, :IntellijLspLicense, browser / remote sign-in
  extensions.lua             intellij/* protocol extensions, gated by `intellij_extensions`
  versions.lua               document-version translation (works around a server bug)
  progress.lua, status.lua   import/indexing progress and the custom ready notifications
  editor.lua                 standard LSP features Neovim has but does not wire up
  references.lua, preview.lua, decompiler.lua
                             grr list with live preview; jar:/jrt: URIs as decompiled buffers
  run.lua, test.lua, debug.lua, output.lua
                             run/test/debug through nvim-dap, the shared output panel
  markdown.lua, entities.lua hover layout and HTML-entity decoding
  snippet_edit.lua           SnippetTextEdit inside workspace/applyEdit
  templates.lua, workspace.lua, select.lua, keymaps.lua, health.lua
  git/                       :IntellijGit* views; independent of the LSP (never calls vim.lsp)
  theme.lua, theme/          the bundled Islands Dark colorscheme
test/                        headless test scripts (see Testing)
cog.toml                     Conventional Commits rules for cocogitto (CI)
.githooks/commit-msg         opt-in local commit message check; no install needed
```

Every module starts with a header comment saying what it does and, more importantly, why it is
shaped the way it is. Read it before changing the module, and keep it accurate when you do.

## How the client deals with the server

- **Response fixes.** When the server sends something Neovim mishandles, the fix is a pure function
  registered in `RESPONSE_FIXES` in `client.lua`, keyed by LSP method, which rewrites the result
  before any caller sees it. A handler-table override is not enough because `vim.lsp.completion`
  and code lenses pass their own callbacks. New server quirks go here, with a unit test in
  `test/units.lua` and a comment describing the server behaviour.
- **Server bugs worked around client-side** are documented at the workaround (`versions.lua`,
  `clamp_semantic_tokens`, ...). Name the server version you observed it on.
- **Paths and URIs.** Resolve paths with `vim.uv.fs_realpath` before building URIs: on macOS `/tmp`
  is a symlink and a URI for the unresolved path names a document the server never opened, so
  requests silently return nothing. Library locations arrive as `jar:` / `jrt:` URIs; open them
  through `decompiler.lua` / `preview.lua`, never by passing the URI to `:edit`.
- **The VS Code extension is the reference client.** Licensing replies, timeouts and wording follow
  it, so both clients behave the same. When unsure how the server expects to be driven, check what
  the extension does.
- **Bumping the server.** Change `version` in `server_bundles.lua`, replace every `sha256` with the
  `.sha256` file beside each archive on the CDN, and every `size` with each archive's
  `Content-Length`. Use a release bundle, not a nightly (nightlies stop starting after 5 days).
  Run the E2E suites against the new bundle.

## Testing against the latest nightly server

The plugin downloads a pinned release. To check a change against what the server is about to ship,
or to see whether a server fix landed, run a nightly bundle. Nightlies carry an EAP license, so they
start licensed without a trial or an account, and they stop starting 5 days after their build date:
fetch a new one when it expires.

There is no "latest nightly" URL yet (LSP-2960 asks for one). The build number is published only
inside the pre-release VS Code extension on Open VSX, in `extension/server-bundle.json`:

```sh
target=darwin-arm64   # darwin-x64, linux-x64, linux-arm64, win32-x64, win32-arm64
tmp=$(mktemp -d)

# 1. Find it: the pre-release extension (~60 MB) names the bundle, its version and its sha256.
vsix=$(curl -s "https://open-vsx.org/api/JetBrains/intellij-server/$target/pre-release" \
  | sed -n 's/.*"download":"\([^"]*\)".*/\1/p')
curl -sL -o "$tmp/ext.vsix" "$vsix"
unzip -p "$tmp/ext.vsix" extension/server-bundle.json > "$tmp/bundle.json"
cat "$tmp/bundle.json"
url=$(sed -n 's/.*"url": *"\([^"]*\)".*/\1/p' "$tmp/bundle.json")
version=$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$tmp/bundle.json")

# 2. Download it (~400 MB) and compare the checksum with the sha256 printed above.
curl -L -o "$tmp/bundle" "$url"
shasum -a 256 "$tmp/bundle"   # Linux: sha256sum

# 3. Extract it. The archive has one top-level directory; strip it so bin/ sits directly under
#    the version. The .sit (macOS) and .win.zip archives are zips, which bsdtar (macOS `tar`,
#    Windows `tar.exe`) reads too; Linux bundles are .tar.gz.
dest=~/intellij-server-nightly/$version
mkdir -p "$dest" && tar -xf "$tmp/bundle" --strip-components=1 -C "$dest"
rm -rf "$tmp"
echo "$dest/bin/intellij-server"
```

Then test with it:

- **E2E suites:** `IJLS_SERVER=~/intellij-server-nightly/<version>/bin/intellij-server` in front
  of any server suite from [Testing](#testing).
- **By hand:** set `server_path = '~/intellij-server-nightly/<version>/bin/intellij-server'` in
  your config (it skips the download), restart Neovim, open a Java or Kotlin file, and run
  `:checkhealth intellij-lsp`. It should show the nightly's version and an EAP license.
- Note the build number in the commit or PR when a change depends on behaviour only a nightly has,
  and do not move `server_bundles.lua` to a nightly: users would get a server that stops starting
  within days.

## Testing

There is no test framework. Each file in `test/` is a standalone script run with Neovim's `-l`; it
prints `ok   <name>` or `FAIL <name>  -> detail` per check and exits non-zero on any failure.

Server-free suites, run in CI on every PR (0.12.x, 0.13.x, nightly as non-blocking):

```sh
nvim --headless -u NONE -l test/units.lua         # pure logic: launch, eula, client fixes, ...
nvim --headless -u NONE -l test/git_units.lua     # git parsers on captured real git output
nvim --headless -u NONE -l test/git_e2e.lua       # a throwaway git repo; needs git on PATH
nvim --headless -u NONE -l test/debug_panel.lua   # stand-in nvim-dap session
nvim --headless -u NONE -l test/references.lua
nvim --headless -u NONE -l test/theme.lua
```

Server suites, which need a real bundle and a licensed machine, so they run locally only:

```sh
IJLS_SERVER=<bundle>/bin/intellij-server nvim --headless -u NONE -l test/java_e2e.lua
IJLS_SERVER=... nvim --headless -u NONE -l test/kotlin_e2e.lua
IJLS_SERVER=... IJLS_DAP=<nvim-dap checkout> nvim --headless -u NONE -l test/run_e2e.lua [maven|gradle]
IJLS_SERVER=... IJLS_DAP=... nvim --headless -u NONE -l test/kotlin_run_e2e.lua [maven|gradle]
IJLS_SERVER=... nvim --headless -u NONE -l test/completion_accept_e2e.lua   # NVIM_BIN, RUNS optional
IJLS_SERVER=... nvim --headless -u NONE -l test/licensing_e2e.lua           # skips if signed in to a JetBrains Account
```

`test/completion_bench.lua` is a benchmark, not a test; its header shows how to run it.

Conventions for tests:

- Use the local `check(name, cond, detail)` helper every suite defines; keep the output format.
- Generate fixtures (Maven/Gradle projects, git repos) in `vim.fn.tempname()` directories so a suite
  is safe to rerun. Git parser fixtures are real captured output, not hand-written.
- Suites must pass on a Linux CI runner as well as macOS: no clipboard provider, no display, and
  `signin.remote()` is true there, so stub what depends on the machine.
- Anything that needs keys processed (completion, mappings) drives a second headless Neovim over
  RPC, because keys queued from a `-l` script are not processed by its own loop.
- Run the suites a change touches before calling it done, and say which ones you ran. For changes
  to server interaction, run the relevant E2E suite if a bundle is available, and say so if not.

## Code style

- Lua, 2-space indent, single-quoted strings, `local M = {}` modules. No formatter or linter is
  configured; match the surrounding code.
- LuaCATS annotations (`---@class`, `---@field`, `---@alias`, `--- @param`) on public functions and
  config. When adding an option, update **all** of: the defaults and the `IntellijLspConfig` class in
  `init.lua`, the commented `setup({...})` block in the README, `doc/intellij-lsp.txt`, and the
  health check if it can fail silently.
- Comments explain *why*: the observed behaviour, the Neovim or server version, the ticket.
  Functions exposed only for tests are prefixed with `_` (`M._contains`).
- User-facing commands are `:IntellijLsp*` and `:IntellijGit*`. Plugin maps are buffer-local and
  hang off the prefix in `keymaps.lua`; never hard-code `<leader>`.
- Keep `git/` free of `vim.lsp`; git works in any buffer and any repository.

## Commits and pull requests

Commits follow [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/),
checked by [cocogitto](https://docs.cocogitto.io) with the rules in `cog.toml`. CI
(`.github/workflows/commits.yml`) runs `cog check` on the pull request's own commits (older history
is never checked) and `cog verify` on its title, so it holds for both rebase and squash merges.

```
type(optional-scope)!: imperative description, starting lowercase

Body: what was wrong or missing and why this is the fix, wrapped at ~72 columns.

BREAKING CHANGE: what users must change (with `!` in the header)

https://youtrack.jetbrains.com/issue/NVIMLSP-41
#NVIMLSP-41 Fixed
```

- Types: `feat`, `fix`, `docs`, `test`, `ci`, `build`, `refactor`, `perf`, `style`, `chore`,
  `revert`. A new or changed user option is a `feat` (or `fix`), not a type of its own.
- Issues live in YouTrack project **NVIMLSP**. Link the issue in the body; a `#NVIMLSP-n Fixed`
  line closes it.
- Local check, opt-in and with nothing to install:
  `ln -s ../../.githooks/commit-msg .git/hooks/commit-msg`. The hook runs `cog verify` when
  cocogitto is on PATH and a built-in header check otherwise; either way it also enforces the
  lowercase description and refuses merge commits. It is a symlink into this clone's
  `.git/hooks`, not `core.hooksPath`, so any other hooks you have keep running. If you change the
  allowed types, change `cog.toml` and the hook together.
- History is linear: no merge commits, in a branch or on `main`. Update a branch with
  `git rebase origin/main` (or `git pull --rebase`), never `git merge`; CI and the hook reject a
  merge commit. PRs are merged by rebase (each commit lands as written) or squash (the title
  becomes the commit). Keep each commit self-contained and passing.
- Branches go to `origin` (`JetBrains/intellij-lsp.nvim`), not to personal forks.
