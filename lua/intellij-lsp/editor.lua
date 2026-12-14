--- Standard LSP features the server offers and Neovim implements but does not switch on.
---
--- Every entry point here is the same shape as inlay hints and code lenses in client.lua: both
--- sides have the feature, and nothing in between ever asks for it. Neovim ships
--- `vim.lsp.buf.document_highlight`, `signature_help`, `typehierarchy`, `incoming_calls`,
--- `format` and `workspace_symbol`, but installs no autocmd, keymap or command that calls them,
--- so out of the box they are reachable only by name from the command line.
---
--- Everything is gated on the matching server capability, buffer-local, and wired from
--- `on_attach`, so a filetype this server does not serve is untouched.

local M = {}

--- Name of the client this module serves; kept here so `format` can address it by name without
--- pulling in client.lua (which requires this module).
local CLIENT_NAME = 'intellij'

-- ---------------------------------------------------------------------------
-- Document highlight
-- ---------------------------------------------------------------------------

--- Highlights every occurrence of the identifier under the cursor, IntelliJ's
--- IDENTIFIER_UNDER_CARET_ATTRIBUTES.
---
--- The colorscheme already defines the `LspReference*` groups the highlight lands on; this is the
--- half that requests them. CursorHold rather than CursorMoved so that scrolling through a file
--- does not fire a request per line: the server answers only after 'updatetime' of stillness.
--- Clearing on CursorMoved is what keeps a stale highlight from lagging behind the cursor.
--- @param client vim.lsp.Client
--- @param bufnr integer
--- @param cfg table
function M.setup_document_highlight(client, bufnr, cfg)
  if cfg.document_highlight == false then return end
  if not client:supports_method('textDocument/documentHighlight') then return end

  local group = vim.api.nvim_create_augroup('IntellijLspDocumentHighlight' .. bufnr, { clear = true })
  vim.api.nvim_create_autocmd({ 'CursorHold', 'CursorHoldI' }, {
    group = group,
    buffer = bufnr,
    desc = 'IntelliJ: highlight the identifier under the cursor',
    callback = function()
      -- pcall: the client may have stopped between the autocmd firing and the request going out.
      pcall(vim.lsp.buf.document_highlight)
    end,
  })
  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI', 'BufLeave' }, {
    group = group,
    buffer = bufnr,
    desc = 'IntelliJ: clear the identifier highlight',
    callback = function()
      pcall(vim.lsp.buf.clear_references)
    end,
  })
end

-- ---------------------------------------------------------------------------
-- Signature help
-- ---------------------------------------------------------------------------

--- Fallback trigger set, used only when the server advertises signature help without naming its
--- trigger characters. The real server names exactly these.
local SIGNATURE_TRIGGERS = { '(', ',' }

--- Opens the parameter popup as you type a call, on the server's own trigger characters.
---
--- The server advertises `(` and `,` as triggers and `,` as a retrigger; Neovim reads none of that
--- and maps only `<C-S>` in insert mode. Same InsertCharPre pattern as `setup_word_triggers` in
--- client.lua: the autocmd runs before the character lands in the buffer, so the request is
--- scheduled to run after it, or the server would see the position before the parenthesis.
---
--- Skipped while the completion menu is up: the two floats fight over the same screen space and
--- the menu is the one the user is looking at.
---
--- The popup never takes the cursor (NVIMLSP-28). Neovim treats a signature reply that arrives
--- while its popup is open as a second <C-S>: it moves into the popup and leaves Insert mode, so
--- the next keys go to the popup and a letter fails with E21. That happens once `,` asks before
--- the reply to `(` is in: the two replies can then land with no keystroke between them to close
--- the first popup. Kotlin's replies are slow enough for that at typing speed, and Java's are not.
--- With `focus = false` the later reply replaces the popup instead.
--- An explicit <C-S> still moves into an open popup, including one that opened here.
--- @param client vim.lsp.Client
--- @param bufnr integer
--- @param cfg table
function M.setup_signature_help(client, bufnr, cfg)
  if cfg.signature_help == false then return end
  local provider = client.server_capabilities and client.server_capabilities.signatureHelpProvider
  if not provider then return end

  local triggers = {}
  local names = provider.triggerCharacters
  if type(names) ~= 'table' or #names == 0 then names = SIGNATURE_TRIGGERS end
  for _, c in ipairs(names) do triggers[c] = true end
  for _, c in ipairs(provider.retriggerCharacters or {}) do triggers[c] = true end

  vim.api.nvim_create_autocmd('InsertCharPre', {
    group = vim.api.nvim_create_augroup('IntellijLspSignatureHelp' .. bufnr, { clear = true }),
    buffer = bufnr,
    desc = 'IntelliJ: show parameter hints while typing a call',
    callback = function()
      if not triggers[vim.v.char] then return end
      if vim.fn.pumvisible() ~= 0 then return end
      vim.schedule(function()
        -- No insert-mode check: the schedule runs in the same tick as the insertion, and a popup in
        -- normal mode after an unlucky <Esc> is harmless, while a check here would be untestable.
        if vim.api.nvim_get_current_buf() ~= bufnr then return end
        pcall(vim.lsp.buf.signature_help, { focus = false })
      end)
    end,
  })
