--- Runs a JVM main class through the language server, with output in the shared bottom panel.
---
--- The server runs every program itself (bundle 271 and later). The client sends one DAP `launch`
--- naming the main class and its source file, and the server works out the rest: the module, its
--- build tool, the class path and the JDK. The tool builds before it runs (`mvn compile
--- dependency:build-classpath` and then `java`, Gradle's generated `ideRun` task, ...), and the
--- build's output arrives as DAP `output` events in the same stream as the program's.
---
--- Bundles up to 263 worked the other way round, through `intellij.java.resolveLaunch` and
--- `intellij.java.resolveBuildCommand`: the client resolved a class path, ran the build tool itself
--- and then started a plain `java`. 271 removed both commands; asking for them answers
--- "Unknown command".
---
--- `has_dap()` gates both this module's own commands and, through `client.lua`'s `runMainCodeLens`
--- init option, whether the server emits Run/Debug lenses at all: a lens that renders and then fails
--- on click is worse than no lens.

local M = {}

local output = require('intellij-lsp.output')

--- The DAP adapter type every launch here uses. The server's JVM adapter answers to
--- `intellij_gradle` and `intellij_bazel` as well, but the type picks nothing on the server: the
--- `tool` field of the launch does. One type keeps `owns()` a single comparison.
local ADAPTER_ID = 'intellij_jvm'
M.ADAPTER_ID = ADAPTER_ID
--- The launch configuration field naming the client that resolved the launch; see the adapter.
local CLIENT_FIELD = 'intellijClientId'
--- Launch configuration field that opts an external `intellij_jvm` session (such as a Neotest
--- adapter) out of the plugin's shared output panel.
local NO_PANEL_FIELD = 'intellijNoPanel'
--- The key of this plugin's entry in nvim-dap's `dap.providers.configs`, named after the plugin as
--- nvim-dap asks (`:h dap-providers-configs`).
local PROVIDER_ID = 'intellij-lsp'
M.PROVIDER_ID = PROVIDER_ID
--- How long the configuration provider waits for the buffer's lenses before offering nothing.
local PROVIDER_TIMEOUT_MS = 2000

--- Whether nvim-dap is installed.
---
--- Checked with `pcall(require, ...)` rather than `package.loaded`, because the latter is false for a
--- plugin manager that has not lazy-loaded it yet even though `require` would succeed.
--- @return boolean
function M.has_dap()
  return (pcall(require, 'dap'))
end

--- Whether a nvim-dap session is one this plugin launched, rather than another adapter's.
---
--- nvim-dap's listeners are global: every session's events reach them, a Python one's included.
--- @param session dap.Session|nil
--- @return boolean
function M.owns(session)
  return session ~= nil and session.config ~= nil and session.config.type == ADAPTER_ID
end

--- Strips VS Code's codicon markup from a lens title.
---
--- `$(play) Run` and `$(debug) Debug` come from the server verbatim; Neovim has no codicon font and
--- renders the seven characters literally.
--- @param title string
--- @return string
function M._strip_codicons(title)
  return (title:gsub('%$%([%w%-]+%)%s*', ''))
end

--- Tells `test.lua` a launch never got a session, so a test run it reserved is freed. Only loaded
--- when something already loaded it: a plain run has no test run to free.
--- @param config table
--- @param reason string
local function launch_failed(config, reason)
  local test = package.loaded['intellij-lsp.test']
  if test then test._launch_failed(config, reason) end
end

--- How long nvim-dap waits before it warns "Debug adapter didn't respond": an hour, longer than
--- any build should take.
---
--- nvim-dap times that warning from the `initialize` request to the `launch` reply, not the
--- `initialize` reply, and this server sends the `launch` reply only once the build is done and
--- the program has started. With nvim-dap's default of 4 s, any build longer than that gave the
--- warning (NVIMLSP-25). At 209 characters it is wider than most windows, so it comes as a
--- hit-enter prompt, and Neovim handles no DAP message while that prompt is up. The build, the
--- launch and the breakpoint stop all waited for Enter. The build's progress is already in the
--- panel as it streams.
---
--- Not longer: nvim-dap's timer holds its session until it fires, even once the launch has replied
--- and the session has ended, so every run, test and debug session stays in memory this long.
local DAP_INITIALIZE_TIMEOUT_SEC = 60 * 60

--- @type integer|nil
local dap_registered_for = nil

--- Registers the DAP adapter and configuration provider once per nvim-dap installation.
---
--- Idempotent and safe to call from `setup()` on every `require('intellij-lsp').setup()`: a plugin
--- manager that re-runs specs would otherwise pile up duplicate adapters. Not scoped to a client id --
--- one adapter definition serves every project the plugin attaches to in this session.
local function ensure_dap_adapter()
  if not M.has_dap() then return end
  if dap_registered_for then return end
  dap_registered_for = true

  local dap = require('dap')

  -- One DAP server per session: `start_debug_server` starts it fresh, on a free localhost port, the
  -- moment nvim-dap asks to launch -- there is nothing to keep alive between launches.
  --
  -- On the server that resolved the launch, which `launch` names in the configuration: with two
  -- projects open, any other one would debug a classpath it never built. A re-run after a server
  -- restart (`dap.run_last()`) names a client that is gone; the server covering the launch's file
  -- takes over, or its working directory for a configuration that names one.
  dap.adapters[ADAPTER_ID] = function(callback, config)
    local client_module = require('intellij-lsp.client')
    local c = config[CLIENT_FIELD] and vim.lsp.get_client_by_id(config[CLIENT_FIELD])
    if not c and config.file then c = client_module.find_ancestor_client(config.file) end
    if not c and config.cwd then c = client_module.find_ancestor_client(config.cwd) end
    if not c then
      vim.notify('IntelliJ LSP: no server running for this launch, cannot start a debug session.', vim.log.levels.ERROR)
      launch_failed(config, 'no server running for it')
      return
    end

    c:request('workspace/executeCommand', {
      command = 'start_debug_server',
      arguments = { vim.uri_from_fname(c.config.root_dir) },
    }, function(err, port)
      if err or not port then
        local why = 'failed to start the debug server: ' .. tostring(err and (err.message or err))
        vim.notify('IntelliJ LSP: ' .. why, vim.log.levels.ERROR)
        vim.schedule(function() launch_failed(config, why) end)
        return
      end
      -- `id` is what nvim-dap sends as the DAP `initialize` request's `adapterID`; without it nvim-dap
      -- falls back to the literal string 'nvim-dap', which the server then rejects as an unknown
      -- adapter id.
      callback({
        type = 'server',
        host = '127.0.0.1',
        port = port,
        id = ADAPTER_ID,
        options = { initialize_timeout_sec = DAP_INITIALIZE_TIMEOUT_SEC },
        -- Plugin-internal routing fields are not launch arguments for the server.
        enrich_config = function(launch_config, on_config)
          local sent = vim.deepcopy(launch_config)
          sent[CLIENT_FIELD] = nil
          sent[NO_PANEL_FIELD] = nil
          on_config(sent)
        end,
      })
    end)

    -- Unused but required by nvim-dap's adapter signature; the launch never needs to react to it.
    return config
  end

  -- What makes the user's own `dap.continue()` start a debug session here, as nvim-jdtls does for
  -- its main classes. `dap.providers` came with nvim-dap 0.8; an older one just goes without.
  if dap.providers and dap.providers.configs then
    dap.providers.configs[PROVIDER_ID] = function(bufnr) return M._debug_configs(bufnr) end
  end
end

-- -------------------------------------------------------------------------------------------------
-- Launching
-- -------------------------------------------------------------------------------------------------

--- The server that owns a launch for `uri`: `opts.client` when given, else the one whose project
--- contains the file. Reports the problem and answers nil when there is none, or no nvim-dap.
--- @param uri string
--- @param opts { client: vim.lsp.Client|nil }|nil
--- @return vim.lsp.Client|nil
function M._launch_client(uri, opts)
  if not M.has_dap() then
    vim.notify('IntelliJ LSP: running requires nvim-dap (mfussenegger/nvim-dap).', vim.log.levels.ERROR)
    return nil
  end
  local c = opts and opts.client
    or require('intellij-lsp.client').find_ancestor_client(vim.uri_to_fname(uri))
  if not c then
    vim.notify('IntelliJ LSP: no server running for ' .. vim.uri_to_fname(uri) .. '.', vim.log.levels.ERROR)
    return nil
  end
  return c
end

--- Starts a DAP launch on `client` for a configuration with this module's fixed fields filled in.
---
--- `internalConsole` is load-bearing, not a preference: the server streams the program's output as
--- DAP `output` events either way, but nvim-dap answers any other console with a terminal of its
--- own and the panel would stay empty.
---
--- `noDebug = true` is what makes a launch a *run* rather than a *debug*: the server leaves out the
--- JDWP agent, and nothing waits for a debugger to attach.
--- @param client vim.lsp.Client
--- @param config table the launch fields: `name`, `mainClass`, `file`, `noDebug`, ...
function M._dap_run(client, config)
  ensure_dap_adapter()
  require('dap').run(vim.tbl_extend('force', config, {
    type = ADAPTER_ID,
    request = 'launch',
    console = 'internalConsole',
    [CLIENT_FIELD] = client.id,
  }))
end

--- Runs (or debugs) a main class through nvim-dap.
---
--- `tool` is the build tool the server named on the lens (`maven`, `gradle`, ...). Left nil, the
--- server uses the tool of the module, which is the same answer; the lens passes it anyway, so a
--- module whose tool changed since the lens was drawn fails with the server's own message.
---
--- A debug launch goes to the plain JVM (`tool = 'java'`) instead: the module's tool still builds
--- first, then `java` runs the program under the debugger. On 271.2085.0 a Gradle debug launch
--- through Gradle itself (its generated `ideRun` task) stops on breakpoints, but the server ends the
--- session as soon as the debugger disconnects and the program's own output never arrives. The plain
--- JVM is also how every launch ran up to bundle 263. The cost: a debug launch does not pick up JVM
--- arguments the build script sets on its run task.
--- @param main_class string fully qualified class name
--- @param uri string the class's source document: the server runs the module that owns it
--- @param no_debug boolean
--- @param opts { client: vim.lsp.Client|nil, tool: string|nil }|nil `client` is the server to launch
---   on, by default the one whose project contains `uri`
local function launch(main_class, uri, no_debug, opts)
  local c = M._launch_client(uri, opts)
  if not c then return end
  M._dap_run(c, {
    name = main_class,
    mainClass = main_class,
    file = vim.uri_to_fname(uri),
    tool = no_debug and opts and opts.tool or (not no_debug and 'java' or nil),
    noDebug = no_debug,
  })
end

M.launch = launch

--- The debug configurations for the `main`s in `lenses`, one per main class, for nvim-dap's picker.
---
--- The same fields `launch` sends for a debug launch, so a session started from `dap.continue()` is
--- the one the Debug lens starts: the output panel and `:IntellijLspRunStop` treat it as their own.
--- @param lenses table[]|nil the `textDocument/codeLens` result
--- @param client vim.lsp.Client
--- @param file string the buffer's file, the source document of every main in it
--- @return table[]
function M._configs_from_lenses(lenses, client, file)
  local configs, seen = {}, {}
  for _, lens in ipairs(lenses or {}) do
    local cmd = lens.command
    local args = cmd and cmd.command == 'intellij.jvm.runMain' and type(cmd.arguments) == 'table' and cmd.arguments[1]
    -- A main has a Run and a Debug lens with the same class; one configuration is enough.
    if type(args) == 'table' and type(args.mainClass) == 'string' and not seen[args.mainClass] then
      seen[args.mainClass] = true
      configs[#configs + 1] = {
        type = ADAPTER_ID,
        request = 'launch',
        name = 'IntelliJ: debug ' .. args.mainClass,
        mainClass = args.mainClass,
        file = args.uri and vim.uri_to_fname(args.uri) or file,
        tool = 'java',
        noDebug = false,
        console = 'internalConsole',
        [CLIENT_FIELD] = client.id,
      }
    end
  end
  return configs
end

--- nvim-dap's configuration provider: what the user's own `dap.continue()` offers in a Java or
--- Kotlin buffer with no session running.
---
--- Built from the buffer's Run lenses (`intellij.jvm.runMain`), the same ones `_main_at` reads: the
--- server has no request that lists the main classes of a whole project, so the picker offers the
--- `main`s of the current file. Tests are left out on purpose: a test run needs the result collection
--- `test.lua` wraps around its launch, so tests stay on `:IntellijLspTestDebug` and the Debug Test
--- lenses.
---
--- nvim-dap calls a provider inside a coroutine and lets it wait (`:h dap-providers-configs`), so the
--- lens request yields here rather than blocking the editor. Outside a coroutine, or when the server
--- does not answer within `PROVIDER_TIMEOUT_MS`, it offers nothing rather than hold up the picker.
--- With `debug = false` it offers nothing either: the provider is registered with the adapter, which
--- running needs on its own.
--- @param bufnr integer
--- @return table[]
function M._debug_configs(bufnr)
  if require('intellij-lsp').config.debug == false then return {} end
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local c = vim.lsp.get_clients({ bufnr = bufnr, name = require('intellij-lsp.client').NAME })[1]
  local co, is_main = coroutine.running()
  if not c or not co or is_main or not c:supports_method('textDocument/codeLens') then return {} end

  local done = false
  local function finish(lenses)
    if done then return end
    done = true
    vim.schedule(function() coroutine.resume(co, lenses) end)
  end
  local sent = require('intellij-lsp.client').request_lenses(c, bufnr, function(err, lenses)
    finish(not err and lenses or nil)
  end)
  if not sent then return {} end
  vim.defer_fn(function() finish(nil) end, PROVIDER_TIMEOUT_MS)
  return M._configs_from_lenses(coroutine.yield(), c, vim.api.nvim_buf_get_name(bufnr))
end

-- -------------------------------------------------------------------------------------------------
-- Output panel
-- -------------------------------------------------------------------------------------------------

--- The program's output goes to the shared panel in `output.lua`, the same buffer the build tool's
--- import log is written to. See that module for why they share one.

--- Writes one DAP `output` event to the panel.
---
--- The build that precedes a launch streams through here too, so its lines get the highlight the
--- import log gives them (`[ERROR]` red, `BUILD SUCCESS` green). The server's own `console` lines --
--- `[Build]`, `[Run] app`, `Process finished with exit code 1` -- are dimmed: they frame the output
--- rather than belong to it.
--- @param body { category: string|nil, output: string }
function M._append_output(body)
  if body.category == 'console' then
    local text = vim.trim(body.output)
    if text ~= '' then output.append(text, 'Comment') end
    return
  end
  local hl = require('intellij-lsp.progress')._import_hl
  for _, line in ipairs(vim.split(body.output:gsub('\n$', ''), '\n', { plain = true })) do
    output.append(line, hl(nil, line) or (body.category == 'stderr' and 'WarningMsg' or nil))
  end
end

--- Whether `session`'s output should be written to the shared panel.
---
--- Skips sessions owned by another adapter, sessions that opted out via `intellijNoPanel = true`
--- (e.g. a Neotest adapter parsing TeamCity output itself), and this plugin's own test runs (which
--- `test.lua` formats into the panel directly).
--- @param session dap.Session|nil
--- @return boolean
function M._should_capture_output(session)
  if not M.owns(session) then return false end
  if session.config[NO_PANEL_FIELD] then return false end
  if require('intellij-lsp.test').owns(session) then return false end
  return true
