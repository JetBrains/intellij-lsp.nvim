-- Completion acceptance end-to-end: what lands in the buffer when a Kotlin item (NVIMLSP-12) or a
-- Java item (NVIMLSP-16) is accepted with Enter, through Neovim's own completion path.
--
--   IJLS_SERVER=<bundle>/bin/intellij-server [NVIM_BIN=<another nvim>] [RUNS=2] \
--     nvim --headless -u NONE -l test/completion_accept_e2e.lua
--
-- Drives a second headless Neovim over RPC, because keys queued from a `-l` script are not
-- processed by its own loop. NVIM_BIN picks the Neovim that is driven, so the check can run on 0.11
-- whatever runs the driver. For Kotlin, 0.11 is the version worth running it on: it reads only
-- `textEdit.range` to place the menu, and the server sends Kotlin items as insert/replace edits, so
-- the empty word was placed at the start of `greet` and accepting it deleted `greet` before the
-- server's command inserted `greeter` at the remembered spot. The line vanished and `greeter` landed
-- on the line above. The Java checks are worth running on both: each failed them in its own way.
-- The last checks restart the server and type in both files again (NVIMLSP-19), which only 0.11
-- failed.
--
-- Same layout as kotlin_e2e.lua: Kotlin sources under src/main/java, so a bare pom resolves them.
-- Absolute: the driven Neovim runs in the project directory, where a relative path finds nothing.
local PLUGIN = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')))
local SERVER = assert(vim.env.IJLS_SERVER, 'IJLS_SERVER not set')
local RUNS = tonumber(vim.env.RUNS or '2')

local root = vim.fn.tempname() .. '-accept'
vim.fn.mkdir(root .. '/src/main/java/com/example', 'p')
vim.fn.writefile({
  '<?xml version="1.0" encoding="UTF-8"?>',
  '<project xmlns="http://maven.apache.org/POM/4.0.0">',
  '  <modelVersion>4.0.0</modelVersion>',
  '  <groupId>com.example</groupId>',
  '  <artifactId>ijaccept</artifactId>',
  '  <version>1.0-SNAPSHOT</version>',
  '  <properties>',
  '    <maven.compiler.source>17</maven.compiler.source>',
  '    <maven.compiler.target>17</maven.compiler.target>',
  '  </properties>',
  '</project>',
}, root .. '/pom.xml')
vim.fn.writefile({ 'root = true', '', '[*]', 'indent_style = space', 'indent_size = 4' }, root .. '/.editorconfig')
vim.fn.writefile({
  'package com.example',
  '',
  'class KotlinGreeter {',
  '    fun greet(name: String): String = "Hello, $name!"',
  '}',
}, root .. '/src/main/java/com/example/KotlinGreeter.kt')
vim.fn.writefile({
  'package com.example',
  '',
  'fun main() {',
  '    val greeter = KotlinGreeter()',
  '    val message = greeter.greet("Kotlin")',
  '    println(message)',
  '}',
}, root .. '/src/main/java/com/example/Main.kt')
-- The class from NVIMLSP-16, with a list for the `for` postfix template.
vim.fn.mkdir(root .. '/src/main/java/smoke', 'p')
vim.fn.writefile({
  'package smoke;',
  '',
  'public class MinRepro {',
  '    private final String prefix = "Item: ";',
  '',
  '    void scratch() {',
  '    }',
  '',
  '    private final java.util.List<String> names = java.util.List.of();',
  '}',
}, root .. '/src/main/java/smoke/MinRepro.java')
local PROJECT = vim.uv.fs_realpath(root)

local failures = 0
local function check(name, cond, detail)
  if cond then print('ok   ' .. name)
  else failures = failures + 1; print('FAIL ' .. name .. (detail and ('  -> ' .. tostring(detail)) or '')) end
end

local child_init = vim.fn.tempname() .. '-accept-init.lua'
vim.fn.writefile(vim.split(([[
vim.opt.runtimepath:prepend(%q)
vim.cmd('filetype plugin indent on')
require('intellij-lsp').setup({
  server_path = vim.env.IJLS_SERVER, accept_eula = true, region = 'europe', data_sharing = 'none',
  build_tool = 'maven',
})
]]):format(PLUGIN), '\n'), child_init)