end

--- Closing bracket -> the openers it closes. `}` also ends a `${...}` string template.
local CLOSES = { [')'] = { ['('] = true }, [']'] = { ['['] = true }, ['}'] = { ['{'] = true, ['${'] = true } }

--- Where the argument being typed starts, in Kotlin source that ends at the cursor: the first
--- token after the innermost unclosed `(` or `[`, or after the last comma at that level.
---
--- This is a position where the server's Kotlin provider finds the call. The cursor is not one if
--- the call has no closing parenthesis yet (NVIMLSP-18). The provider takes the token *at* the
--- offset and walks up to its argument list. In `println(1`, with the cursor at the end, that token
--- is the line break, which the parser leaves outside the list it could not close, so the answer is
--- null. Java's provider steps back to the previous token, and Kotlin's does not. After `(` or `,`
--- it works, because the parser keeps the whitespace inside the list while it waits for an
--- argument.
---
--- The token before the cursor would not do. In `println(greeter.greet()` it is the inner `)`,
--- which belongs to `greet`'s list. In `label(listOf<Int>()` the provider stops at the `>`, which is
--- in a type argument list. The start of the argument is inside the outer list at any nesting. It
--- also has the same commas before it as the cursor, and those are how the provider picks the
--- active parameter.
---
--- The scan skips strings, string templates, character literals, backquoted names and comments,
--- including nested block comments. A `<` counts as a bracket only straight after a name, and a
--- comma inside it counts only if its `>` is missing. That way `a<b, c` keeps its comma and
--- `mapOf<String, Int>(` loses it.
--- @param lines string[] the buffer from its first line, the last one cut at the cursor
--- @return integer? row 0-based index into `lines`; nil when the cursor is not in an argument list
--- @return integer? col 0-based byte column
function M.argument_start(lines)
  local text = table.concat(lines, '\n')
  local n = #text
  local sub = string.sub
  -- Open brackets, strings and templates, innermost last. A bracket's `arg` is the offset its
  -- current argument starts at, nil until a token arrives. A `<` keeps the `arg` to restore.
  local stack = {}

  -- The innermost entry that owns commas: anything but a `<`.
  local function frame()
    for k = #stack, 1, -1 do
      if stack[k].kind ~= '<' then return stack[k] end
    end
  end
  local function token_at(i)
    local f = frame()
    if f and not f.arg then f.arg = i end
  end

  local i = 1
  while i <= n do
    local top = stack[#stack]
    local kind = top and top.kind
    local c = sub(text, i, i)
    local c2 = sub(text, i, i + 1)
    if kind == '"' or kind == '"""' then
      if c == '\\' and kind == '"' then
        i = i + 2
      elseif c2 == '${' then
        stack[#stack + 1] = { kind = '${' }
        i = i + 2
      elseif kind == '"' and (c == '"' or c == '\n') then
        -- A plain string cannot span lines, so a line break ends one that lacks its closing quote.
        stack[#stack] = nil
        i = i + 1
      elseif kind == '"""' and sub(text, i, i + 2) == '"""' then
        stack[#stack] = nil
        i = i + 3
      else
        i = (text:find('[\\"$\n]', i + 1) or n + 1)
      end
    elseif c:find('^%s') then
      i = text:find('%S', i) or n + 1
    elseif c2 == '//' then
      local eol = text:find('\n', i, true)
      if not eol then return nil end
      i = eol + 1
    elseif c2 == '/*' then
      local depth, j = 1, i + 2
      while depth > 0 do
        local open, close = text:find('/*', j, true), text:find('*/', j, true)
        if not close then return nil end
        if open and open < close then
          depth, j = depth + 1, open + 2
        else
          depth, j = depth - 1, close + 2
        end
      end
      i = j
    elseif c == '"' then
      token_at(i)
      local raw = sub(text, i, i + 2) == '"""'
      stack[#stack + 1] = { kind = raw and '"""' or '"' }
      i = i + (raw and 3 or 1)
    elseif c == "'" or c == '`' then
      -- A character literal or a backquoted name, on one line. An unfinished one is a lone token.
      token_at(i)
      local from = (c == "'" and sub(text, i + 1, i + 1) == '\\') and i + 3 or i + 2
      local close = text:find(c, from, true)
      local eol = text:find('\n', i, true) or n + 1
      i = (close and close < eol) and close + 1 or i + 1
    elseif c == '(' or c == '[' or c == '{' then
      token_at(i)
      stack[#stack + 1] = { kind = c }
      i = i + 1
    elseif CLOSES[c] then
      -- Close the nearest matching opener, along with any brackets left open inside it, but never
      -- across a string. A closer with nothing to match is a plain token.
      local k = #stack
      while k > 0 and not CLOSES[c][stack[k].kind] and stack[k].kind ~= '"' and stack[k].kind ~= '"""' do
        k = k - 1
      end
      if k > 0 and CLOSES[c][stack[k].kind] then
        for j = #stack, k, -1 do stack[j] = nil end
      else
        token_at(i)
      end
      i = i + 1
    elseif c == '<' and sub(text, i - 1, i - 1):find('^[%w_]') then
      local f = frame()
      stack[#stack + 1] = { kind = '<', saved = f and f.arg }
      i = i + 1
    elseif c == '>' and kind == '<' and sub(text, i - 1, i - 1) ~= '-' then
      stack[#stack] = nil
      local f = frame()
      if f then f.arg = top.saved end
      i = i + 1
    elseif c == ',' then
      local f = frame()
      if f then f.arg = nil end
      i = i + 1
    else
      token_at(i)
      i = c:find('^[%w_]') and (text:find('[^%w_]', i) or n + 1) or i + 1
    end
  end

  local top = stack[#stack]
  if top and (top.kind == '"' or top.kind == '"""') then return nil end
  local f = frame()
  if not (f and (f.kind == '(' or f.kind == '[') and f.arg) then return nil end

  local start = 1
  for row, line in ipairs(lines) do
    if f.arg < start + #line then return row - 1, f.arg - start end
    start = start + #line + 1
  end
end

--- @param result any
--- @return boolean
local function has_signatures(result)
  return type(result) == 'table' and type(result.signatures) == 'table' and #result.signatures > 0
end

--- The request to send again when Kotlin signature help came back empty, or nil when there is
--- none to send: `params` with its position moved to `argument_start`.
--- @param params table the request's params
--- @param ctx table the reply's handler context
--- @param encoding string the client's offset encoding
--- @return table?
function M.signature_retry_params(params, ctx, encoding)
  local bufnr = ctx and ctx.bufnr
  local pos = type(params) == 'table' and params.position
  if not (bufnr and pos and vim.api.nvim_buf_is_loaded(bufnr)) then return nil end
  if vim.bo[bufnr].filetype ~= 'kotlin' then return nil end
  -- The buffer has changed since the question, so the position no longer points into this text.
  if ctx.version ~= nil and vim.lsp.util.buf_versions[bufnr] ~= ctx.version then return nil end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, pos.line + 1, false)
  if #lines ~= pos.line + 1 then return nil end
  local ok, col = pcall(vim.str_byteindex, lines[#lines], encoding, pos.character, false)
  if not ok then return nil end
  lines[#lines] = lines[#lines]:sub(1, col)

  local row, byte_col = M.argument_start(lines)
  if not row then return nil end
  local character = vim.str_utfindex(lines[row + 1], encoding, byte_col, false)
  return vim.tbl_extend('force', params, { position = { line = row, character = character } })
end

--- Asks again at the start of the argument when Kotlin signature help comes back empty. That
--- happens in a call with no closing parenthesis yet, unless the cursor is right after `(` or `,`
--- (NVIMLSP-18). Neovim inserts no closing parenthesis, so every call is in that state while it is
--- typed.
---
--- The caller gets the second answer, delivered with the context of its own request. Neovim 0.12
--- drops a signature reply whose position is not the cursor's, and the question was about the
--- cursor anyway. Errors and non-empty answers pass through untouched. A second empty answer
--- passes the first one on.
---
--- Wraps `request` on the client instance, like `client.install_response_fixes`, so the retry covers
--- `vim.lsp.buf.signature_help` and any plugin that asks through the client.
--- @param client vim.lsp.Client
function M.install_signature_retry(client)
  local orig_request = client.request
  client.request = function(self, method, params, handler, bufnr, ...)
    -- A nil handler is resolved the way `Client:request` would, so behaviour is unchanged.
    local h = method == 'textDocument/signatureHelp'
      and (handler or (self.handlers and self.handlers[method]) or vim.lsp.handlers[method])
    if not h then
      return orig_request(self, method, params, handler, bufnr, ...)
    end
    return orig_request(self, method, params, function(err, result, ctx, config)
      local retry = not err and not has_signatures(result)
        and M.signature_retry_params(params, ctx, self.offset_encoding or 'utf-16')
      if retry then
        local sent = orig_request(self, method, retry, function(err2, result2)
          if not err2 and has_signatures(result2) then result = result2 end
          return h(err, result, ctx, config)
        end, ctx.bufnr)
        if sent then return end
      end
      return h(err, result, ctx, config)
    end, bufnr, ...)
  end
end

-- ---------------------------------------------------------------------------
-- Type and call hierarchy
-- ---------------------------------------------------------------------------

--- Directions `:IntellijLspTypeHierarchy` accepts, in the words the LSP methods use.
M.TYPE_HIERARCHY_KINDS = { 'subtypes', 'supertypes' }

--- Directions `:IntellijLspCallHierarchy` accepts.
M.CALL_HIERARCHY_KINDS = { 'incoming', 'outgoing' }

--- Opens the type hierarchy in the requested direction.
--- @param kind string 'subtypes' (default) or 'supertypes'
function M.type_hierarchy(kind)
  kind = (kind == nil or kind == '') and 'subtypes' or kind
  if not vim.tbl_contains(M.TYPE_HIERARCHY_KINDS, kind) then
    vim.notify('IntelliJ LSP: type hierarchy direction must be subtypes or supertypes', vim.log.levels.ERROR)
    return
  end
  vim.lsp.buf.typehierarchy(kind)
end

--- Opens the call hierarchy in the requested direction.
--- @param kind string 'incoming' (default) or 'outgoing'
function M.call_hierarchy(kind)
  kind = (kind == nil or kind == '') and 'incoming' or kind
  if kind == 'incoming' then
    vim.lsp.buf.incoming_calls()
  elseif kind == 'outgoing' then
    vim.lsp.buf.outgoing_calls()
  else
    vim.notify('IntelliJ LSP: call hierarchy direction must be incoming or outgoing', vim.log.levels.ERROR)
  end
end

--- Buffer-local keymaps for the hierarchies and the symbol search.
---
--- Under the configured prefix (`<leader>` unless `keymaps.prefix` says otherwise), like `<leader>rr`:
--- there is no built-in mapping to shadow here, so a bare two-letter sequence would claim space in the
--- user's own namespace. The letters follow the feature: `t` type hierarchy, `c` call hierarchy,
--- `w` workspace.
--- @param client vim.lsp.Client
--- @param bufnr integer
--- @param cfg table
function M.setup_keymaps(client, bufnr, cfg)
  local prefix = require('intellij-lsp.keymaps').prefix(cfg)
  if not prefix then return end
  local function map(suffix, rhs, desc)
    vim.keymap.set('n', prefix .. suffix, rhs, { buffer = bufnr, desc = 'IntelliJ: ' .. desc })
  end

  if client:supports_method('textDocument/prepareTypeHierarchy') then
    map('ts', function() M.type_hierarchy('subtypes') end, 'type hierarchy, subtypes')
    map('tu', function() M.type_hierarchy('supertypes') end, 'type hierarchy, supertypes')
  end
  if client:supports_method('textDocument/prepareCallHierarchy') then
    map('ci', function() M.call_hierarchy('incoming') end, 'call hierarchy, incoming calls')
    map('co', function() M.call_hierarchy('outgoing') end, 'call hierarchy, outgoing calls')
  end
  if client:supports_method('workspace/symbol') then
    map('ws', function() M.workspace_symbol() end, 'search workspace symbols')
  end
end

-- ---------------------------------------------------------------------------
-- Formatting
-- ---------------------------------------------------------------------------

--- Timeout for a synchronous format, as `format_on_save` has to be: BufWritePre cannot wait
--- asynchronously for the edit to land before the write goes ahead.
M.FORMAT_TIMEOUT_MS = 5000

--- Formats the buffer, or the given line range, with this server only.
---
--- `name` pins the request to our client: a buffer with a second formatter attached (an
--- efm-style tool, say) should not be formatted twice from a command that carries our name.
--- @param opts { bufnr: integer|nil, line1: integer|nil, line2: integer|nil, async: boolean|nil }
function M.format(opts)
  opts = opts or {}
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local range
  if opts.line1 and opts.line2 then
    range = {
      ['start'] = { opts.line1, 0 },
      ['end'] = { opts.line2, #(vim.api.nvim_buf_get_lines(bufnr, opts.line2 - 1, opts.line2, false)[1] or '') },
    }
  end
  vim.lsp.buf.format({
    bufnr = bufnr,
    name = CLIENT_NAME,
    range = range,
    async = opts.async,
    timeout_ms = M.FORMAT_TIMEOUT_MS,
  })
end

--- Formats the whole buffer on every write. Off by default: IntelliJ's formatter rewrites more than
--- the lines you touched, which is a surprise in a repository that does not already run it.
--- @param client vim.lsp.Client
--- @param bufnr integer
--- @param cfg table
function M.setup_format_on_save(client, bufnr, cfg)
  if cfg.format_on_save ~= true then return end
  if not client:supports_method('textDocument/formatting') then return end

  vim.api.nvim_create_autocmd('BufWritePre', {
    group = vim.api.nvim_create_augroup('IntellijLspFormatOnSave' .. bufnr, { clear = true }),
    buffer = bufnr,
    desc = 'IntelliJ: format before writing',
    callback = function()
      -- Synchronous on purpose: the write must see the formatted text. pcall so a slow or
      -- stopped server never blocks saving.
      pcall(M.format, { bufnr = bufnr, async = false })
    end,
  })
end

-- ---------------------------------------------------------------------------
-- Workspace symbols
-- ---------------------------------------------------------------------------

--- Searches classes, methods and fields across the project. With no query, prompts for one.
---
--- The server advertises `workDoneProgress` for this request, so a search over a large index shows
--- in the progress line without any work here.
--- @param query string|nil
function M.workspace_symbol(query)
  if query == nil or query == '' then
    vim.lsp.buf.workspace_symbol()
  else
    vim.lsp.buf.workspace_symbol(query)
  end
end

-- ---------------------------------------------------------------------------
-- Wiring
-- ---------------------------------------------------------------------------

--- Everything above that belongs to a buffer. Called from client.lua's `on_attach`.
--- @param client vim.lsp.Client
--- @param bufnr integer
--- @param cfg table
function M.on_attach(client, bufnr, cfg)
  M.setup_document_highlight(client, bufnr, cfg)
  M.setup_signature_help(client, bufnr, cfg)
  M.setup_keymaps(client, bufnr, cfg)
  M.setup_format_on_save(client, bufnr, cfg)
end

--- The user commands. Registered once from `setup()`, not per buffer: they are global by nature
--- and answer with "no server" rather than not existing when nothing is attached.
function M.register_commands()
  vim.api.nvim_create_user_command('IntellijLspTypeHierarchy', function(cmd)
    M.type_hierarchy(cmd.args)
  end, {
    nargs = '?',
    complete = function() return M.TYPE_HIERARCHY_KINDS end,
    desc = 'Type hierarchy of the symbol at the cursor: subtypes (default) or supertypes',
  })
  vim.api.nvim_create_user_command('IntellijLspCallHierarchy', function(cmd)
    M.call_hierarchy(cmd.args)
  end, {
    nargs = '?',
    complete = function() return M.CALL_HIERARCHY_KINDS end,
    desc = 'Call hierarchy of the method at the cursor: incoming (default) or outgoing',
  })
  vim.api.nvim_create_user_command('IntellijLspFormat', function(cmd)
    if cmd.range > 0 then
      M.format({ line1 = cmd.line1, line2 = cmd.line2 })
    else
      M.format({})
    end
  end, {
    range = true,
    desc = 'Format the buffer, or the given range, with the IntelliJ formatter',
  })
  vim.api.nvim_create_user_command('IntellijLspSymbols', function(cmd)
    M.workspace_symbol(cmd.args)
  end, {
    nargs = '?',
    desc = 'Search workspace symbols (classes, methods, fields); prompts without a query',
  })
end

return M
