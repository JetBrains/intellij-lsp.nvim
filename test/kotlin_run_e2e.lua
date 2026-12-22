-- End-to-end: `<leader>rr` and `:IntellijLspDebug` on Kotlin mains, against a real server (NVIMLSP-29).
--
--   IJLS_SERVER=<bundle>/bin/intellij-server IJLS_DAP=<nvim-dap checkout> \
--     nvim --headless -u NONE -l test/kotlin_run_e2e.lua [maven|gradle]
--
-- Creates its own throwaway project, so it is safe to run repeatedly. Needs `mvn` or `gradle` on
-- PATH, and the Kotlin 2.4.0 Maven plugin or the 2.2.21 Gradle plugin reachable (the local
-- repository or Maven Central). A top-level `main` has no class in the symbol tree: what launches it
-- is the file's class (`MainKt`), which only its Run lens names.
-- Absolute: the script `:cd`s into the project, which would strand a relative runtimepath entry.
vim.opt.runtimepath:prepend(vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'))))
vim.opt.runtimepath:prepend(assert(vim.env.IJLS_DAP, 'IJLS_DAP not set (path to an nvim-dap checkout)'))
vim.cmd('filetype plugin indent on')
vim.cmd('syntax off')

local SERVER = assert(vim.env.IJLS_SERVER, 'IJLS_SERVER not set')
local TOOL = _G.arg and _G.arg[1] or 'maven'
assert(TOOL == 'maven' or TOOL == 'gradle', 'tool must be maven or gradle')

local root = vim.fn.tempname() .. '-ktrun-' .. TOOL
local SRC = root .. '/src/main/kotlin/com/example'
vim.fn.mkdir(SRC, 'p')
if TOOL == 'maven' then
  vim.fn.writefile({
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<project xmlns="http://maven.apache.org/POM/4.0.0">',
    '  <modelVersion>4.0.0</modelVersion>',
    '  <groupId>com.example</groupId>',
    '  <artifactId>ijktrun</artifactId>',
    '  <version>1.0-SNAPSHOT</version>',
    '  <properties>',
    '    <kotlin.version>2.4.0</kotlin.version>',
    '    <kotlin.compiler.jvmTarget>17</kotlin.compiler.jvmTarget>',
    '    <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>',
    '  </properties>',
    '  <dependencies>',
    '    <dependency>',
    '      <groupId>org.jetbrains.kotlin</groupId>',
    '      <artifactId>kotlin-stdlib</artifactId>',
    '      <version>${kotlin.version}</version>',
    '    </dependency>',
    '  </dependencies>',
    '  <build>',
    '    <sourceDirectory>src/main/kotlin</sourceDirectory>',
    '    <plugins>',
    '      <plugin>',
    '        <groupId>org.jetbrains.kotlin</groupId>',
    '        <artifactId>kotlin-maven-plugin</artifactId>',
    '        <version>${kotlin.version}</version>',
    '        <executions>',
    '          <execution><id>compile</id><phase>compile</phase><goals><goal>compile</goal></goals></execution>',
    '        </executions>',
    '      </plugin>',
    '    </plugins>',
    '  </build>',
    '</project>',
  }, root .. '/pom.xml')
else
  vim.fn.writefile({ 'rootProject.name = "ijktrun"' }, root .. '/settings.gradle.kts')
  vim.fn.writefile({
    'plugins { kotlin("jvm") version "2.2.21" }',
    'repositories { mavenCentral() }',
    'kotlin { compilerOptions { jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17 } }',
    'tasks.withType<JavaCompile> { options.release = 17 }',
  }, root .. '/build.gradle.kts')
end
local FILES = {
  ['Main.kt'] = {
    'package com.example', --  1
    '',
    'fun main() {', --  3
    '    println("hello from top-level main")', --  4
    '}',
    '',
    'fun helper(): Int = 1', --  7
  },
  ['Named.kt'] = {
    '@file:JvmName("Launcher")',
    'package com.example',
    '',
    'fun main(args: Array<String>) {', --  4
    '    println("hello from Launcher")', --  5
    '}',
  },
  ['Mixed.kt'] = {
    'package com.example',
    '',
    'class Box(val n: Int) {', --  3
    '    fun twice() = n * 2', --  4
    '}',
    '',
    'fun main() {', --  7
    '    println("hello from mixed " + Box(21).twice())', --  8
    '}',
  },
  ['App.kt'] = {
    'package com.example',
    '',
    'object App {',
    '    @JvmStatic',
    '    fun main(args: Array<String>) {', --  5
    '        println("hello from object main")', --  6
    '    }',
    '}',
  },
  ['Comp.kt'] = {
    'package com.example',
    '',
    'class Comp {',
    '    fun other() = 0', --  4
    '    companion object {',
    '        @JvmStatic',
    '        fun main(args: Array<String>) {', --  7
    '            println("hello from companion main")', --  8
    '        }',
    '    }',
    '}',
  },
}
for name, lines in pairs(FILES) do vim.fn.writefile(lines, SRC .. '/' .. name) end

local PROJECT = vim.uv.fs_realpath(root)
local function path(name) return PROJECT .. '/src/main/kotlin/com/example/' .. name end

local failures = 0
local function check(name, cond, detail)
  if cond then
    print('ok   ' .. name)
  else
    failures = failures + 1
    print('FAIL ' .. name .. (detail and ('  -> ' .. tostring(detail)) or ''))
  end
end

local notes = {}
local real_notify = vim.notify
vim.notify = function(msg, level, opts)
  notes[#notes + 1] = msg
  return real_notify(msg, level, opts)
end

require('intellij-lsp').setup({
  server_path = SERVER,
  accept_eula = true,
  region = 'europe',
  data_sharing = 'none',
  build_tool = TOOL,
})
vim.cmd('cd ' .. PROJECT)

local output = require('intellij-lsp.output')
local dap = require('dap')

vim.cmd('edit ' .. path('Main.kt'))
local client
vim.wait(120000, function()
  client = vim.lsp.get_clients({ name = require('intellij-lsp.client').NAME })[1]
  return client ~= nil and client.initialized
end, 200)
check('client attached', client ~= nil)
if not client then vim.cmd('cq!') end
check('import and indexing finished',
  vim.wait(900000, function() return require('intellij-lsp.progress').is_ready(client.id) end, 1000))

local terminated, exit_code = 0, nil
dap.listeners.after.event_exited['kotlin_run_e2e'] = function(_, body) exit_code = body and body.exitCode end
dap.listeners.after.event_terminated['kotlin_run_e2e'] = function() terminated = terminated + 1 end

local function panel_text()
  output._flush()
  return table.concat(vim.api.nvim_buf_get_lines(output.buf(), 0, -1, false), '\n')
end

--- Presses `suffix` under the keymap prefix (or runs the command `suffix` names, `:Cmd`) at
--- (row, col) of `name`, from an editor window, and waits for the launch to end or for a message
--- saying why there is none.
local function press(suffix, name, row, col)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) ~= output.buf() and vim.api.nvim_win_get_config(win).relative == '' then
      vim.api.nvim_set_current_win(win)
      break
    end
  end
  vim.cmd('edit ' .. path(name))
  vim.api.nvim_win_set_cursor(0, { row, col })
  notes, terminated, exit_code = {}, 0, nil
  output._reset()
  if suffix:sub(1, 1) == ':' then
    vim.cmd(suffix:sub(2))
  else
    local map = vim.fn.maparg('<leader>' .. suffix, 'n', false, true)
    if not (map and map.callback) then return false end
    map.callback()
  end
  return vim.wait(600000, function()
    return terminated > 0 or vim.iter(notes):any(function(n) return n:find('encloses', 1, true) ~= nil end)
  end, 200)
end

local function run(what, name, row, col, expect)
  local ended = press('rr', name, row, col) and terminated > 0
  local panel = panel_text()
  check(what, ended and exit_code == 0 and panel:find(expect, 1, true) ~= nil,
    vim.inspect(notes) .. ' exit ' .. tostring(exit_code) .. '\n' .. panel:sub(-1500))
end

run('top-level main, cursor on its declaration', 'Main.kt', 3, 4, 'hello from top-level main')
run('top-level main, cursor in its body', 'Main.kt', 4, 8, 'hello from top-level main')
run('another top-level function: the file\'s main', 'Main.kt', 7, 4, 'hello from top-level main')
run('@file:JvmName: launched under that name', 'Named.kt', 5, 8, 'hello from Launcher')
run('top-level main next to a class', 'Mixed.kt', 8, 8, 'hello from mixed 42')
run('in a class with no main: the file\'s main', 'Mixed.kt', 4, 8, 'hello from mixed 42')
run('main in an object', 'App.kt', 6, 8, 'hello from object main')
run('@JvmStatic main in a companion', 'Comp.kt', 8, 12, 'hello from companion main')
run('elsewhere in the class with that companion', 'Comp.kt', 4, 8, 'hello from companion main')

-- `:IntellijLspDebug` with a breakpoint in a top-level main: the debugger stops there, then it ends.
local stopped_at = nil
dap.listeners.after.event_stopped['kotlin_run_e2e'] = function(session)
  vim.defer_fn(function()
    vim.wait(10000, function() return session.current_frame ~= nil end, 20)
    stopped_at = session.current_frame and session.current_frame.line or -1
    dap.continue()
  end, 500)
end
vim.cmd('edit ' .. path('Main.kt'))
vim.api.nvim_win_set_cursor(0, { 4, 8 })
dap.toggle_breakpoint()
local ended = press(':IntellijLspDebug', 'Main.kt', 4, 8) and terminated > 0
check('debug top-level main: stops on the breakpoint in it', ended and stopped_at == 4,
  tostring(stopped_at) .. ' ' .. vim.inspect(notes))
check('debug top-level main: then runs to the end', panel_text():find('hello from top-level main', 1, true) ~= nil,
  panel_text():sub(-1500))
dap.clear_breakpoints()
dap.listeners.after.event_stopped['kotlin_run_e2e'] = nil

print(failures == 0 and '\nALL KOTLIN RUN E2E CHECKS PASSED' or ('\n' .. failures .. ' KOTLIN RUN E2E CHECK(S) FAILED'))
vim.cmd(failures == 0 and 'qa!' or 'cq!')
