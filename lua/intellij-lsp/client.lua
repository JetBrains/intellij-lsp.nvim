--- LSP client configuration.

local launch = require('intellij-lsp.launch')
local licensing = require('intellij-lsp.licensing')
local progress = require('intellij-lsp.progress')
local versions = require('intellij-lsp.versions')

local M = {}

M.NAME = 'intellij'

M.FILETYPES = { 'java', 'kotlin' }

M.ROOT_MARKERS = {
  'pom.xml',
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
  'MODULE.bazel',
  '.git',
}

--- Build files that justify starting the server with no source file open.
---
--- Deliberately NOT `ROOT_MARKERS`: that list ends in `.git`, which is a fine last-resort fallback
--- once we already know we are looking at a Java or Kotlin buffer, but as an *activation* trigger it
--- would mean any checkout of any language starting a multi-minute IntelliJ import with nothing to
--- index.
---
--- Four more build-file names -- `BUILD`, `WORKSPACE`, `WORKSPACE.bazel`, `.bazelproject` -- are
--- left out on purpose, not by oversight. They suit a different and much cheaper question ("did a
--- file the build cares about change, so offer a reload"), which is reversible in a way that an
--- import is not. `BUILD` in
--- particular is a plain extensionless name that collides outside Bazel, and a Bazel repo modern
--- enough to be worth importing has `MODULE.bazel`. Opening any .java/.kt file still starts the
--- server there.
M.BUILD_FILE_MARKERS = {
  'pom.xml',
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
  'BUILD.bazel',
  'MODULE.bazel',
}

local GRADLE_SETTINGS = { 'settings.gradle', 'settings.gradle.kts' }
local GRADLE_BUILD = { 'build.gradle', 'build.gradle.kts' }

--- @param dir string
--- @param names string[]
--- @return boolean
local function has_any(dir, names)
  for _, name in ipairs(names) do
    if vim.uv.fs_stat(dir .. '/' .. name) then return true end
  end
  return false
end

--- Directories that `dir/pom.xml` aggregates, as a set of normalized absolute paths.
---
--- Reads `<module>` (Maven 3) and `<subproject>` (Maven 4) entries with a text match rather than an
--- XML parser, after stripping comments so a commented-out module does not count. Entries inside
--- `<profiles>` count too: a profile module is still part of the build the user would open. An entry
--- may name the module's pom file instead of its directory, which resolves to the same directory.
--- @param dir string
--- @return table<string, true>
local function pom_modules(dir)
  local modules = {}
  local fd = io.open(dir .. '/pom.xml', 'r')
  if not fd then return modules end
  local text = fd:read('*a'):gsub('<!%-%-.-%-%->', '')
  fd:close()
  for _, tag in ipairs({ 'module', 'subproject' }) do
    for entry in text:gmatch('<' .. tag .. '>%s*(.-)%s*</' .. tag .. '>') do
      local path = vim.fs.normalize(dir .. '/' .. entry)
      if path:match('%.xml$') then path = vim.fs.dirname(path) end
      modules[path] = true
    end
  end
  return modules
end

--- Widens a directory holding a build file to the root of the build it belongs to.
---
--- The nearest build file is often one module of a larger build, and imported on its own a module
--- cannot resolve its siblings: in antonarhipov/school-kernel, `kernel-cli` alone fails the Maven
--- import on `kernel-contract:1.0.0-SNAPSHOT`, which leaves no classpath and no completion.
---
---   * Gradle: the nearest `settings.gradle(.kts)` at or above `dir`, which is how Gradle itself
---     finds the build root. A `build.gradle` with no settings file above is its own build.
---   * Maven: climb while an ancestor's `pom.xml` lists the current root as a module. A `pom.xml`
---     nothing lists (an example project, a test fixture) stays a project of its own. `.mvn/` is not
---     used as a shortcut: it marks where Maven reads its config, not which modules form a build.
---   * Bazel's `MODULE.bazel` and the `.git` fallback are roots already.
--- @param dir string
--- @return string
function M.build_root(dir)
  dir = vim.fs.normalize(dir)
  if has_any(dir, GRADLE_SETTINGS) then return dir end

  if vim.uv.fs_stat(dir .. '/pom.xml') then
    local root = dir
    for parent in vim.fs.parents(dir) do
      if pom_modules(parent)[root] then root = parent end
    end
    return root
  end

  if has_any(dir, GRADLE_BUILD) then
    -- Stop below the home directory: a stray `~/settings.gradle` must not swallow every project.
    local settings = vim.fs.find(GRADLE_SETTINGS,
      { path = dir, upward = true, type = 'file', stop = vim.uv.os_homedir() })[1]
    return settings and vim.fs.dirname(settings) or dir
  end

  return dir
end

--- Whether a buffer name is a URI (`diffview://`, `fugitive://`, `oil://`) rather than a file path.
---
--- Diffview and fugitive name their revision buffers this way and give them `filetype=java`. Walked
--- up as a path, such a name ends at the relative directory ".", the cwd's build file makes "." the
--- root, and the server fails `initialize` on the workspace folder `file://.`. The scheme needs two
--- characters so a Windows drive letter (`C:\`) is still a path.
--- @param name string
--- @return boolean
function M.is_uri_name(name)
  return name:match('^%a[%w+.-]+:') ~= nil
end

--- Root of the build that the buffer's file belongs to: the nearest project marker, widened by
--- `build_root` from a module to the build that aggregates it.
--- @param bufnr integer
--- @return string|nil
function M.find_root(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == '' or M.is_uri_name(name) then return nil end
  local start = vim.fs.dirname(name)
  local marker = vim.fs.find(M.ROOT_MARKERS, { path = start, upward = true })[1]
  return marker and M.build_root(vim.fs.dirname(marker)) or nil
end

--- Whether `dir` is `path` or contains it.
---
--- A plain `startswith` is wrong here: it makes `/work/app` look like an ancestor of
--- `/work/appstore/Foo.java`. The trailing separator is what rules the sibling out.
--- @param dir string
--- @param path string
--- @return boolean
local function contains(dir, path)
  if dir == path then return true end
  local prefix = dir:gsub('/+$', '') .. '/'
  return path:sub(1, #prefix) == prefix
end

M._contains = contains

--- Root to start the server for, based on build files alone, for use with no buffer open.
---
--- Walks upward from `cwd` only, so `nvim` run in `myproject/src/main/java` starts the server on
--- `myproject` rather than on a source directory. A marker in `cwd` itself is covered by the same
--- walk, since `vim.fs.find` inspects the starting directory first.
---
--- An earlier version also matched every build file one directory *down*, as `*/<name>`. That is
--- left out deliberately. A workspace folder in other editors is something the user chose to open;
--- in Neovim the working directory is incidental, and `cd ~/Code && nvim` -- a parent directory
--- holding a dozen checkouts -- is an everyday action. The downward rule matched the first
--- checkout's `pom.xml` and returned `~/Code` as the root, so the server indexed every project
--- under it as one, and then reported that no build system was found there. The `is_shared_dir`
--- guard in init.lua only catches a handful of such directories by name; upward-only removes the
--- whole class.
---
--- The cost: `nvim` in the parent of a single checkout, or in a monorepo whose build files sit only in
--- subdirectories, does not start the import until a source file is opened. Upward-only does not
--- mean module-only, though: the marker found is widened by `build_root`, so `nvim` inside a module
--- of a multi-module build still starts on the whole build.
--- @param cwd string
--- @return string|nil root_dir
function M.find_build_root(cwd)
  cwd = vim.fs.normalize(cwd)
  local marker = vim.fs.find(M.BUILD_FILE_MARKERS, { path = cwd, upward = true, type = 'file' })[1]
  return marker and M.build_root(vim.fs.dirname(marker)) or nil
end

--- An already-running client of ours whose root contains `path`.
---
--- This is what keeps the eager start and the per-buffer start from becoming two servers. Neovim's
--- own reuse check (`reuse_client_default` in runtime/lua/vim/lsp.lua) compares workspace folder URIs
--- for *string equality*, so a client eagerly started at `cwd` is not reused by a buffer whose
--- `find_root` walked up only as far as `cwd/app` -- `vim.lsp.start` would quietly create a second
--- client and pay for a second full import and index of the same project.
---
--- Attaching to the ancestor is also the right answer on the merits, not just the cheap one: it is
--- what VS Code does, where the workspace folder is the root no matter which module a file sits in,
--- and the running server is already mid-import with that root.
--- @param path string absolute file path
--- @return vim.lsp.Client|nil
function M.find_ancestor_client(path)
  if path == '' then return nil end
  path = vim.fs.normalize(path)

  local best --- @type vim.lsp.Client|nil
  local best_root = ''
  -- `_uninitialized`: plain `get_clients` hides a client until its `initialize` round trip is done,
  -- which for this server is seconds of JVM start. A file opened in that window would miss the
  -- eagerly started client and start a second server on its own module root. `buf_attach_client`
  -- accepts an uninitialized client and sends `didOpen` once it is ready.
  -- A stopping client is still listed until its process exits, which for this server can outlast
  -- the restart's delay; attaching to it would leave the buffer with no server.
  for _, c in ipairs(vim.lsp.get_clients({ name = M.NAME, _uninitialized = true })) do
    local root = not c:is_stopped() and c.config.root_dir and vim.fs.normalize(c.config.root_dir)
    if root and contains(root, path) then
      -- Deepest wins: with a nested pair of roots the tighter one is the better-scoped project.
      if not best or #root > #best_root then
        best, best_root = c, root
      end
    end
  end
  return best
end

--- Client capabilities.
---
--- `window.workDoneProgress` is load-bearing: the server checks this exact flag before creating any
--- server-initiated progress, and otherwise silently discards all import and indexing progress.
--- Neovim does not advertise it by default.
--- @return lsp.ClientCapabilities
---
--- `workspace.workspaceEdit.snippetEditSupport` is the other one. The server checks it before
--- converting a live template (`ModStartTemplate`) and, without it, drops every fix whose template
--- is mandatory. snippet_edit.lua is what honours the promise.
---
--- `experimental.licensingUi` says this client shows the license itself. The server then pushes
--- `jetbrains/licensing/state` after every change (licensing.lua keeps it) and stops sending its own
--- `window/showMessage` warnings on grace, parking and license-server ticket loss. The sign-in flow
--- also needs `window.showDocument`, which Neovim's defaults already advertise: the server opens the
--- JetBrains Account page through it, and signin.lua answers it.
---
--- `experimental.actionChooser`, `copyToClipboard`, `runEditorCommand` and `conflictView` announce
--- the `intellij/` extensions that extensions.lua implements, the way the VS Code client announces
--- them. Servers from 271.3588.0 on read these and ignore the `intellijExtensions` init option:
--- without them a fix that asks to pick a variant or copies to the clipboard is still offered, and
--- answers "This fix is not supported" when it runs. `editOptions` stays off: it is a form with
--- input fields, and this client has no handler for it.
function M.capabilities()
  local caps = vim.lsp.protocol.make_client_capabilities()
  caps.window = caps.window or {}
  caps.window.workDoneProgress = true
  caps.workspace = caps.workspace or {}
  caps.workspace.workspaceEdit = caps.workspace.workspaceEdit or {}
  caps.workspace.workspaceEdit.snippetEditSupport = true
  caps.experimental = caps.experimental or {}
  caps.experimental.licensingUi = true
  caps.experimental.actionChooser = true
  caps.experimental.copyToClipboard = true
  caps.experimental.runEditorCommand = true
  caps.experimental.conflictView = true
  return caps
end

--- Whether the server pushes diagnostics to a client that sent these capabilities.
---
--- The server pushes `textDocument/publishDiagnostics` to a client that does not take
--- `workspace/diagnostic/refresh`, because it has no other way to bring that client's diagnostics
--- up to date after an index update. It still advertises `diagnosticProvider` to that client, and
--- Neovim pulls from every server that does. So on Neovim 0.11, which has no refresh handler, every
--- diagnostic came twice: once in the push namespace (`vim.lsp.intellij.1`) and once in the pull
--- namespace (`vim.lsp.intellij.1.nil`). 0.12 takes the refresh, and the server only answers pulls.
---
--- The same test the server makes in `AnalyzerLspServer.kt`, on what was sent rather than on the
--- Neovim version.
--- @param caps lsp.ClientCapabilities
--- @return boolean
function M.server_pushes_diagnostics(caps)
  return vim.tbl_get(caps, 'workspace', 'diagnostics', 'refreshSupport') ~= true
    and vim.tbl_get(caps, 'textDocument', 'publishDiagnostics') ~= nil
end

--- Inlay hint options, answered over `workspace/configuration`.
---
--- This table is what makes inlay hints appear at all, and its absence is not a soft failure.
--- Before producing a single hint the server asks the client for its own configuration section
--- and enables only the options whose value came back boolean `true`. Neovim answers
--- `workspace/configuration` out of `client.settings`, which is empty by default, so the server
--- sees an empty option set.
---
--- The two languages then diverge, which is why this looked flaky rather than simply off: the
--- Java provider gates *every* one of its four hint kinds on that configuration and so emits
--- nothing at all when it is empty, while the Kotlin provider adds four of its six hint kinds
--- unconditionally and only gates parameter and call-chain hints.
---
--- Nesting depth is load-bearing. Neovim resolves a requested section by splitting it on `.` and
--- walking the table (`jetbrains` -> `java`), while the server flattens whatever it finds below
--- that point by re-joining the path with `.`. So the section must be nested and the option ids
--- below it must stay flat, exactly as written here; hoisting them to `['jetbrains.java.hints...']`
--- resolves to nothing.
local INLAY_HINT_SETTINGS = {
  jetbrains = {
    java = {
      ['hints.collapse complex types'] = true,
      ['hints.settings.method parameter'] = true,
      ['hints.types.local variable'] = true,
      ['settings.types.lambda parameter'] = true,
      ['hints.types.call chain'] = true,
    },
    kotlin = {
      ['hints.settings.types.property'] = true,
      ['hints.settings.types.variable'] = true,
      ['hints.type.function.return'] = true,
      ['hints.type.function.parameter'] = true,
      ['hints.settings.lambda.return'] = true,
      ['hints.lambda.receivers.parameters'] = true,
      ['hints.settings.value.ranges'] = true,
      ['hints.value.kotlin.time'] = true,
      ['hints.parameters'] = true,
      ['hints.parameters.compiled'] = true,
      -- Off: call-chain hints are noisy in a builder-heavy file.
      ['hints.call.chains'] = false,
      ['hints.parameters.excluded'] = false,
    },
  },
}

--- Workspace settings served over `workspace/configuration`.
---
--- `inlay_hint_settings` is merged over the defaults rather than replacing them, so turning a single
--- hint off does not silently drop the rest of the table.
--- @param cfg table
--- @return table
function M.settings(cfg)
  local overrides = (cfg or {}).inlay_hint_settings
  if not overrides then return vim.deepcopy(INLAY_HINT_SETTINGS) end
  return vim.tbl_deep_extend('force', vim.deepcopy(INLAY_HINT_SETTINGS), overrides)
end

--- Initialization options.
---
--- Every initialization option has a server-side default and unknown keys are ignored, so
--- this stays minimal. `buildTools` maps a workspace folder to an importer id: nil/"*" auto-detects,
--- "" skips import, and a concrete id ("maven", "gradle", "bazel", "jps") forces one.
---
--- `intellijExtensions` opts into the `intellij/`-prefixed protocol extensions. It is not merely
--- cosmetic: without it the server maps `ModCopyToClipboard` and `ModChooseAction` to null, and
--- the server propagates that null upwards, so the *entire* quick fix containing one is
--- dropped rather than degraded. Some `gra` actions therefore did nothing at all. Only set it
--- because extensions.lua implements both notifications.
---
--- `runMainCodeLens` asks the server to emit the Run/Debug code lenses above every main method. It
--- stays gated rather than always-on for the reason it was originally left unset: the lens command
--- `intellij_debugger.runMain` is *client-side*, and a lens that renders and then fails on click is
--- worse than no lens. Two things must hold before asking for them -- `run.lua` must have registered
--- the `vim.lsp.commands` handler, and nvim-dap must actually be installed, since it owns the DAP
--- session the handler starts. `run.has_dap()` is the second half of that check.
--- `runTestCodeLens` does the same for the Run Test / Debug Test lenses above every test class and
--- method, whose `intellij.jvm.runTest` command `test.lua` handles; gated the same way, and on `test`.
--- `lazyIntentions` asks the server to *list* fixes without performing them; the fix runs when
--- chosen, through the `applyModCommand` executeCommand that Neovim already dispatches from a code
--- action's `command`. Without it the server performs every candidate fix while answering
--- `textDocument/codeAction`, which is what makes `gra` slow on a line with many diagnostics.
--- Tied to `intellijExtensions`: a lazy client without the extensions gets no `ModChooseAction`
--- fallback, so a fix with variants would fail on pick instead of asking. Unknown to the current
--- bundle, which ignores it; the server at main honours it.
---
--- Note the `vim.NIL`: assigning a Lua nil would drop the key entirely and serialize `buildTools`
--- as `{}`. The server treats an absent key and an explicit null the same way (both auto-detect),
--- but sending the folder explicitly keeps the request self-describing.
--- @param root_dir string
--- @param cfg table user configuration
--- @return table
function M.init_options(root_dir, cfg)
  return {
    buildTools = { [vim.uri_from_fname(root_dir)] = cfg.build_tool or vim.NIL },
    defaultSdk = cfg.default_sdk,
    projects = cfg.projects or {},
    disableRocksDBWriteAheadLog = cfg.disable_rocksdb_wal or false,
    intellijExtensions = cfg.intellij_extensions ~= false,
    lazyIntentions = cfg.intellij_extensions ~= false,
    runMainCodeLens = cfg.run ~= false and require('intellij-lsp.run').has_dap(),
    runTestCodeLens = cfg.run ~= false and cfg.test ~= false and require('intellij-lsp.run').has_dap(),
  }
end

--- Buffers whose lenses `setup_codelens` asks for itself, on 0.11. 0.12's provider keeps its own.
--- @type table<integer, true>
local lens_buffers = {}

--- Code lenses for the buffer, i.e. the ▶ Run / 🐞 Debug lines above every main method.
---
--- Same trap as inlay hints (see `setup_folding`'s neighbour below and the `inlay_hint.enable` call in
--- `on_attach`): Neovim implements `textDocument/codeLens` but does not request it until something
--- enables it, so the feature silently does nothing by default.
---
--- `enable` is a persistent per-buffer setting, not a one-shot fetch: the provider behind it owns the
--- autocmds that re-request on change, debounced by 200ms
--- (`runtime/lua/vim/lsp/codelens.lua`, `Provider:automatic_request`). So this deliberately does *not*
--- drive refreshes itself -- a hand-rolled `BufEnter`/`TextChanged` autocmd would only race that
--- debouncer and duplicate the round-trips. The older `vim.lsp.codelens.refresh({bufnr})` was exactly
--- such a one-shot, and is deprecated for removal in Neovim 0.13. Neither asks again when the first
--- import ends, which changes the lenses but not the buffer; `refresh_codelens` below does.
---
--- `enable` arrived with that reimplementation in 0.12, and this plugin supports 0.11+, so the older
--- one-shot is the fallback there rather than a hard error on a missing field. On 0.11 it needs the
--- autocmd the provider now owns, hence the two branches: same feature, whichever API exists.
---
--- pcall: both entry points validate the buffer, which can already be detached by the time a scheduled
--- attach runs (a server restart does this).
--- @param bufnr integer
function M.setup_codelens(bufnr)
  if vim.lsp.codelens.enable then
    pcall(vim.lsp.codelens.enable, true, { bufnr = bufnr })
    return
  end

  lens_buffers[bufnr] = true
  local group = vim.api.nvim_create_augroup('IntellijLspCodeLens' .. bufnr, { clear = true })
  vim.api.nvim_create_autocmd({ 'BufEnter', 'InsertLeave', 'TextChanged' }, {
    group = group,
    buffer = bufnr,
    desc = 'IntelliJ: refresh code lenses',
    callback = function()
      pcall(vim.lsp.codelens.refresh, { bufnr = bufnr })
    end,
  })
  -- The buffer that was already open when the server attached never sees BufEnter.
  pcall(vim.lsp.codelens.refresh, { bufnr = bufnr })
end

--- Asks again for the lenses in every buffer that shows this client's, as a `workspace/codeLens/refresh`
--- from the server would. Runs on `intellij/ready-for-test`, which the server sends once per session,
--- when the first import is done and the index flushed.
---
--- A file opened during a project's first import got no Run Test / Debug Test lenses until it was
--- entered again (NVIMLSP-22). Its lenses are asked for at attach, and the server answers from the
--- project as it stands: before the import has put JUnit on the classpath no method is a test, and
--- the reply is empty. Nothing asked again once the import was done. On 0.11 the autocmd above asks
--- on BufEnter and after an edit, and 0.12's provider asks after an edit only. 271.2085.0 sends no
--- refresh. The server at main sends one after each index update, but only to a client that
--- advertises `workspace.codeLens.refreshSupport`, as 0.12 does and 0.11 does not.
---
--- On 0.12 this is Neovim's own handler for that refresh, which asks again where the provider holds
--- this client, so a buffer with lenses off stays off. 0.11 has none, and asks again in the buffers
--- `setup_codelens` set up.
--- @param client_id integer
function M.refresh_codelens(client_id)
  local handler = vim.lsp.codelens.enable and vim.lsp.handlers['workspace/codeLens/refresh']
  if handler then
    pcall(handler, nil, nil, { method = 'workspace/codeLens/refresh', client_id = client_id })
    return
  end
  local client = vim.lsp.get_client_by_id(client_id)
  for bufnr in pairs(client and client.attached_buffers or {}) do
    if lens_buffers[bufnr] then pcall(vim.lsp.codelens.refresh, { bufnr = bufnr }) end
  end
end

progress.on_ready(function(client_id) M.refresh_codelens(client_id) end)

--- The lens requests `request_lenses` sent that have no answer yet, by client and request id.
--- @type table<vim.lsp.Client, table<integer, true>>
local own_lens_requests = setmetatable({}, { __mode = 'k' })

--- Asks `client` for the lenses in `bufnr` for a command that acts on them, as `<leader>rr` and
--- `<leader>rt` do, in a request Neovim 0.13 does not cancel.
---
--- Before 0.13's provider asks for a buffer's lenses, it cancels every pending `textDocument/codeLens`
--- request of the client in that buffer, not only its own (`Provider:cancel_requests` in
--- `runtime/lua/vim/lsp/codelens.lua`, since neovim/neovim#42589). It asks when a file is opened or
--- changed, and on a `workspace/codeLens/refresh`. The server answers a cancelled request with
--- RequestCancelled, and Neovim drops that answer without calling the handler. `<leader>rt` straight
--- after `:edit!` did nothing at all, nor did either key pressed while the lenses were being asked
--- for again. 0.11 and 0.12 cancel no lens request.
---
--- `keep_own_lens_requests` turns down a cancel of a request sent here, which the server then
--- answers. The provider still cancels its own stale ones. `<leader>rl` runs a lens through
--- `vim.lsp.codelens.run()`, which asks in a request of Neovim's own, and is not covered.
---
--- `params` are the caller's, so the lenses are for the document its other answers are for: a
--- buffer renamed while `<leader>rr` waited for the symbols would otherwise get another file's.
--- @param client vim.lsp.Client
--- @param bufnr integer
--- @param handler lsp.Handler
--- @param params? lsp.CodeLensParams defaults to the buffer's document
--- @return boolean sent false when the client has stopped, and `handler` is not called
--- @return integer? id
function M.request_lenses(client, bufnr, handler, params)
  local own = own_lens_requests[client] or {}
  own_lens_requests[client] = own
  params = params or { textDocument = vim.lsp.util.make_text_document_params(bufnr) }
  local sent, id, answered
  sent, id = client:request('textDocument/codeLens', params, function(...)
    answered = true
    if id then own[id] = nil end
    return handler(...)
  end, bufnr)
  -- An in-process server can answer before `request` returns.
  if sent and id and not answered then own[id] = true end
  return sent, id
end

--- Wraps `cancel_request` on one client instance so that it leaves the requests `request_lenses`
--- sent to their answer. Same technique as `install_response_fixes`.
--- @param client vim.lsp.Client
function M.keep_own_lens_requests(client)
  local orig_cancel = client.cancel_request
  client.cancel_request = function(self, id, ...)
    if (own_lens_requests[self] or {})[id] then return false end
    return orig_cancel(self, id, ...)
  end
end

--- Folds driven by the server's `textDocument/foldingRange`.
---
--- `vim.lsp.foldexpr` ships with Neovim but nothing installs it; 'foldexpr' has to be set per window.
--- `foldtext` is worth setting alongside it because the server fills `collapsedText` from IntelliJ's
--- own fold placeholder, which is what makes a collapsed import block or method body read the way it
--- does in the IDE instead of showing a line count.
---
--- The fold level is the part that bites: with folds enabled and no start level every file opens
--- fully collapsed, which reads as a broken plugin rather than a feature. Both halves below are
--- needed, and neither substitutes for the other:
---
--- * 'foldlevelstart' is global and seeds 'foldlevel' only at the moment a window *starts* editing a
---   buffer. This function runs from `on_attach`, by which point that moment has already passed, so
---   it does nothing for the window in hand -- it is what keeps *subsequent* files unfolded. Its
---   default is -1 ("not set"), so it is raised only when the user has not chosen a value.
--- * 'foldlevel' is window-local and is what actually unfolds the buffer being attached to. Without
---   it the first file opened in a session comes up fully collapsed while later ones do not, which
---   presents as the plugin folding at random.
---
--- Neovim advertises `lineFoldingOnly`, so the server's character offsets are discarded and folds
--- are always whole lines.
--- @param cfg table
function M.setup_folding(cfg)
  if cfg.folding == false then return end

  local win = vim.api.nvim_get_current_win()
  vim.wo[win][0].foldmethod = 'expr'
  vim.wo[win][0].foldexpr = 'v:lua.vim.lsp.foldexpr()'
  vim.wo[win][0].foldtext = 'v:lua.vim.lsp.foldtext()'
  vim.wo[win][0].foldlevel = 99

  -- -1 is Neovim's default, i.e. "not set by the user".
  if vim.o.foldlevelstart == -1 then vim.o.foldlevelstart = 99 end
end

--- Makes multi-line snippet completions land at the indentation the server computed.
---
--- The Java provider marks every item `insertTextMode = asIs`: a postfix `.for` arrives as
--- `for (Pet ${1:pet} : owner.getPets()) {\n\t\t\t${0}\n\t\t\}`, already indented for the line it
--- replaces. Neovim ignores the mode, and `vim.snippet.expand` prepends the current line's
--- indentation to every line after the first, so the body and closing brace end up indented twice.
--- Taking that indentation off each continuation line here lets `vim.snippet` put it back exactly
--- once. A line that does not start with it is left as it is.
--- @param result lsp.CompletionList|lsp.CompletionItem[]|nil
--- @param bufnr integer
function M.rebase_as_is_indent(result, bufnr)
  if type(result) ~= 'table' or not vim.api.nvim_buf_is_valid(bufnr) then return end
  local items = result.items or result
  local default_mode = vim.tbl_get(result, 'itemDefaults', 'insertTextMode')
  for _, item in ipairs(items) do
    local edit = item.textEdit
    local mode = item.insertTextMode or default_mode
    if mode == 1 and item.insertTextFormat == 2 and edit and edit.newText:find('\n', 1, true) then
      local row = (edit.range or edit.replace).start.line
      local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
      local indent = line:match('^%s*')
      if indent ~= '' then
        edit.newText = edit.newText:gsub('\n' .. vim.pesc(indent), '\n')
      end
    end
  end
end

--- Turns every insert/replace edit in a completion result into a plain edit over its insert range.
---
--- The server sends each Kotlin item as an `InsertReplaceEdit` with an empty `newText` at the
--- cursor, and leaves the real insertion to its `jetbrains.kotlin.completion.apply` command. It does
--- so even to Neovim 0.11, which does not advertise `insertReplaceSupport` and reads only
--- `textEdit.range` to place the menu. Finding no range, 0.11 started the completion at the
--- beginning of the typed word, so accepting the empty word deleted that word. The command then
--- replaced the prefix length it remembered, ending at the cursor, which by then covered the
--- previous line's newline and the indent: `greet` and Enter gave `println(message)greeter`
--- (NVIMLSP-12).
---
--- The insert range is the one LSP gives a client without replace support, and the only one 0.12
--- reads, so nothing changes on 0.12.
--- @param result lsp.CompletionList|lsp.CompletionItem[]|nil
function M.use_insert_ranges(result)
  if type(result) ~= 'table' then return end
  local items = result.items or result
  if type(items) ~= 'table' then return end
  for _, item in ipairs(items) do
    local edit = type(item) == 'table' and item.textEdit
    if type(edit) == 'table' and edit.insert and not edit.range then
      edit.range, edit.insert, edit.replace = edit.insert, nil, nil
    end
  end
end

--- Whether Neovim's completion keeps a client's previous items when a new reply from it lands.
---
--- 0.11 builds the new menu from every item already in it, then appends the reply's items. Nothing
--- is replaced or filtered. This server marks short-prefix results incomplete, so typing after
--- `java.` asks again on every key. On 0.11 the items for `java.` stayed in front of those for
--- `java.u`, `java.time` among them, and with `noinsert` the first was selected, so Enter inserted
--- an import nobody typed. Each reply also added a duplicate of the matching items. 0.12 drops the
--- previous items of each client that answered. Exported so test/units.lua can run either path.
M._merges_stale_items = vim.fn.has('nvim-0.12') == 0

--- Takes this client's items out of the open completion menu, just before Neovim 0.11 merges its
--- new reply into it, so the reply replaces them as it does on 0.12 (`_merges_stale_items`).
---
--- Only for a reply with items. A cancelled request is answered too, and Neovim adds nothing for
--- it, so dropping the items then would close the menu until the next reply.
---
--- And only for a reply asked for from the current buffer, on the cursor's line. 0.11 throws away a
--- reply whose line the cursor has left, and dropping the items for one emptied a menu that nothing
--- then filled: a late reply for one buffer cleared the menu open in another served by the same
--- client.
--- @param result lsp.CompletionList|lsp.CompletionItem[]|nil
--- @param client_id integer
--- @param ctx lsp.HandlerContext|nil
function M.drop_stale_menu_items(result, client_id, ctx)
  if not M._merges_stale_items or type(result) ~= 'table' then return end
  local items = result.items or result
  if type(items) ~= 'table' or #items == 0 then return end
  if vim.fn.pumvisible() == 0 or vim.api.nvim_get_mode().mode:sub(1, 1) ~= 'i' then return end
  if not ctx or ctx.bufnr ~= vim.api.nvim_get_current_buf() then return end
  if vim.tbl_get(ctx, 'params', 'position', 'line') ~= vim.api.nvim_win_get_cursor(0)[1] - 1 then return end
  local menu = vim.fn.complete_info({ 'items' }).items or {}
  local keep = vim.tbl_filter(function(item)
    return vim.tbl_get(item, 'user_data', 'nvim', 'lsp', 'client_id') ~= client_id
  end, menu)
  -- The column does not matter: Neovim calls `complete()` with its own one straight after.
  if #keep < #menu then vim.fn.complete(vim.fn.col('.'), keep) end
end

--- Marks a completion list incomplete, so that Neovim asks again on each key typed while the menu
--- is open, and the menu holds the server's answer for what is typed.
---
--- The server calls a list complete once it holds every match, and Neovim then filters it as you
--- type without asking again. It also orders the matches by its own fuzzy score, which sees only
--- the text, and with `noinsert` Enter takes the first (NVIMLSP-16). The menu for `StringBu` was
--- the reply for `StringB`: 0.11 re-sorted it on the `u`, with a scorer that favours a match at a
--- camel-case hump, and put `FastStringBuffer` above `StringBuffer`. 0.12 sorts a complete reply by
--- the score as it lands: after `prefix.tr` the `try` postfix template, which the server ranks
--- last, came first, and Enter wrapped the statement in a try block. Asked for `StringBu` and
--- `prefix.tr`, the server puts `StringBuffer` and a method first.
---
--- `nosort` in 'completeopt' would keep the server's order, but of the reply for the shorter text:
--- after `names.f` the server ranks `forEach` above the `for` template, which it puts first once
--- `for` is typed. 0.12 leaves an incomplete reply in the server's order.
---
--- Each key typed with the menu open now costs a request, as it already did while the server cut
--- the list at 25 items. A key that ends the word costs none (`answer_completion_off_word`).
--- @param result lsp.CompletionList|lsp.CompletionItem[]|nil
function M.ask_again_while_typing(result)
  if type(result) == 'table' and type(result.items) == 'table' then result.isIncomplete = true end
end

--- The menu columns of a completion item: the ones Neovim 0.12 shows, on 0.11 too, and no Unknown.
---
--- The server tells overloads apart only in `labelDetails`. Kotlin's `LocalDate.no` gives three
--- `now` items whose `detail` is `()`, `(clock: Clock!)` and `(zone: ZoneId!)`, and whose
--- `description` is `LocalDate!`. 0.12 appends `detail` to the label and shows `description` beside
--- it, as VS Code does. 0.11 shows the label alone and `item.detail`, which the server does not send,
--- so the three rows read `now` and nothing else (NVIMLSP-20).
---
--- Both versions show Unknown for an item without a kind. The Kotlin provider sends none for anything
--- Java declares, every JDK method, field and class, nor for keywords and live templates. The Java
--- provider sends none for live and postfix templates (`sout`, `.for`) or other items that stand for
--- no declaration. Nothing else in the item says which it is: a Kotlin template, like a Java field,
--- carries a `description` and nothing more. So the kind column stays empty, and the parameter list,
--- the type, or the template's description tells what the item is.
---
--- Only the columns: what is inserted and filtered stays Neovim's. A kind Neovim knows stays its own,
--- so 0.12 still draws a Color item's swatch.
--- @param item lsp.CompletionItem
--- @return table
function M.menu_columns(item)
  local details = type(item.labelDetails) == 'table' and item.labelDetails or {}
  local columns = { abbr = item.label .. (details.detail or ''), menu = details.description or item.detail or '' }
  if not vim.lsp.protocol.CompletionItemKind[item.kind] then columns.kind = '' end
  return columns
end

--- Whether completion asked for after `before`, a line up to the cursor, has something to complete:
--- `before` ends in a word, by the `\k` test Neovim uses to find the word it filters the menu by, or
--- in one of the server's trigger characters. After a space, `=` or `(` the server answers with
--- every name in scope, which nobody typed anything to ask for.
--- @param client vim.lsp.Client
--- @param before string
--- @return boolean
local function completes_after(client, before)
  if vim.fn.match(before, [[\k$]]) >= 0 then return true end
  local triggers = vim.tbl_get(client.server_capabilities or {}, 'completionProvider', 'triggerCharacters')
  for _, char in ipairs(triggers or {}) do
    if char ~= '' and vim.endswith(before, char) then return true end
  end
  return false
end

--- The current line up to the cursor.
--- @return string
local function before_cursor()
  return vim.api.nvim_get_current_line():sub(1, vim.api.nvim_win_get_cursor(0)[2])
end

--- Empties a completion reply that lands once the word it was asked for is over (NVIMLSP-40): the
--- buffer has changed since the request, and either the cursor now ends no word, or more than word
--- characters were typed after the request's position.
---
--- A one-letter prefix can take the server a second or two. `val d` asked, `ate = ` was typed
--- meanwhile, and the reply opened a menu of everything in scope (`DEFAULT_BUFFER_SIZE`, `Char`,
--- `main`) after `val date = `. 0.11 filters a reply by the text as it was asked for, 0.12 and 0.13
--- by the word at the cursor as the reply lands, which after a space is none. Backspacing over the
--- word, or replacing its last letter with a space, left the cursor no further on, and did the same.
---
--- More letters typed after the request still get the reply, which Neovim filters, as
--- `setup_word_triggers` relies on. So does a reply to a request for any position, by hand or from
--- another plugin, when nothing was typed since: the document version the request was made at is
--- still the buffer's.
---
--- The emptied list is complete, so that 0.13 does not ask again on each following key.
--- @param result lsp.CompletionList|lsp.CompletionItem[]|nil
--- @param client_id integer
--- @param ctx lsp.HandlerContext|nil
--- @return boolean? emptied
function M.drop_reply_past_word(result, client_id, ctx)
  if type(result) ~= 'table' or type(result.items or result) ~= 'table' then return end
  local position = vim.tbl_get(ctx or {}, 'params', 'position')
  if not position or ctx.bufnr ~= vim.api.nvim_get_current_buf() then return end
  if ctx.version ~= nil and ctx.version == vim.lsp.util.buf_versions[ctx.bufnr] then return end
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  if row - 1 ~= position.line then return end
  local client = vim.lsp.get_client_by_id(client_id)
  if not client then return end
  if completes_after(client, before_cursor()) then
    local from = require('intellij-lsp.position').byte_col(ctx.bufnr, position, client.offset_encoding or 'utf-16')
    if col <= from then return end
    local typed = vim.api.nvim_get_current_line():sub(from + 1, col)
    if vim.fn.match(typed, [[^\k*$]]) == 0 then return end
  end
  if result.items then
    result.items, result.isIncomplete = {}, false
  else
    for i = #result, 1, -1 do result[i] = nil end
  end
  return true
end

--- Where each buffer's latest completion reply was asked for, and which client gave it: what
--- `menu_behind` holds the cursor against.
--- @type table<integer, { client_id: integer, position: lsp.Position }>
local answered = {}

--- Every fix a completion result needs, in order: `rebase_as_is_indent` reads `range`, and an
--- emptied reply needs none of them.
--- @param result lsp.CompletionList|lsp.CompletionItem[]|nil
--- @param bufnr integer
--- @param client_id integer
--- @param ctx lsp.HandlerContext|nil
function M.fix_completion(result, bufnr, client_id, ctx)
  if client_id and M.drop_reply_past_word(result, client_id, ctx) then return end
  M.use_insert_ranges(result)
  M.rebase_as_is_indent(result, bufnr)
  M.ask_again_while_typing(result)
  if client_id then M.drop_stale_menu_items(result, client_id, ctx) end
  local position = type(result) == 'table' and vim.tbl_get(ctx or {}, 'params', 'position')
  if client_id and position and ctx.bufnr then
    answered[ctx.bufnr] = { client_id = client_id, position = position }
  end
end

--- Whether a completion request from this buffer to this client is still unanswered.
--- @param client vim.lsp.Client
--- @param bufnr integer
--- @return boolean
local function completion_in_flight(client, bufnr)
  for _, r in pairs(client.requests) do
    if r.type == 'pending' and r.method == 'textDocument/completion' and r.bufnr == bufnr then
      return true
    end
  end
  return false
end

--- The client whose reply the completion menu shows, when that reply was asked for somewhere the
--- cursor has since left: what was typed after it has only filtered the menu, and Neovim has ranked
--- what is left by its own score. Nil when the menu holds the reply for the cursor, or none of the
--- last answering client's items.
--- @param bufnr integer
--- @return vim.lsp.Client?
local function menu_behind(bufnr)
  local last = answered[bufnr]
  local client = last and vim.lsp.get_client_by_id(last.client_id)
  if not client then return nil end
  local here = vim.lsp.util.make_position_params(0, client.offset_encoding).position
  if here.line == last.position.line and here.character == last.position.character then return nil end
  for _, item in ipairs(vim.fn.complete_info({ 'items' }).items or {}) do
    if vim.tbl_get(item, 'user_data', 'nvim', 'lsp', 'client_id') == client.id then return client end
  end
  return nil
end

--- The longest Enter waits for the completion menu to catch up with the text.
M._enter_wait_ms = 500

--- Waits, at most `_enter_wait_ms`, until the completion menu holds the server's reply for the text
--- as typed, or closes.
---
--- Each key typed with the menu open asks again (`ask_again_while_typing`), but the menu shows the
--- old reply until the new one lands, filtered and in Neovim's order. That takes a round trip, and
--- Enter pressed straight after the last letter came first: `StringBu` and Enter on 0.11 inserted
--- `FastStringBuffer`, the top of the reply for `StringB`. Neovim also asks only after a delay,
--- which Enter can beat with nothing in flight yet, so this asks itself then. `get` cancels that
--- delay, and nothing is in flight to cancel.
--- @param bufnr integer
function M.wait_for_menu(bufnr)
  local deadline = vim.uv.hrtime() + M._enter_wait_ms * 1e6
  local asked = false
  while vim.fn.pumvisible() ~= 0 do
    local client = menu_behind(bufnr)
    local left = math.floor((deadline - vim.uv.hrtime()) / 1e6)
    if not client or left <= 0 then return end
    if not completion_in_flight(client, bufnr) then
      -- Asked and answered, and still behind: nothing else is coming.
      if asked then return end
      asked = true
      vim.lsp.completion.get()
    end
    vim.wait(left, function()
      return vim.fn.pumvisible() == 0 or not menu_behind(bufnr) or not completion_in_flight(client, bufnr)
    end, 5)
  end
end

--- Strips VS Code's codicon markup (`$(play) Run`) from every lens title in a codeLens result.
--- @param result lsp.CodeLens[]|lsp.CodeLens|nil
function M.strip_lens_codicons(result)
  if type(result) ~= 'table' then return end
  local lenses = result.range and { result } or result
  for _, lens in ipairs(lenses) do
    if lens.command and lens.command.title then
      lens.command.title = require('intellij-lsp.run')._strip_codicons(lens.command.title)
    end
  end
end

--- Decodes the HTML entities in a hover's markdown, which Neovim would show raw: the Java provider
--- writes `x &ndash; The String to be printed.` for every parameter (NVIMLSP-17).
--- @param result lsp.Hover|nil
function M.decode_hover_entities(result)
  local contents = type(result) == 'table' and result.contents
  if type(contents) == 'table' and contents.kind == 'markdown' and type(contents.value) == 'string' then
    contents.value = require('intellij-lsp.entities').decode_markdown(contents.value)
  end
end

--- Lays a hover's markdown out for Neovim's float: entities decoded, links Neovim cannot open shown
--- as their text, and paragraphs joined and wrapped at word boundaries, which kept Javadoc sentences
--- from breaking at every link (NVIMLSP-27).
---
--- The float is sized from the window it opens over, at most that window's width. Two columns are
--- left for a border, which may come from the hover's own options, where this cannot see it.
--- @param result lsp.Hover|nil
function M.fix_hover(result)
  M.decode_hover_entities(result)
  local contents = type(result) == 'table' and result.contents
  if type(contents) == 'table' and contents.kind == 'markdown' and type(contents.value) == 'string' then
    local width = math.max(20, vim.api.nvim_win_get_width(0) - 2)
    contents.value = require('intellij-lsp.markdown').reflow(contents.value, width)
  end
end

--- Drops repeated `fromRanges` from a call hierarchy result.
---
--- For a method that overrides a chain of library methods (`OwnerRepository.findById` over Spring
--- Data's `CrudRepository.findById` and its relatives), the server reports the same call site once
--- per method in the chain, and Neovim lists one quickfix row per range.
--- @param result lsp.CallHierarchyIncomingCall[]|lsp.CallHierarchyOutgoingCall[]|nil
function M.dedupe_call_ranges(result)
  if type(result) ~= 'table' then return end
  for _, call in ipairs(result) do
    local seen, unique = {}, {}
    for _, r in ipairs(call.fromRanges or {}) do
      local key = table.concat({ r.start.line, r.start.character, r['end'].line, r['end'].character }, ':')
      if not seen[key] then
        seen[key] = true
        unique[#unique + 1] = r
      end
    end
    call.fromRanges = unique
  end
end

--- Clamps semantic token lengths that run past the end of their line.
---
--- For a multi-line type reference (such as a generic with a type-use annotation across lines,
--- `JsonNullable<\n  @Pattern(...) String\n>`), the server splits the highlight into one token per
--- line and uses `0x1fffffff` (536,870,911) as the end column on each intermediate line, yielding
--- `length = 0x1fffffff - start_char`. Neovim's `vim.lsp.semantic_tokens` interprets any length
--- past the line's end as a multi-line token and loops `while new_end_char > 0` past EOF without
--- yielding — hundreds of millions of iterations per token, freezing the editor at 100% CPU.
---
--- Clamping each overflowing token to the remainder of its line preserves the server's per-line
--- highlighting while keeping Neovim out of the past-EOF loop.
--- @param result lsp.SemanticTokens|nil
--- @param bufnr integer|nil
--- @param client_id integer|nil
function M.clamp_semantic_tokens(result, bufnr, client_id)
  if type(result) ~= 'table' or type(result.data) ~= 'table' then return end
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  local client = client_id and vim.lsp.get_client_by_id(client_id) or nil
  local encoding = (client and client.offset_encoding) or 'utf-16'
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local data = result.data
  local line, start_char = 0, 0
  for i = 1, #data, 5 do
    local delta_line = data[i]
    local delta_start = data[i + 1]
    local len = data[i + 2]
    if not (delta_line and delta_start and len) then break end
    line = line + delta_line
    start_char = delta_line == 0 and (start_char + delta_start) or delta_start
    local buf_line = lines[line + 1] or ''
    if start_char + len > #buf_line then
      local line_len = vim.str_utfindex(buf_line, encoding)
      if start_char + len > line_len then
        data[i + 2] = math.max(0, line_len - start_char)
      end
    end
  end
end

--- Responses rewritten before Neovim sees them, by method.
local RESPONSE_FIXES = {
  ['textDocument/completion'] = M.fix_completion,
  ['textDocument/codeLens'] = M.strip_lens_codicons,
  ['codeLens/resolve'] = M.strip_lens_codicons,
  ['textDocument/hover'] = M.fix_hover,
  ['callHierarchy/incomingCalls'] = M.dedupe_call_ranges,
  ['callHierarchy/outgoingCalls'] = M.dedupe_call_ranges,
  ['textDocument/semanticTokens/full'] = M.clamp_semantic_tokens,
  ['textDocument/semanticTokens/range'] = M.clamp_semantic_tokens,
}

--- Wraps `request` on one client instance so the responses in `RESPONSE_FIXES` are rewritten before
--- their caller sees them. A handler-table entry is not enough: `vim.lsp.completion`, and on 0.12
--- `vim.lsp.codelens`, pass callbacks of their own, which `Client:request` calls instead. Same
--- technique as `versions.install`, which this stacks on top of.
--- @param client vim.lsp.Client
function M.install_response_fixes(client)
  local orig_request = client.request
  client.request = function(self, method, params, handler, bufnr, ...)
    local fix = RESPONSE_FIXES[method]
    -- A nil handler is resolved the way `Client:request` would, so behaviour is unchanged.
    local h = fix and (handler or (self.handlers and self.handlers[method]) or vim.lsp.handlers[method])
    if not h then
      return orig_request(self, method, params, handler, bufnr, ...)
    end
    return orig_request(self, method, params, function(err, result, ctx, ...)
      fix(result, ctx and ctx.bufnr or bufnr or 0, self.id, ctx)
      return h(err, result, ctx, ...)
    end, bufnr, ...)
  end
end

--- Answers, with no result, a completion request that this client could not send because it has
--- stopped.
---
--- Neovim's completion keeps, per buffer, the clients it was enabled for, asks each one, and opens
--- the menu once every one has answered. 0.11 never drops a client that detaches, so after
--- `:IntellijLspRestart` it asked the stopped client as well as the new one. A stopped client sends
--- nothing and so answers nothing, and no menu opened in a buffer that was open before the restart,
--- though the new server's reply was in (NVIMLSP-19). `<C-x><C-o>` asks only the attached clients.
---
--- 0.12 drops a client from that list when it detaches. Doing that from here would make 0.11 fail
--- with "invalid client ID" the next time the file is reloaded from disk, as 0.12.6 does: the reload
--- hook enables the buffer's first client again, and that one is gone.
--- @param client vim.lsp.Client
function M.answer_completion_when_stopped(client)
  local orig_request = client.request
  client.request = function(self, method, params, handler, bufnr, ...)
    local sent, id = orig_request(self, method, params, handler, bufnr, ...)
    if not sent and method == 'textDocument/completion' and handler then
      handler(nil, nil, { method = method, client_id = self.id, bufnr = bufnr, params = params })
    end
    return sent, id
  end
end

--- Answers, with an empty and complete list and without asking the server, Neovim's own request to
--- refresh an incomplete list when the cursor ends no word (NVIMLSP-40).
---
--- `ask_again_while_typing` marks every list incomplete, and Neovim 0.13 asks again for an
--- incomplete list on every key typed after it, menu or not. 0.11 and 0.12 ask only on a key typed
--- into an open menu, and a space or `=` closes the menu before Neovim sees the key. After
--- `val date = ` or `for ` typed quickly, 0.13 asked again where no word was begun, and a menu of
--- everything in scope (`DEFAULT_BUFFER_SIZE`, `Char`, `main`) opened. The complete answer also
--- stops it asking on the following keys, which it does otherwise until <C-e>, an accepted item, or
--- leaving Insert mode.
---
--- Only that request, the one with trigger kind TriggerForIncompleteCompletions. One from a mapping
--- that calls `vim.lsp.completion.get()`, or from <C-x><C-o>, still goes out wherever the cursor is.
---
--- Answered counts as sent, with no id, since there is nothing to cancel: `request_sync` keeps an
--- answer only from a request that reports itself sent.
--- @param client vim.lsp.Client
function M.answer_completion_off_word(client)
  local orig_request = client.request
  local refresh = vim.lsp.protocol.CompletionTriggerKind.TriggerForIncompleteCompletions
  client.request = function(self, method, params, handler, bufnr, ...)
    if method ~= 'textDocument/completion' or not handler
      or vim.tbl_get(params or {}, 'context', 'triggerKind') ~= refresh then
      return orig_request(self, method, params, handler, bufnr, ...)
    end
    local buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
    local position = params.position
    local line = vim.api.nvim_buf_get_lines(buf, position.line, position.line + 1, false)[1] or ''
    local col = require('intellij-lsp.position').byte_col(buf, position, self.offset_encoding or 'utf-16')
    if completes_after(self, line:sub(1, col)) then
      return orig_request(self, method, params, handler, bufnr, ...)
    end
    handler(nil, { isIncomplete = false, items = {} },
      { method = method, client_id = self.id, bufnr = buf, params = params })
    return true
  end
end

--- Makes the completion menu filter dotted candidates the way this server expects.
---
--- Neovim derives the typed prefix with `\k*$`, and `.` is not in `iskeyword`, so on
--- `import java.ut` the prefix is `ut`. The Java provider sets `filterText` to the *fully qualified*
--- `java.util` whenever the item's edit starts before the prefix, and the default matcher is a
--- plain `startswith`: `"java.util"` does not start with `"ut"`, so the item is dropped and the menu
--- comes up empty. Typing `java.` works only because an empty prefix matches everything. `fuzzy`
--- swaps in a subsequence matcher, which does match.
---
--- This does not disturb the server's ranking: the built-in only fuzzy-*sorts* complete results,
--- keeping `sortText` order otherwise, and `ask_again_while_typing` marks every result incomplete.
--- Between a key and the reply to it, Neovim does rank what is left by its own score, and Enter waits
--- for that reply (`wait_for_menu`).
---
--- Set `completeopt = false` to keep your own value; otherwise the flags are appended to what you
--- already have, and an explicit string or table replaces it.
--- @param cfg table
function M.setup_completeopt(cfg)
  local opt = cfg.completeopt
  if opt == false then return end

  if type(opt) == 'table' or type(opt) == 'string' then
    vim.opt.completeopt = opt
    return
  end

  -- Append rather than assign: a user may rely on `preinsert` or `popup`.
  vim.opt.completeopt:append('menuone')
  vim.opt.completeopt:append('fuzzy')
  -- Without `noinsert` the menu writes the current entry into the buffer as you type, so typing
  -- `u` after `java.` turns the line into `java.timeu`. `<CR>` still accepts explicitly.
  vim.opt.completeopt:append('noinsert')
end

--- Requests completion while typing a word, not only after `.`.
---
--- The server advertises `.` as its sole trigger character, and Neovim's `autotrigger` fires a
--- request *only* on those characters. Two consequences, which together are the whole "the dot
--- works but nothing after it does" report:
---
--- * Typing `ut` in `import java.ut` sends no request. The menu that `.` opened is refetched as you
---   type only while it is still visible; once it closes — which it does as soon as one keystroke
---   filters everything out — nothing reopens it, because letters are not triggers.
--- * Completion on a bare identifier (a local variable, a method in scope) never triggers at all,
---   since nothing there follows a `.`.
---
--- An InsertCharPre handler of our own on the word characters fixes both: `completion_delay` ms
--- after the first letter of a word, `vim.lsp.completion.get()`. The server's trigger set is left
--- alone on purpose: the built-in's `enable` does not re-read trigger characters for a client it
--- already knows, so adding letters to it did nothing for the first buffer and gave every later
--- buffer a *second*, undelayed 25 ms request path on each letter, racing this one.
---
--- Never cancel a completion request that is already in flight. `vim.lsp.completion.get` cancels
--- whatever is pending before it asks again, so asking on every keystroke restarts the server's
--- work each time, and whenever the server's latency exceeds the time between two keystrokes the
--- menu cannot appear until typing stops — which on a large project is several seconds of nothing,
--- then a menu. Instead the in-flight request is left to land: the built-in filters the response
--- against the prefix *at response time*, so a reply computed for `fi` still shows the right subset
--- for `find`, and a bigger prefix only ever narrows an identifier list. If keystrokes arrived
--- meanwhile, one fresh request follows once the reply is in, which asks again even when the menu
--- is up, since every list counts as incomplete (`ask_again_while_typing`).
---
--- Neither the delay nor that fresh request asks once the word is over. A slow reply let ` = ` be
--- typed after `val date`, and the request that followed it brought a menu of everything in scope
--- (NVIMLSP-40).
--- @param client vim.lsp.Client
--- @param bufnr integer
--- @param cfg table
function M.setup_word_triggers(client, bufnr, cfg)
  local provider = client.server_capabilities and client.server_capabilities.completionProvider
  if not provider then return end

  local delay = cfg.completion_delay or 100
  local timer
  -- A keystroke arrived while a request was pending; ask again when that one lands.
  local retrigger = false
  local group = vim.api.nvim_create_augroup('IntellijLspWordTrigger' .. bufnr, { clear = true })

  local function request()
    retrigger = false
    if vim.api.nvim_get_current_buf() ~= bufnr or vim.fn.mode():sub(1, 1) ~= 'i' then return end
    if not completes_after(client, before_cursor()) then return end
    if completion_in_flight(client, bufnr) then
      retrigger = true
      return
    end
    vim.lsp.completion.get()
  end

  vim.api.nvim_create_autocmd('InsertCharPre', {
    group = group,
    buffer = bufnr,
    desc = 'IntelliJ: keep the completion menu fed while typing a word',
    callback = function()
      if vim.fn.pumvisible() ~= 0 then return end
      -- A word character by 'iskeyword', the test `completes_after` makes when the timer fires.
      -- ASCII alone left `é` asking nothing, which 0.13, told the list after a space is complete,
      -- no longer made up for.
      if vim.fn.match(vim.v.char, [[\k]]) < 0 then return end
      -- A delay, not a debounce. Restarting the timer on every keystroke means anyone typing faster
      -- than `delay` sends nothing for the whole word and then waits the delay plus a full round
      -- trip; letting the first timer run sends one request with whatever prefix exists by then,
      -- and the reply opens the menu while the rest of the word is still being typed.
      if timer then return end
      timer = vim.defer_fn(function()
        timer = nil
        request()
      end, delay)
    end,
  })

  -- `complete` is fired for every reply, including the reply to a request cancelled by the built-in's
  -- own `.` trigger. The in-flight check keeps this from cancelling that newer request in turn.
  vim.api.nvim_create_autocmd('LspRequest', {
    group = group,
    buffer = bufnr,
    desc = 'IntelliJ: re-request completion once a stale reply is in',
    callback = function(ev)
      local r = ev.data.request
      if ev.data.client_id ~= client.id or r.method ~= 'textDocument/completion' then return end
      if r.type ~= 'complete' or not retrigger then return end
      -- After the reply's own handler has run, so `pumvisible()` reflects it.
      vim.schedule(request)
    end,
  })
end

--- Maps <CR> to accept the selected completion.
---
--- Vim reserves `<C-y>` for accepting and treats Enter as an ordinary character: it ends completion
--- and inserts a newline (`:h complete_CTRL-Y`). Note this is *not* a `noselect` problem — the
--- default `completeopt` is `menu,popup`, which contains no `noselect` to remove, and Neovim still
--- leaves no item preselected. So the option alone cannot fix Enter; only a mapping can.
---
--- `pumvisible()` is checked when Enter is pressed, so Enter keeps opening a new line whenever no
--- menu is up. Buffer-local, so other filetypes keep whatever `<CR>` they had.
---
--- A menu still showing the reply for shorter text is first given time to catch up
--- (`wait_for_menu`). That is why this is not an `<expr>` mapping: the reply calls `complete()`,
--- which an expression may not.
---
--- Set `enter_accepts_completion = false` to keep your own mapping.
--- @param bufnr integer
function M.setup_enter_mapping(bufnr)
  vim.keymap.set('i', '<CR>', function()
    M.wait_for_menu(bufnr)
    local keys = '<CR>'
    if vim.fn.pumvisible() ~= 0 then
      -- With nothing selected, <C-y> would accept "the typed text" and swallow the newline; <C-n>
      -- first moves onto the first entry so there is something to accept.
      keys = vim.fn.complete_info({ 'selected' }).selected == -1 and '<C-n><C-y>' or '<C-y>'
    end
    -- In front of anything typed meanwhile, as a mapping's own keys would be.
    vim.api.nvim_feedkeys(vim.keycode(keys), 'ni', false)
  end, {
    buffer = bufnr,
    desc = 'IntelliJ: accept completion, or newline when no menu is open',
  })
end

-- `window/showMessageRequest` is deliberately NOT overridden. It is how the server asks which build
-- system to use when a root contains more than one, and an unanswered request means nothing is
-- imported at all. Neovim's built-in handler already routes it through `vim.ui.select` and handles
-- the non-coroutine case correctly; an override here previously auto-answered with the first action
-- before the prompt could be shown, which left the server idle with no import.

--- Token the plugin binds to the server's "Initializing server" progress in `before_init`.
M.INIT_TOKEN = 'intellij-lsp-init'

--- How long after the init progress ends to wait for `initialize` to succeed before calling it
--- failed. The server ends that progress right before it writes the InitializeResult, so a healthy
--- start is initialised within the same second; a failed one never is.
M.INIT_GRACE_MS = 15000

--- Where the server writes its own log under a claimed cache directory.
--- @param system_path string
--- @return string
function M.server_log_path(system_path)
  return system_path .. '/system/log/intellij-server.log'
end

--- The last SEVERE entry in the server log, as a one-line reason for a failed start.
---
--- The server logs the failure before it answers `initialize` with an error, and the exception
--- text sits on the line *after* the SEVERE header, so that is the line worth showing. Only the
--- tail is read: the log grows for the life of every session sharing the directory.
--- @param lines string[] server log lines, oldest first
--- @return string|nil
function M._last_severe(lines)
  for i = #lines, 1, -1 do
    if lines[i]:find(' SEVERE ', 1, true) then
      for j = i + 1, math.min(#lines, i + 3) do
        local text = vim.trim(lines[j])
        if text ~= '' then return text end
      end
      -- Header only: "SEVERE - #category - text". Drop the level and the category.
      local text = lines[i]:gsub('^.-SEVERE%s*%-%s*', ''):gsub('^#%S+%s*%-%s*', '')
      return vim.trim(text)
    end
  end
  return nil
end

--- @param system_path string
--- @return string|nil
local function last_severe_from_log(system_path)
  local log = M.server_log_path(system_path)
  if vim.fn.filereadable(log) ~= 1 then return nil end
  local ok, lines = pcall(vim.fn.readfile, log)
  if not ok then return nil end
  local tail = {}
  for i = math.max(1, #lines - 400), #lines do tail[#tail + 1] = lines[i] end
  return M._last_severe(tail)
end

--- MemAvailable from `/proc/meminfo` text, in MiB, or nil when the text has no such line.
--- @param meminfo string|nil
--- @return integer|nil
function M._mem_available_mib(meminfo)
  local kib = meminfo and meminfo:match('MemAvailable:%s*(%d+)%s*kB')
  return kib and math.floor(tonumber(kib) / 1024) or nil
end

--- Why the server died of SIGKILL, in words, or nil for any other way of exiting.
---
--- Neovim's own "quit with exit code 0 and signal 9" names the signal and nothing else. This plugin
--- never sends SIGKILL -- `stop(true)` is SIGTERM -- so a 9 came from outside, and on a desktop or a
--- small VM that is nearly always the kernel's out-of-memory killer. The server's heap alone may
--- grow to 2 GB (`-Xmx2048m` in its vmoptions), and a Maven or Gradle import runs the build tool's
--- own JVM beside it, so a machine with less than that free loses the server partway through the
--- first import -- which is also why the indexing messages stop without a "Ready".
--- @param signal integer|nil
--- @param available_mib integer|nil memory available now that the server is gone -- the room a
---                                  restart would have; nil leaves it out
--- @return string|nil
function M._killed_message(signal, available_mib)
  if signal ~= 9 then return nil end
  local free = available_mib and (' (%.1f GB available without it)'):format(available_mib / 1024) or ''
  return 'IntelliJ LSP: the server was killed (signal 9), most likely by the system running out of '
    .. 'memory' .. free .. '. It needs about 2 GB on its own, plus the Maven or Gradle import. '
    .. 'Free up memory or add swap, then run :IntellijLspRestart.'
end

--- @return integer|nil
local function mem_available_mib()
  local f = io.open('/proc/meminfo', 'r')
  if not f then return nil end
  local text = f:read('*a')
  f:close()
  return M._mem_available_mib(text)
end

--- Runs the user's `on_attach` from setup(), last in ours.
---
--- The client is started with `vim.lsp.start` and our own `on_attach`, so a shared `on_attach` the user
--- hands every other server (nvim-lspconfig, nvim-metals, ...) would never run for this one; this is
--- where it gets in, the way nvim-metals, rustaceanvim and flutter-tools take theirs. Last, so it sees
--- the buffer fully set up and can change any of our buffer-local maps. Inside `pcall`, so an error in
--- user code is reported instead of escaping from `on_attach`.
--- @param cfg table the plugin config
--- @param client vim.lsp.Client
--- @param bufnr integer
function M.run_user_on_attach(cfg, client, bufnr)
  if type(cfg.on_attach) ~= 'function' then return end
  local ok, err = pcall(cfg.on_attach, client, bufnr)
  if not ok then
    vim.notify('IntelliJ LSP: error in your on_attach: ' .. tostring(err), vim.log.levels.ERROR)
  end
end

--- Stops a client whose `initialize` failed and says why.
---
--- Neovim itself cannot report this. Its `initialize` callback asserts on the error, but the
--- callback is schedule-wrapped, so the assert fires outside the RPC error guard: `on_error` never
--- runs, the client is neither stopped nor marked failed, and the server process stays alive waiting
--- for requests that never come. Left alone, the "Initializing server ..." line animates forever.
--- Stopping the client here is what runs `on_exit`, which closes that line and releases the cache
--- directory.
--- @param client vim.lsp.Client
local function fail_init(client)
  local system_path = client.config.system_path
  local reason = system_path and last_severe_from_log(system_path)
  local msg = 'IntelliJ LSP: the server failed to initialize'
  if reason then msg = msg .. ': ' .. reason end
  if system_path then msg = msg .. '\nServer log: ' .. M.server_log_path(system_path) end
  vim.notify(msg, vim.log.levels.ERROR)
  client:stop(true)
end

--- Watches every intellij client for an `initialize` that never completes.
---
--- Triggered by the `end` of `INIT_TOKEN` rather than by a timer from launch, because the init
--- progress covers the open-ended part -- "Opening project database" can legitimately take minutes
--- on a large project -- and a fixed timeout would either fire on a slow success or miss a fast
--- failure. Safe to call more than once; the augroup replaces itself.
function M.watch_init()
  local group = vim.api.nvim_create_augroup('IntellijLspInitWatch', { clear = true })
  vim.api.nvim_create_autocmd('LspProgress', {
    group = group,
    desc = 'IntelliJ: detect a failed initialize',
    callback = function(ev)
      local params = ev.data and ev.data.params
      if not params or params.token ~= M.INIT_TOKEN then return end
      if not params.value or params.value.kind ~= 'end' then return end
      local client_id = ev.data.client_id
      vim.defer_fn(function()
        local client = vim.lsp.get_client_by_id(client_id)
        if client and client.name == M.NAME and not client.initialized and not client:is_stopped() then
          fail_init(client)
        end
      end, M.INIT_GRACE_MS)
    end,
  })
end

--- Cache directories claimed by this Neovim, released on exit even when no `on_exit` gets to run.
--- @type table<string, true>
local claimed = {}

local function release_all_on_leave()
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = vim.api.nvim_create_augroup('IntellijLspCacheClaims', { clear = true }),
    callback = function()
      for path in pairs(claimed) do launch.release_system_path(path) end
    end,
  })
end

--- Full `vim.lsp.start` configuration.
--- @param root_dir string
--- @param cfg table
--- @param consent IntellijLspConsent|nil what `consent.ensure` settled; left out, the config's own
---   `accept_eula`, `region` and `data_sharing` are used as they stand
--- @return table
function M.config(root_dir, cfg, consent)
  consent = consent or {
    eula_accepted = cfg.accept_eula == true,
    region = cfg.region,
    data_sharing = cfg.data_sharing,
  }
  local handlers = vim.tbl_extend('error', progress.handlers(), licensing.handlers(),
    require('intellij-lsp.signin').handlers())
  local commands = {}

  -- Only registered alongside the `intellijExtensions` init option: the flag promises the server
  -- these notifications will be answered, so the two must not drift apart. The client-side
  -- commands are the same names arriving on completion items instead of as notifications.
  if cfg.intellij_extensions ~= false then
    local extensions = require('intellij-lsp.extensions')
    handlers = vim.tbl_extend('error', handlers, extensions.handlers())
    commands = extensions.commands()
  end

  -- The server stamps its edits with a document version of its own making, which Neovim rejects as
  -- stale after the first edit to a buffer; `versions.lua` has the full story. Client-initiated
  -- requests are rewritten by the `request` wrapper installed in `on_init`. This is the other
  -- direction: the server asking the client to apply an edit, which no request wrapper can see.
  --
  -- The same handler also takes the snippet edits out before Neovim applies the rest, and expands
  -- them afterwards: `apply_workspace_edit` has no notion of `snippet` and would fail on the missing
  -- `newText`. See snippet_edit.lua for why the capability is advertised at all.
  --
  -- The label is dropped: Neovim prints it, and this server's is `Update file:///<absolute path>`,
  -- longer than the message area, so every applied code action ended on a hit-enter prompt.
  handlers['workspace/applyEdit'] = function(err, params, ctx, cfg_)
    local snippets = {}
    if params then
      params.label = nil
      versions.fix_workspace_edit(ctx.client_id, params.edit)
      snippets = require('intellij-lsp.snippet_edit').extract(params.edit)
    end
    local result = vim.lsp.handlers['workspace/applyEdit'](err, params, ctx, cfg_)
    if #snippets > 0 then
      local client = vim.lsp.get_client_by_id(ctx.client_id)
      require('intellij-lsp.snippet_edit').apply_all(snippets, client and client.offset_encoding or 'utf-16')
    end
    return result
  end

  -- With the router, every Neovim on this project reaches one server, and that server's cache
  -- directory is the root's plain one. A bundle without a router (before 271, or a dev build) gets
  -- a server of its own on stdio, and one cache directory per live instance of this project; see
  -- `launch.claim_system_path`.
  local router = launch.router_path(cfg.server_path)
  local system_path
  if router then
    system_path = launch.system_path(root_dir)
  else
    system_path = launch.claim_system_path(root_dir)
    claimed[system_path] = true
    release_all_on_leave()
  end
  M.watch_init()

  local argv = launch.build_cmd({
    server_path = cfg.server_path,
    router = router,
    root_dir = root_dir,
    accept_eula = consent.eula_accepted,
    system_path = system_path,
  })
  local env = launch.build_env(cfg.jvm_args, consent)

  return {
    name = M.NAME,
    cmd = launch.spawn(argv, env),
    -- What `cmd` runs, for the code that needs the launcher itself: `cmd` is a function.
    server_cmd = argv,
    -- The IntelliJ launcher itself, for its CLI subcommands; `server_cmd[1]` is the router when
    -- the server is shared.
    server_launcher = cfg.server_path,
    -- Set when the server is shared through the router: it outlives this client, and `stop_all`
    -- finds it by the root's discovery file.
    shared_root = router and root_dir or nil,
    cmd_env = env,
    root_dir = root_dir,
    -- Not a `vim.lsp.start` field: kept on the config so `:checkhealth` and the init watchdog can
    -- find this instance's server log.
    system_path = system_path,
    workspace_folders = {
      { uri = vim.uri_from_fname(root_dir), name = vim.fs.basename(root_dir) },
    },
    capabilities = M.capabilities(),
    init_options = M.init_options(root_dir, cfg),
    settings = M.settings(cfg),
    handlers = handlers,
    commands = commands,

    before_init = function(params)
      -- Binds the "Initializing server" reporter; without a token that progress is dropped.
      params.workDoneToken = M.INIT_TOKEN
    end,

    on_init = function(client, result)
      -- The server reports its on-disk index location here; needed to clear caches later.
      local experimental = vim.tbl_get(result or {}, 'capabilities', 'experimental')
      if experimental and experimental.indexDir then
        client.config.index_dir = experimental.indexDir
      end

      -- One source of diagnostics: where the server pushes them (0.11), keep Neovim from also
      -- pulling, or each one shows twice. Here, because Neovim decides to pull when a buffer attaches.
      if client.server_capabilities and M.server_pushes_diagnostics(client.capabilities) then
        client.server_capabilities.diagnosticProvider = nil
      end

      -- Before any buffer attaches, so the first `didOpen` is already on the ledger.
      versions.install(client)
      -- The lens titles come from the server as `$(play) Run` and `$(debug) Debug`, VS Code's
      -- codicon markup, which Neovim renders literally. Stripped in the response rather than at
      -- display time, because `vim.lsp.codelens` owns the rendering and offers no hook into it.
      M.install_response_fixes(client)
      -- Neovim 0.13 cancels every pending lens request when it asks for the lenses, and
      -- `<leader>rr` and `<leader>rt` send their own.
      M.keep_own_lens_requests(client)
      -- After a restart, Neovim 0.11 still waits for this client's completion (NVIMLSP-19).
      M.answer_completion_when_stopped(client)
      -- ...and gets no menu of everything in scope after a space or `=` (NVIMLSP-40).
      M.answer_completion_off_word(client)
      -- Kotlin signature help is empty after an argument in a call with no `)` yet (NVIMLSP-18).
      require('intellij-lsp.editor').install_signature_retry(client)
      -- A parked (unlicensed) server refuses every feature request; keep that out of the editor.
      licensing.install_quiet(client)
      -- ...and say so on the first line, since an editor that stays quiet looks broken.
      if cfg.license_hint ~= false then licensing.install_hints() end
      -- What the server's license is, and what to do when it has none.
      licensing.startup(client)
    end,

    on_attach = function(client, bufnr)
      -- Built-in completion (0.11+); no external completion plugin required. With autotrigger the
      -- menu opens on the server's trigger characters ('.'), otherwise use <C-x><C-o>.
      if client:supports_method('textDocument/completion') then
        vim.lsp.completion.enable(true, client.id, bufnr,
          { autotrigger = cfg.autotrigger ~= false, convert = M.menu_columns })
        M.setup_completeopt(cfg)
        if cfg.autotrigger ~= false and cfg.word_triggers ~= false then
          M.setup_word_triggers(client, bufnr, cfg)
        end
        if cfg.enter_accepts_completion ~= false then
          M.setup_enter_mapping(bufnr)
        end
      end

      -- Inlay hints are advertised by Neovim but never switched on, so they render nothing until
      -- something calls `enable`. The settings table above is the other half; without it the server
      -- answers its own configuration request with an empty option set and Java emits no hints.
      if cfg.inlay_hints ~= false and client:supports_method('textDocument/inlayHint') then
        vim.lsp.inlay_hint.enable(true, { bufnr = bufnr })
      end

      if client:supports_method('textDocument/foldingRange') then
        M.setup_folding(cfg)
      end

      -- Document highlight, signature help while typing, hierarchy and symbol keymaps, and
      -- format-on-save: standard LSP the server advertises and Neovim never asks for on its own.
      require('intellij-lsp.editor').on_attach(client, bufnr, cfg)

      -- A freshly created, still empty `.java`/`.kt` file gets IntelliJ's file template, the way a
      -- "New Class" does in the IDE. Needs the client, hence here and not on BufNewFile itself.
      if cfg.file_templates ~= false then
        require('intellij-lsp.templates').on_attach(client, bufnr, cfg)
      end

      -- Reference browsing shadows Neovim's built-in `grr`, which fills the quickfix list and leaves
      -- you there with no preview. Opt-out via `references = false`.
      --
      -- Buffer-local on purpose: the built-in `grr` is a global default, so a buffer-local map
      -- overrides it only on buffers this server serves and other filetypes keep whatever `grr`
      -- their own LSP set up. `require` sits inside the closure so a user who never presses `grr`
      -- never loads the module.
      if cfg.references ~= false and client:supports_method('textDocument/references') then
        vim.keymap.set('n', 'grr', function() require('intellij-lsp.references').run() end, {
          buffer = bufnr,
          desc = 'IntelliJ: references (preview follows the list)',
        })
      end

      if cfg.run ~= false and client:supports_method('textDocument/codeLens') then
        M.setup_codelens(bufnr)

        -- Under a prefix (`<leader>` by default) rather than a bare key: unlike `grr` there is no
        -- built-in mapping here to shadow, so this must not claim a two-letter sequence in the user's
        -- namespace. `keymaps = false` leaves only `:IntellijLspRun` and the code lenses.
        local prefix = require('intellij-lsp.keymaps').prefix(cfg)
        if prefix then
          vim.keymap.set('n', prefix .. 'rr', function() require('intellij-lsp.run').run_at_cursor() end, {
            buffer = bufnr,
            desc = 'IntelliJ: run the main at the cursor',
          })
          vim.keymap.set('n', prefix .. 'rl', function() vim.lsp.codelens.run() end, {
            buffer = bufnr,
            desc = 'IntelliJ: run the code lens on this line',
          })
          if cfg.test ~= false then
            vim.keymap.set('n', prefix .. 'rt', function() require('intellij-lsp.test').run_at_cursor(true) end, {
              buffer = bufnr,
              desc = 'IntelliJ: run the test at the cursor (the method, else its class)',
            })
            vim.keymap.set('n', prefix .. 'rT', function() require('intellij-lsp.test').rerun() end, {
              buffer = bufnr,
              desc = 'IntelliJ: run the last test run again',
            })
          end
        end

        -- Nested under the `run` check rather than beside it: debugging is the same launch path with
        -- `noDebug` flipped, so with running disabled there is no adapter for these to drive. The
        -- breakpoint maps come along with the stepping maps because a breakpoint you cannot reach is
        -- worse than no keymap at all.
        if prefix and cfg.debug ~= false then
          require('intellij-lsp.debug').set_keymaps(bufnr, prefix)
        end
      end

      M.run_user_on_attach(cfg, client, bufnr)
    end,

    on_exit = function(code, signal, client_id)
      progress.reset(client_id)
      versions.reset(client_id)
      licensing.reset(client_id)
      -- Required inside the callback, not at the top of the file: a session that runs with
      -- `progress = false` should not pay to load the module.
      require('intellij-lsp.status').reset(client_id)
      -- The server has let go of its index lock, so another instance may take this directory.
      if not router then
        launch.release_system_path(system_path)
        claimed[system_path] = nil
      end
      -- Exit code 7: the server's licensing check refused this build at startup. An unlicensed
      -- server does not exit; it starts and refuses requests instead.
      if code == 7 then
        vim.schedule(function()
          vim.notify(
            'IntelliJ LSP: the server refused to start this build (license check failed, exit code 7).',
            vim.log.levels.ERROR
          )
        end)
      -- 11: the EULA was not accepted. 12: the bundle's EULA.txt is missing or modified. Both are
      -- checked before the server reads a byte of the protocol, so every root's server exits alike;
      -- `consent.lua` asks once for all of them.
      elseif code == 11 then
        vim.schedule(function()
          require('intellij-lsp.consent').eula_rejected(cfg, require('intellij-lsp').restart)
        end)
      elseif code == 12 then
        vim.schedule(function()
          require('intellij-lsp.consent').bundle_corrupted(cfg.server_path, require('intellij-lsp').reinstall)
        end)
      elseif signal == 9 and vim.v.exiting == vim.NIL then
        vim.schedule(function()
          vim.notify(M._killed_message(signal, mem_available_mib()), vim.log.levels.ERROR)
        end)
      end
    end,
  }
end

return M
