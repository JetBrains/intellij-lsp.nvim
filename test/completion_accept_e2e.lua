-- Completion acceptance end-to-end: what lands in the buffer when a Kotlin item is accepted with
-- Enter, through Neovim's own completion path (NVIMLSP-12).
--
--   IJLS_SERVER=<bundle>/bin/intellij-server [NVIM_BIN=<another nvim>] [RUNS=2] \
--     nvim --headless -u NONE -l test/completion_accept_e2e.lua
--
-- Drives a second headless Neovim over RPC, because keys queued from a `-l` script are not
-- processed by its own loop. NVIM_BIN picks the Neovim that is driven, so the check can run on 0.11
-- whatever runs the driver. 0.11 is the version worth running it on: it reads only `textEdit.range`
-- to place the menu, and the server sends Kotlin items as insert/replace edits, so the empty word
-- was placed at the start of `greet` and accepting it deleted `greet` before the server's command
-- inserted `greeter` at the remembered spot. The line vanished and `greeter` landed on the line above.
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
finish()