end

--- Whether the output panel should auto-open on the first output event of `session`.
---
--- `policy` comes from `setup({ run_output = ... })`:
---   * `'always'` (default): runs, tests and debug sessions open the panel.
---   * `'run'`: only non-debug launches (`noDebug == true`) open it; debug sessions leave output to
---     the user's nvim-dap UI (`nvim-dap-ui`, `nvim-dap-view`, `dap.repl`).
---   * `'never'`: never auto-open; `:IntellijLspOutput` still opens it by hand.
--- Sessions with `intellijNoPanel = true` never open it regardless of policy.
--- @param session dap.Session|nil
--- @param policy string|nil
--- @return boolean
function M._should_open_panel(session, policy)
  if not M.owns(session) then return false end
  if session.config[NO_PANEL_FIELD] then return false end
  policy = policy or (require('intellij-lsp').config or {}).run_output or 'always'
  if policy == 'never' then return false end
  if policy == 'run' then return session.config.noDebug == true end
  return true
end

if M.has_dap() then
  require('dap').listeners.after.event_output['intellij-lsp.run'] = function(session, body)
    if not body or not body.output or not M._should_capture_output(session) then return end
    M._append_output(body)
  end

  -- Opens on the first output of a session rather than at launch: with none yet there is nothing to
  -- show, and opening early would steal focus before the program has said anything.
  local opened_for = nil
  require('dap').listeners.before.event_output['intellij-lsp.run.panel'] = function(session)
    if not M._should_open_panel(session) or opened_for == session.id then return end
    opened_for = session.id
    vim.schedule(output.open)
  end
  require('dap').listeners.after.event_terminated['intellij-lsp.run'] = function(session)
    if M.owns(session) and opened_for == session.id then opened_for = nil end
  end
