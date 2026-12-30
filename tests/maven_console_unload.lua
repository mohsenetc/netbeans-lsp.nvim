--- Real maven.nvim console unload regression: one active command and one parked
--- command; closing the console cancels both, calls each pending callback once,
--- and never spawns the parked command.
---
--- Run through tests/package_smoke.sh with NB_LSP_MAVEN_NVIM/NB_LSP_NUI_NVIM set.

local failures = 0
local checks = 0

local function check(name, got, want)
  checks = checks + 1
  if got ~= want then
    failures = failures + 1
    io.stdout:write(('FAIL %s: got %s want %s\n'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

local function read_text(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return text
end

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
end

local function write_executable(path, lines)
  write_file(path, lines)
  vim.fn.setfperm(path, 'rwxr-xr-x')
end

local function count_state(states, target)
  local count = 0
  for _, state in ipairs(states) do
    if state == target then
      count = count + 1
    end
  end
  return count
end

local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
root = vim.uv.fs_realpath(root) or root
vim.env.HOME = vim.fs.joinpath(root, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.XDG_DATA_HOME = vim.fs.joinpath(root, 'data')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(root, 'cache')
vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(root, 'config')
vim.env.JAVA_HOME = nil
vim.env.MAVEN_ARGS = nil
vim.env.MAVEN_BASEDIR = nil

vim.opt.rtp:prepend(vim.env.NB_LSP_REPO)
vim.opt.rtp:prepend(vim.env.NB_LSP_NUI_NVIM)
vim.opt.rtp:prepend(vim.env.NB_LSP_MAVEN_NVIM)

local project = vim.fs.joinpath(root, 'project')
write_file(vim.fs.joinpath(project, 'pom.xml'), {
  '<project><modelVersion>4.0.0</modelVersion></project>',
})
local java_file = vim.fs.joinpath(project, 'src', 'Main.java')
write_file(java_file, { 'class Main {}' })
local marker = vim.fs.joinpath(root, 'marker.txt')
write_executable(vim.fs.joinpath(project, 'mvnw'), {
  '#!/bin/sh',
  "printf '%s\\n' \"$*\" >> '" .. marker .. "'",
  'case "$*" in',
  '  *slow*) exec sleep 5 ;;',
  'esac',
  'exit 0',
})
local jdk = vim.fs.joinpath(root, 'jdk')
write_file(vim.fs.joinpath(jdk, 'release'), {
  'JAVA_VERSION="21.0.9"',
  'IMPLEMENTOR="Temurin"',
})
write_executable(vim.fs.joinpath(jdk, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })

require('maven').setup({})
local plugin = require('netbeans_lsp')
plugin.setup({
  profile = 'full',
  launcher = '/bin/sh',
  jdk_home = jdk,
  progress = false,
  jdk = { scan_system = false, toolchains = false },
})
require('netbeans_lsp.activation').set_trust(project, true)

local console = require('maven.utils.console')
local pom_arg = '--file=' .. vim.fs.joinpath(project, 'pom.xml')
local first_states = {}
local second_states = {}
console.execute_command('mvn', { pom_arg, 'slow' }, true, function(state)
  first_states[#first_states + 1] = state
end)
local started = vim.wait(5000, function()
  local text = read_text(marker) or ''
  return text:find('slow', 1, true) ~= nil
end, 25)
check('real console active command started', started, true)
console.execute_command('mvn', { pom_arg, 'second' }, true, function(state)
  second_states[#second_states + 1] = state
end)
check('real console parked command pending', second_states[1], 'PENDING')

local console_buf
for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_buf_is_valid(bufnr) then
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name:find('maven://MavenConsole', 1, true) then
      console_buf = bufnr
    end
  end
end
check('real console buffer exists', type(console_buf), 'number')
if console_buf then
  vim.api.nvim_buf_delete(console_buf, { force = true })
end

local finished = vim.wait(5000, function()
  return first_states[#first_states] == 'FAILED' and second_states[#second_states] == 'FAILED'
end, 25)
check('real console both commands failed after unload', finished, true)
check('real console active callback failed once', count_state(first_states, 'FAILED'), 1)
check('real console parked callback failed once', count_state(second_states, 'FAILED'), 1)
vim.wait(150, function()
  return false
end, 20)
local marker_text = read_text(marker) or ''
check('real console parked command never spawned', marker_text:find('second', 1, true), nil)

vim.fn.delete(root, 'rf')
if failures == 0 then
  io.stdout:write(('MAVEN CONSOLE UNLOAD PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d console unload checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