-- The driver's own VIMRUNTIME would make a driven Neovim of another version load the wrong runtime.
local env = vim.fn.environ()
env.VIMRUNTIME, env.VIM, env.NVIM = nil, nil, nil
env.IJLS_SERVER = SERVER
local sock = vim.fn.tempname() .. '.sock'
local job = vim.fn.jobstart({ vim.env.NVIM_BIN or 'nvim', '--headless', '--listen', sock, '-u', child_init,
  PROJECT .. '/src/main/java/com/example/Main.kt' }, {
  cwd = PROJECT, env = env, clear_env = true, on_stdout = function() end, on_stderr = function() end,
})
assert(job > 0, 'could not start the driven Neovim')

local chan
vim.wait(20000, function()
  local ok, c = pcall(vim.fn.sockconnect, 'pipe', sock, { rpc = true })
  if ok and c > 0 then chan = c end
  return chan ~= nil
end, 200)
assert(chan, 'could not connect to the driven Neovim')
local function rpc(method, ...) return vim.rpcrequest(chan, method, ...) end
local function lua(code, ...) return rpc('nvim_exec_lua', code, { ... }) end
local function finish()
  print('')
  print(failures == 0 and 'ALL COMPLETION ACCEPT CHECKS PASSED' or (failures .. ' COMPLETION ACCEPT CHECK(S) FAILED'))
  pcall(rpc, 'nvim_command', 'qa!')
  vim.fn.jobstop(job)
  vim.cmd(failures == 0 and 'qa!' or 'cq!')
end

print('driven: ' .. lua('return tostring(vim.version())'))
check('client attached', vim.wait(120000, function()
  return lua('return #vim.lsp.get_clients({ name = "intellij" }) > 0')
end, 500), lua('return vim.fn.execute("messages")'))
if failures > 0 then finish() end
check('server ready', vim.wait(900000, function()
  return lua([[
    local c = vim.lsp.get_clients({ name = 'intellij' })[1]
    return c ~= nil and require('intellij-lsp.progress').is_ready(c.id)
  ]])
end, 1000))
if failures > 0 then finish() end
vim.wait(3000)

-- 1-based line 6 is `    println(message)`; `o` opens the indented line 7 below it.
for run = 1, RUNS do
  lua('vim.cmd("edit!")')
  vim.wait(1000)
  lua('vim.api.nvim_win_set_cursor(0, { 6, 0 })')
  rpc('nvim_input', 'o')
  vim.wait(200)
  for c in ('greet'):gmatch('.') do
    rpc('nvim_input', c)
    vim.wait(125)
  end
  local menu = vim.wait(15000, function() return lua('return vim.fn.pumvisible() == 1') end, 20)
  check(('run %d: the menu opens on `greet`'):format(run), menu)
  if menu then
    vim.wait(500)
    rpc('nvim_input', '<CR>')
    vim.wait(5000, function() return lua('return vim.api.nvim_buf_get_lines(0, 6, 7, false)[1]') == '    greeter' end, 50)
    vim.wait(500)
    local lines = lua('return vim.api.nvim_buf_get_lines(0, 5, 8, false)')
    local cursor = lua('return vim.api.nvim_win_get_cursor(0)')
    check(('run %d: the line above is untouched'):format(run), lines[1] == '    println(message)', vim.inspect(lines))
    check(('run %d: the new line is the indented completion'):format(run), lines[2] == '    greeter', vim.inspect(lines))
    check(('run %d: the brace stays below'):format(run), lines[3] == '}', vim.inspect(lines))
    check(('run %d: the cursor follows the word'):format(run), cursor[1] == 7 and cursor[2] == 11, vim.inspect(cursor))
    check(('run %d: still in Insert mode'):format(run), lua('return vim.api.nvim_get_mode().mode') == 'i')
  end
  rpc('nvim_input', '<Esc>')
  vim.wait(500)