end

--- Registers the client-side handler for the server's Run/Debug code lens command.
---
--- `vim.lsp.commands` is the standard extension point `vim.lsp.codelens.run()` and `gra` both dispatch
--- through, so no bespoke keymap wiring is needed for the lens itself -- only for `<leader>rr` below,
--- which has no lens to click.
local function register_lens_command()
  vim.lsp.commands['intellij.jvm.runMain'] = function(command, ctx)
    local args = (command.arguments or {})[1] or {}
    if not args.mainClass then return end
    local uri = args.uri or vim.uri_from_bufnr(ctx and ctx.bufnr or 0)
    launch(args.mainClass, uri, args.noDebug ~= false, {
      client = ctx and ctx.client_id and vim.lsp.get_client_by_id(ctx.client_id) or nil,
      tool = args.tool,
    })
  end
end

--- Symbol kinds that compile to a JVM class of their own, and so can hold a `main`: class, enum,
--- interface, Kotlin's `object` (a companion too) and data class (`Struct`).
local CLASS_KINDS = { [5] = true, [10] = true, [11] = true, [19] = true, [23] = true }

--- Whether LSP position `p` lies within `range`, both ends included.
local function within(range, p)
  local s, e = range.start, range['end']
  return (p.line > s.line or (p.line == s.line and p.character >= s.character))
    and (p.line < e.line or (p.line == e.line and p.character <= e.character))
end

--- The `main` to run for a cursor position, from the server's Run lenses.
---
--- A lens names the JVM class the server launches for that `main`: `com.example.MainKt` for a Kotlin
--- top-level one (`@file:JvmName` respected), the class around a companion's `@JvmStatic main`, a
--- Java class with its package. The symbol tree gives none of these: on 271.2085.0 a Kotlin class
--- node holds its short name, and a top-level function has no class node at all.
---
--- Of the classes around the cursor, the innermost with a `main` inside it wins; outside all of them,
--- the file's top-level `main`. A `main` nested deeper loses to a shallower one in the same class:
--- `Outer`'s own over its nested class's, a companion's for the class that holds it.
--- @param symbols table[] the `textDocument/documentSymbol` tree
--- @param lenses table[]|nil the `textDocument/codeLens` result
--- @param pos { line: integer, character: integer } the cursor, 0-based
--- @return { mainClass: string, tool: string|nil }|nil the lens's arguments
function M._main_at(symbols, lenses, pos)
  local classes = {}
  local function walk(list)
    for _, sym in ipairs(list or {}) do
      if CLASS_KINDS[sym.kind] and sym.range then classes[#classes + 1] = sym.range end
      walk(sym.children)
    end
  end
  walk(symbols)
  local function depth(p)
    local n = 0
    for _, range in ipairs(classes) do
      if within(range, p) then n = n + 1 end
    end
    return n
  end

  local mains = {}
  for _, lens in ipairs(lenses or {}) do
    local cmd = lens.command
    local args = cmd and cmd.command == 'intellij.jvm.runMain' and type(cmd.arguments) == 'table' and cmd.arguments[1]
    if type(args) == 'table' and type(args.mainClass) == 'string' and lens.range then
      mains[#mains + 1] = { args = args, at = lens.range.start, depth = depth(lens.range.start) }
    end
  end
  if #mains == 0 then return nil end

  -- The classes around the cursor, innermost first: nested ranges, so the deeper starts later.
  local around = vim.tbl_filter(function(range) return within(range, pos) end, classes)
  table.sort(around, function(a, b) return depth(a.start) > depth(b.start) end)
  for _, range in ipairs(around) do
    local best
    for _, m in ipairs(mains) do
      if within(range, m.at) and (not best or m.depth < best.depth) then best = m end
    end
    if best then return best.args end
  end
  for _, m in ipairs(mains) do
    if m.depth == 0 then return m.args end
  end
  return nil
end

--- The innermost class enclosing the cursor, fully qualified for Java. What `<leader>rr` runs when
--- no Run lens fits the cursor: a class with no `main`, or a server that sent no lenses.
---
--- `documentSymbol`'s class nodes carry no package, so for Java a `package` declaration read from
--- the buffer is prepended by hand. Left unqualified, `mainClass` still reaches the launched command
--- line, and the failure moves from "wrong class" to a JVM `Could not find or load main class` once
--- the process is already up.
--- @param bufnr integer
--- @param classes table[] documentSymbol results already filtered to kind == Class
--- @param row integer 0-based cursor line
--- @return string|nil
function M._enclosing_class(bufnr, classes, row)
  local best, best_span = nil, math.huge
  for _, sym in ipairs(classes) do
    local range = sym.range
    if range.start.line <= row and row <= range['end'].line then
      local span = range['end'].line - range.start.line
      if span < best_span then
        best, best_span = sym, span
      end
    end
  end
  if not best then return nil end

  local name = best.name
  if vim.bo[bufnr].filetype == 'java' then
    -- Tracks whether the scan is still inside a `/* ... */` block comment, e.g. a license header:
    -- a line deep in one, such as " * Copyright ...", starts with neither `//` nor `/*`, so without
    -- this state the old line-by-line check broke out before ever reaching the real `package` line.
    local in_block_comment = false
    for _, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
      if in_block_comment then
        if line:find('%*/') then in_block_comment = false end
      else
        local pkg = line:match('^%s*package%s+([%w%.]+)%s*;')
        if pkg then return pkg .. '.' .. name end
        if line:match('^%s*/%*') and not line:find('%*/') then
          in_block_comment = true
        -- A `package` statement, if any, is the first non-comment, non-blank statement in the file.
        elseif line:match('%S') and not line:match('^%s*//') and not line:match('^%s*/%*.*%*/%s*$') then
          break
        end
      end
    end
  end
  return name
end

--- Flattens a `textDocument/documentSymbol` tree to its `Class` (kind 5) nodes.
--- @param symbols table[]
--- @return table[]
local function flatten_classes(symbols)
  local out = {}
  local function walk(list)
    for _, sym in ipairs(list or {}) do
      if sym.kind == 5 then out[#out + 1] = sym end
      walk(sym.children)
    end
  end
  walk(symbols)
  return out
end

--- Runs (or debugs) the `main` at the cursor: that of the innermost class around it that has one,
--- else the file's top-level `main` (Kotlin), else the innermost class around it as it is.
---
--- The server's Run lenses say which JVM class launches each `main` (see `_main_at`); they are
--- asked for here rather than read from the ones Neovim shows, which a user can turn off and which
--- lag behind an edit.
--- @param no_debug boolean|nil defaults to true, i.e. run rather than debug
function M.run_at_cursor(no_debug)
  no_debug = no_debug == nil or no_debug
  local bufnr = vim.api.nvim_get_current_buf()
  local c = vim.lsp.get_clients({ bufnr = bufnr, name = require('intellij-lsp.client').NAME })[1]
  if not c then
    vim.notify('IntelliJ LSP: no server attached to this buffer.', vim.log.levels.ERROR)
    return
  end
  local uri = vim.uri_from_bufnr(bufnr)
  -- Without nvim-dap the server sends no Run lenses, so say what is missing before looking for one.
  if not M._launch_client(uri, { client = c }) then return end
  -- In the client's position encoding, as the server's ranges are: UTF-16 units by default, not the
  -- byte column the window's cursor has. Text such as "ä" before the cursor would move it otherwise.
  local pos = vim.lsp.util.make_position_params(0, c.offset_encoding).position
  local params = { textDocument = vim.lsp.util.make_text_document_params(bufnr) }

  c:request('textDocument/documentSymbol', params, function(err, symbols)
    if err or not symbols then
      vim.notify('IntelliJ LSP: could not resolve a class at the cursor.', vim.log.levels.ERROR)
      return
    end

    local function run_class()
      local class = M._enclosing_class(bufnr, flatten_classes(symbols), pos.line)
      if not class then
        vim.notify('IntelliJ LSP: no class or main function encloses the cursor.', vim.log.levels.ERROR)
        return
      end
      launch(class, uri, no_debug, { client = c })
    end

    if not c:supports_method('textDocument/codeLens') then return run_class() end
    require('intellij-lsp.client').request_lenses(c, bufnr, function(lens_err, lenses)
      local main = not lens_err and M._main_at(symbols, lenses, pos)
      if not main then return run_class() end
      launch(main.mainClass, uri, no_debug, { client = c, tool = main.tool })
    end, params)
  end, bufnr)
end

--- Stops the running launch, its build included: the build runs inside the launch on the server,
--- so terminating the session ends whichever of the two is running.
---
--- nvim-dap has one active session at a time, so terminating it is unambiguous; a second `<leader>rr`
--- while one is running starts a second session and nvim-dap itself asks which to terminate.
function M.stop()
  -- A test run still waiting on the server has no session yet; test.lua drops it instead.
  local test = package.loaded['intellij-lsp.test']
  if test and test.stop() then return end
  if not M.has_dap() then return end
  require('dap').terminate()
end

function M.setup()
  register_lens_command()
  ensure_dap_adapter()
  -- `q` closes the panel without stopping the program; this is the key that stops it.
  output.keymap('<C-c>', M.stop, 'IntelliJ: stop the build or the running program')

  vim.api.nvim_create_user_command('IntellijLspRun', function() M.run_at_cursor(true) end, {
    desc = 'IntelliJ: run the main at the cursor',
  })
  vim.api.nvim_create_user_command('IntellijLspRunStop', M.stop, {
    desc = 'IntelliJ: stop the build or the running program',
  })
  -- A debug launch is this module's launch with `noDebug` false; everything after the start
  -- (breakpoints, stepping, scopes, evaluate) is nvim-dap's and the user's UI for it.
  if require('intellij-lsp').config.debug ~= false then
    vim.api.nvim_create_user_command('IntellijLspDebug', function() M.run_at_cursor(false) end, {
      desc = 'IntelliJ: debug the main at the cursor',
    })
  end
end

return M