end
lua('vim.cmd("edit!")')

-- NVIMLSP-16, typed at three characters a second as reported. Neovim filtered a complete list as
-- the rest was typed and ranked it by its own fuzzy score: 0.11 inserted FastStringBuffer for
-- StringBu, and 0.12 wrapped String p2 = prefix in the `try` postfix template for .tr. Keeping
-- the server's order of that list instead gave forEach for names.for, hence the last two checks.
lua('vim.cmd.edit(...)', PROJECT .. '/src/main/java/smoke/MinRepro.java')
check('client attached to the Java file', vim.wait(60000, function()
  return lua('return #vim.lsp.get_clients({ bufnr = 0, name = "intellij" }) > 0')
end, 200))
vim.wait(3000)

local function type_slowly(text, ms)
  for c in text:gmatch('.') do
    rpc('nvim_input', c)
    vim.wait(ms or 333)
  end
end
-- 1-based line 6 is `    void scratch() {`; `o` opens the indented line 7 inside it.
local function open_line()
  lua('vim.cmd("edit!")')
  vim.wait(1000)
  lua('vim.api.nvim_win_set_cursor(0, { 6, 0 })')
  rpc('nvim_input', 'o')
  vim.wait(200)
end
local function buffer() return lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)') end

for run = 1, RUNS do
  open_line()
  type_slowly('StringBu')
  vim.wait(4000)
  check(('run %d: the menu is open on `StringBu`'):format(run), lua('return vim.fn.pumvisible() == 1'))
  rpc('nvim_input', '<CR>')
  vim.wait(2000)
  local lines = buffer()
  check(('run %d: Enter after `StringBu` inserts a StringBu class'):format(run),
    #lines == 11 and lines[7]:match('^%s+StringBu%a+$') ~= nil, vim.inspect(lines))
  rpc('nvim_input', '<Esc>')
  vim.wait(500)

  open_line()
  type_slowly('String p2 = prefix')
  vim.wait(2000)
  type_slowly('.tr')
  vim.wait(4000)
  check(('run %d: the menu is open on `prefix.tr`'):format(run), lua('return vim.fn.pumvisible() == 1'))
  rpc('nvim_input', '<CR>')
  vim.wait(2000)
  lines = buffer()
  check(('run %d: Enter after `prefix.tr` calls a method on prefix'):format(run),
    #lines == 11 and lines[7]:match('^%s+String p2 = prefix%.%a+%(') ~= nil, vim.inspect(lines))
  rpc('nvim_input', '<Esc>')
  vim.wait(500)

  -- From the issue's comment: at 300 ms a key, 0.11 kept the items of every earlier reply, and the
  -- menu listed java.util.ArrayList once per reply that had it.
  open_line()
  type_slowly('ArrayList', 300)
  vim.wait(3000)
  local count = lua([[
    local n = 0
    for _, item in ipairs(vim.fn.complete_info({ 'items' }).items) do
      local edits = vim.tbl_get(item, 'user_data', 'nvim', 'lsp', 'completion_item', 'additionalTextEdits')
      if item.word == 'ArrayList' and vim.inspect(edits or {}):find('import java.util.ArrayList;', 1, true) then
        n = n + 1
      end
    end
    return n
  ]])
  check(('run %d: the menu lists java.util.ArrayList once'):format(run), count == 1, count)
  rpc('nvim_input', '<Esc>')
  vim.wait(500)

  open_line()
  type_slowly('names')
  vim.wait(1500)
  type_slowly('.for')
  vim.wait(3000)
  rpc('nvim_input', '<CR>')
  vim.wait(2000)
  lines = buffer()
  check(('run %d: Enter after `names.for` expands the for template'):format(run),
    lines[7]:match('^%s+for %(String %a+ : names%) {$') ~= nil, vim.inspect(lines))
  rpc('nvim_input', '<Esc>')
  vim.wait(500)

  -- Asking again on every key must not open a menu after `(`, `)` or `;` for Enter to accept.
  open_line()
  type_slowly('String p2 = prefix.trim();')
  vim.wait(2500)
  rpc('nvim_input', '<CR>')
  vim.wait(1500)
  lines = buffer()
  check(('run %d: Enter after a typed statement opens a line'):format(run),
    #lines == 12 and lines[7] == '        String p2 = prefix.trim();' and lines[8]:match('^%s*$') ~= nil, vim.inspect(lines))
  rpc('nvim_input', '<Esc>')
  vim.wait(500)
end

-- NVIMLSP-20: the menu's columns. The server tells the overloads of LocalDate.now apart only in
-- labelDetails, which 0.11 did not show, so each language listed three identical rows of now. It
-- sends no kind for a Kotlin call into Java or for a live template, which both versions showed as
-- Unknown. Accepting must insert what it did before.
local function menu_rows()
  return lua('return vim.tbl_map(function(i) return { i.abbr, i.kind, i.menu } end, vim.fn.complete_info({ "items" }).items)')
end
local function wait_rows(n)
  local rows = {}
  vim.wait(15000, function() rows = menu_rows(); return #rows == n end, 100)
  return rows
end
local function sorted(rows)
  local copy = vim.deepcopy(rows)
  table.sort(copy, function(a, b) return a[1] < b[1] end)
  return copy
end

open_line()
type_slowly('java.time.LocalDate.no', 150)
local rows = wait_rows(3)
check('menu: Java now overloads show their parameters, kind and type', vim.deep_equal(sorted(rows), {
  { 'now()', 'Method', 'LocalDate' }, { 'now(Clock clock)', 'Method', 'LocalDate' }, { 'now(ZoneId zone)', 'Method', 'LocalDate' },
}), vim.inspect(rows))
rpc('nvim_input', '<CR>')
vim.wait(2000)
local lines = buffer()
check('menu: Enter after `java.time.LocalDate.no` still inserts now(',
  lines[7]:match('^%s+java%.time%.LocalDate%.now%(') ~= nil, vim.inspect(lines))
rpc('nvim_input', '<Esc>')
vim.wait(500)

open_line()
type_slowly('sout', 150)
vim.wait(15000, function() return (menu_rows()[1] or {})[1] == 'sout' end, 100)
rows = menu_rows()
check('menu: Java sout shows its description and no Unknown',
  vim.deep_equal(rows[1], { 'sout', '', 'Prints a string to System.out' }), vim.inspect(rows))
rpc('nvim_input', '<CR>')
vim.wait(2000)
lines = buffer()
check('menu: Enter after `sout` still expands the template', lines[7] == '        System.out.println();', vim.inspect(lines))
rpc('nvim_input', '<Esc>')
vim.wait(500)

local KOTLIN_MAIN = PROJECT .. '/src/main/java/com/example/Main.kt'
lua('vim.cmd.buffer(vim.fn.bufnr(...))', KOTLIN_MAIN)
lua('vim.cmd("edit!")')
vim.wait(1000)
lua('vim.api.nvim_win_set_cursor(0, { 6, 0 })')
rpc('nvim_input', 'o')
vim.wait(200)
type_slowly('val date = java.time.LocalDate.no', 100)
rows = wait_rows(3)
check('menu: Kotlin now overloads show their parameters and type, and no Unknown', vim.deep_equal(sorted(rows), {
  { 'now()', '', 'LocalDate!' }, { 'now(clock: Clock!)', '', 'LocalDate!' }, { 'now(zone: ZoneId!)', '', 'LocalDate!' },
}), vim.inspect(rows))
rpc('nvim_input', '<CR>')
vim.wait(5000, function()
  return (lua('return vim.api.nvim_buf_get_lines(0, 6, 7, false)[1]') or ''):find('now(', 1, true) ~= nil
end, 50)
lines = lua('return vim.api.nvim_buf_get_lines(0, 5, 8, false)')
check('menu: Enter after Kotlin `LocalDate.no` still inserts now(',
  lines[1] == '    println(message)' and lines[2]:match('^    val date = java%.time%.LocalDate%.now%(') ~= nil
  and lines[3] == '}', vim.inspect(lines))
rpc('nvim_input', '<Esc>')
vim.wait(500)

-- NVIMLSP-40: typed quickly, a request made in the word was answered, or asked again, once the
-- space was in, and a menu of everything in scope (`DEFAULT_BUFFER_SIZE`, `Char`, `main`) opened.
-- Watched for the whole wait, as a slow reply can open it late, and only counted when the typing
-- asked for completion at all.
lua([[
  _G._nvimlsp40_asked = 0
  vim.api.nvim_create_autocmd('LspRequest', { callback = function(ev)
    local r = ev.data.request
    if r.method == 'textDocument/completion' and r.type == 'pending' then _G._nvimlsp40_asked = _G._nvimlsp40_asked + 1 end
  end })
]])
for _, text in ipairs({ 'val date = ', 'for ' }) do
  lua('vim.cmd("edit!")')
  vim.wait(1000)
  lua('vim.api.nvim_win_set_cursor(0, { 6, 0 })')
  rpc('nvim_input', 'o')
  vim.wait(200)
  lua('_G._nvimlsp40_asked = 0')
  for c in text:gmatch('.') do
    rpc('nvim_input', c == ' ' and '<Space>' or c)
    vim.wait(60)
  end
  local menu = vim.wait(4000, function() return lua('return vim.fn.pumvisible()') == 1 end, 20)
  local after = lua('return { _G._nvimlsp40_asked, vim.api.nvim_get_current_line() }')
  check(('`%s` typed quickly asks for completion'):format(text), after[1] > 0 and after[2] == '    ' .. text,
    vim.inspect(after))
  check(('no menu after `%s` typed quickly'):format(text), not menu, lua('return vim.fn.complete_info({ "items" }).items[1]'))
  rpc('nvim_input', '<Esc>')
  vim.wait(500)
end
lua('vim.cmd("edit!")')
lua('vim.cmd.buffer(vim.fn.bufnr(...))', PROJECT .. '/src/main/java/smoke/MinRepro.java')
vim.wait(500)

-- NVIMLSP-19: after :IntellijLspRestart, 0.11 went on asking the stopped client of each buffer
-- that was open before it, and waited for its answer, so typing opened no menu there. No :e! from
-- here on: it detaches the buffer from every client, which hid the bug.
lua('vim.cmd("edit!")')
local old_id = lua('return vim.lsp.get_clients({ bufnr = 0, name = "intellij" })[1].id')
lua('vim.cmd("IntellijLspRestart")')
check('restart: a new client attached to the Java file', vim.wait(120000, function()
  return lua('local c = vim.lsp.get_clients({ bufnr = 0, name = "intellij" })[1]; return c ~= nil and c.id ~= ...', old_id)
end, 500))
check('restart: server ready again', vim.wait(900000, function()
  return lua([[
    local c = vim.lsp.get_clients({ bufnr = 0, name = 'intellij' })[1]
    return c ~= nil and c.id ~= ... and require('intellij-lsp.progress').is_ready(c.id)
  ]], old_id)
end, 1000))
vim.wait(3000)

local function menu_after_restart(file, row, text)
  lua('vim.cmd.buffer(vim.fn.bufnr(...))', file)
  vim.wait(500)
  lua('vim.api.nvim_win_set_cursor(0, { ' .. row .. ', 0 })')
  rpc('nvim_input', 'o')
  vim.wait(200)
  type_slowly(text, 150)
  local menu = vim.wait(15000, function() return lua('return vim.fn.pumvisible() == 1') end, 20)
  rpc('nvim_input', '<Esc>u')
  vim.wait(500)
  return menu
end
check('restart: typing prefix. opens the menu in the Java file',
  menu_after_restart(PROJECT .. '/src/main/java/smoke/MinRepro.java', 6, 'prefix.'))
check('restart: typing greeter. opens the menu in the Kotlin file',
  menu_after_restart(PROJECT .. '/src/main/java/com/example/Main.kt', 6, 'greeter.'))

finish()
