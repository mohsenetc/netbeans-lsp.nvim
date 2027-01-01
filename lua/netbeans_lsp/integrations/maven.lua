--- Maven integration for oclay1st/maven.nvim.
---
--- Keeps maven.nvim and user configuration/shortcuts intact while resolving
--- each invocation's project Maven wrapper (`mvnw`), JDK runtime, and fallback
--- executable (explicit config, existing installation, or plugin-managed
--- Apache Maven). The console hook creates a tiny per-resolution launcher under
--- Neovim's cache directory so JAVA_HOME is set only for the Maven process and
--- never mutates the user's global environment or project files.

local M = {}

local uv = vim.uv or vim.loop
local activation = require('netbeans_lsp.activation')
local config = require('netbeans_lsp.config')
local jdk = require('netbeans_lsp.jdk')
local root_mod = require('netbeans_lsp.root')
local state = require('netbeans_lsp.state')
local platform = require('netbeans_lsp.platform')

M.MANAGED_VERSION = '3.9.11'
M.MANAGED_URL = 'https://archive.apache.org/dist/maven/maven-3/3.9.11/binaries/apache-maven-3.9.11-bin.tar.gz'
M.MANAGED_SHA512 = 'bcfe4fe305c962ace56ac7b5fc7a08b87d5abd8b7e89027ab251069faebee516b0ded8961445d6d91ec1985dfe30f8153268843c89aa392733d1a3ec956c9978'

local active_cfg ---@type table|nil
local console_original ---@type function|nil
local console_wrapped ---@type function|nil
local console_job_active = false
local console_jobs = {}
local maven_prepared = false
local keymap_owned = {}

local function notify(text, level)
  vim.notify('NetBeans LSP: ' .. text, level or vim.log.levels.INFO)
end

local function notify_untrusted_root(root)
  notify(
    'project is not trusted: ' .. tostring(root) .. '. Run :NbTrust to allow importing it.',
    vim.log.levels.WARN
  )
end

local function invocation_trust_roots(invocation, cfg)
  local roots = {}
  local seen = {}
  local function add(path)
    if type(path) ~= 'string' or path == '' then
      return
    end
    local canonical = activation.canonical(path)
    if not seen[canonical] then
      seen[canonical] = true
      roots[#roots + 1] = canonical
    end
  end
  local project_root
  if invocation and type(invocation.project) == 'table' then
    add(invocation.project.root)
    if type(invocation.project.root) == 'string' and invocation.project.root ~= '' then
      project_root = activation.canonical(invocation.project.root)
    end
  end
  if invocation then
    add(invocation.root)
  end
  local function add_extra_owner(path)
    if type(path) ~= 'string' or path == '' then
      return
    end
    local owner = activation.canonical(path)
    local covered = project_root and root_mod.is_ancestor(project_root, owner)
    local explicitly_denied = activation.get_decision(owner, cfg) == false
    if not covered or explicitly_denied then
      add(owner)
    end
  end
  if invocation then
    add_extra_owner(invocation.pom_owner)
    add_extra_owner(invocation.pom_real_owner)
    add_extra_owner(invocation.wrapper_owner)
    add_extra_owner(invocation.wrapper_real_owner)
    add_extra_owner(invocation.config_owner)
    if type(invocation.config_real_owners) == 'table' then
      for _, owner in ipairs(invocation.config_real_owners) do
        add_extra_owner(owner)
      end
    end
  end
  return roots
end

local function first_untrusted_invocation_root(invocation, cfg)
  for _, root in ipairs(invocation_trust_roots(invocation, cfg)) do
    if activation.get_decision(root, cfg) ~= true then
      return root
    end
  end
  return nil
end

--- Gate Maven execution on the same project trust policy used for automatic
--- activation. Both the effective Maven build root, any checkout supplying an
--- inherited wrapper, and the owner of an alternate -f/--file POM must be
--- trusted before the build is launched or queued. Trust decisions are
--- revalidated immediately after prompts (revocation or failed trust-store
--- writes must not authorize dispatch). Returns false when trust was denied
--- synchronously; true when allowed or when an interactive prompt is pending.
local function gate_invocation_trust(invocation, cfg, on_trusted, on_denied)
  local roots = invocation_trust_roots(invocation, cfg)
  if #roots == 0 then
    on_trusted()
    return true
  end
  local synchronous = false
  local allowed = false
  activation.ensure_trusted_roots(roots, cfg, function(trusted)
    local allowed_now = false
    if trusted then
      local denied = first_untrusted_invocation_root(invocation, cfg)
      if denied then
        notify_untrusted_root(denied)
      else
        allowed_now = true
      end
    end
    synchronous = true
    allowed = allowed_now
    if allowed_now then
      on_trusted()
    elseif on_denied then
      on_denied()
    end
  end)
  if synchronous then
    return allowed
  end
  return true
end

local function is_file(path)
  local st = uv.fs_stat(path)
  return st ~= nil and st.type == 'file'
end

local function is_executable(path)
  return type(path) == 'string' and path ~= '' and vim.fn.executable(path) == 1
end

local function canonical(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local normalized = root_mod.abspath(vim.fn.expand(path))
  return uv.fs_realpath(normalized) or normalized
end

local function shell_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function maven_exe_name()
  return vim.fn.has('win32') == 1 and 'mvn.cmd' or 'mvn'
end

local function wrapper_name()
  return vim.fn.has('win32') == 1 and 'mvnw.cmd' or 'mvnw'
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

--- Resolve a Maven project root/POM from a file, directory, buffer or path.
--- Reuses root.lua's nested/independent and multi-module aggregator logic.
--- @param source integer|string|nil
--- @return table|nil { root, pom_xml, kind, info, wrapper?, wrapper_root? }
function M.resolve_project(source)
  if source == nil or source == '' then
    source = 0
  end
  local info = root_mod.resolve(source)
  local root = info and info.root
  if type(root) ~= 'string' or root == '' then
    return nil
  end
  root = canonical(root) or root
  local pom = vim.fs.joinpath(root, 'pom.xml')
  if info.kind ~= 'maven' and not is_file(pom) then
    return nil
  end
  if not is_file(pom) then
    return nil
  end
  local wrapper, wrapper_root = M.find_wrapper((info and info.nearest_build_dir) or root)
  return {
    root = root,
    pom_xml = pom,
    kind = info.kind or 'maven',
    info = info,
    wrapper = wrapper,
    wrapper_root = wrapper_root,
  }
end

--- List Maven module roots declared recursively by a project's POM files.
--- @param root string|nil
--- @return string[]
function M.modules(root)
  if type(root) ~= 'string' or root == '' then
    return {}
  end
  local out = {}
  local seen = { [canonical(root) or root] = true }
  local function visit(project_dir)
    local content = read_text(vim.fs.joinpath(project_dir, 'pom.xml'))
    if not content then
      return
    end
    content = content:gsub('<!%-%-.-%-%-->', '')
    local modules = {}
    for value in content:gmatch('<module%s*>(.-)</module>') do
      value = vim.trim(value)
      if value ~= '' and not value:find('%${', 1, true) then
        modules[#modules + 1] = root_mod.abspath(vim.fs.joinpath(project_dir, value))
      end
    end
    table.sort(modules)
    for _, module_dir in ipairs(modules) do
      local canonical_dir = canonical(module_dir) or module_dir
      if
        not seen[canonical_dir]
        and is_file(vim.fs.joinpath(module_dir, 'pom.xml'))
      then
        seen[canonical_dir] = true
        out[#out + 1] = module_dir
        visit(module_dir)
      end
    end
  end
  visit(canonical(root) or root)
  return out
end

--- Discover Maven projects at a directory and bounded nested subdirectories.
--- Multi-module and nested independent builds resolve to their effective
--- Maven roots via root.lua.
--- @param start_dir string|nil
--- @param opts table|nil { depth = integer }
--- @return table[] projects
function M.discover_projects(start_dir, opts)
  opts = opts or {}
  local base = start_dir or vim.uv.cwd()
  local abs = canonical(base) or root_mod.abspath(base)
  local st = uv.fs_stat(abs)
  if st and st.type ~= 'directory' then
    abs = vim.fs.dirname(abs)
  end
  local depth_limit = math.max(0, math.min(10, tonumber(opts.depth) or 5))
  local ignored = {
    ['.git'] = true,
    ['.gradle'] = true,
    ['.idea'] = true,
    ['node_modules'] = true,
    ['target'] = true,
    ['build'] = true,
    ['out'] = true,
    ['dist'] = true,
  }
  local projects = {}
  local seen = {}
  local function add(source)
    local project = M.resolve_project(source)
    if project and not seen[project.root] then
      seen[project.root] = true
      projects[#projects + 1] = project
    end
  end
  local queue = { { dir = abs, depth = 0 } }
  local index = 1
  while index <= #queue do
    local item = queue[index]
    index = index + 1
    if item.depth == 0 or is_file(vim.fs.joinpath(item.dir, 'pom.xml')) then
      add(item.dir)
    end
    if item.depth < depth_limit then
      local handle = uv.fs_scandir(item.dir)
      if handle then
        local children = {}
        while true do
          local name, kind = uv.fs_scandir_next(handle)
          if not name then
            break
          end
          if not name:match('^%.') and not ignored[name] then
            local child = vim.fs.joinpath(item.dir, name)
            local cst = uv.fs_stat(child)
            if kind == 'directory' or (cst and cst.type == 'directory') then
              children[#children + 1] = child
            end
          end
        end
        table.sort(children)
        for _, child in ipairs(children) do
          queue[#queue + 1] = { dir = child, depth = item.depth + 1 }
        end
      end
    end
  end
  table.sort(projects, function(a, b)
    return a.root < b.root
  end)
  return projects
end

--- Locate an executable Maven wrapper from a project root or ancestor,
--- stopping after a Git boundary so unrelated parent wrappers are ignored.
--- @param start string|integer|nil
--- @return string|nil wrapper_path
--- @return string|nil wrapper_root
function M.find_wrapper(start)
  if start == nil or start == '' then
    start = vim.uv.cwd()
  end
  local candidate_path = start
  if type(start) == 'number' then
    if vim.api.nvim_buf_is_valid(start) then
      candidate_path = vim.api.nvim_buf_get_name(start)
    else
      candidate_path = ''
    end
  end
  local root
  if type(candidate_path) == 'string' and candidate_path ~= '' then
    local abs = canonical(candidate_path) or root_mod.abspath(candidate_path)
    local st = uv.fs_stat(abs)
    root = st and st.type == 'directory' and abs or vim.fs.dirname(abs)
  else
    root = vim.uv.cwd()
  end
  local current = canonical(root) or root
  local name = wrapper_name()
  while current and current ~= '' do
    local candidate = vim.fs.joinpath(current, name)
    if is_executable(candidate) then
      return candidate, current
    end
    if uv.fs_stat(vim.fs.joinpath(current, '.git')) then
      break
    end
    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      break
    end
    current = parent
  end
  return nil, nil
end

local function version_sort_key(version)
  local parts = {}
  for value in tostring(version):gmatch('%d+') do
    parts[#parts + 1] = tonumber(value) or 0
  end
  return parts
end

local function version_greater(a, b)
  local ka, kb = version_sort_key(a), version_sort_key(b)
  for i = 1, math.max(#ka, #kb) do
    local left, right = ka[i] or 0, kb[i] or 0
    if left ~= right then
      return left > right
    end
  end
  return tostring(a) > tostring(b)
end

--- Locate a plugin-managed Apache Maven installation under data/maven.
--- @param opts table|nil { version = string }
--- @return table|nil { executable, path, version, source, managed }
function M.find_managed(opts)
  opts = opts or {}
  local paths = state.data_paths()
  local base = paths.maven
  if vim.fn.isdirectory(base) ~= 1 then
    return nil
  end
  local exe_name = maven_exe_name()
  local function candidate(dir, version)
    if type(dir) ~= 'string' or dir == '' then
      return nil
    end
    local exe = vim.fs.joinpath(dir, 'bin', exe_name)
    if is_file(exe) and is_executable(exe) then
      return {
        executable = exe,
        path = dir,
        root = dir,
        version = version or 'managed',
        source = 'managed (' .. tostring(version or 'managed') .. ')',
        managed = true,
      }
    end
    return nil
  end

  local manifest_ok, manifest = pcall(require, 'netbeans_lsp.manifest')
  local data = manifest_ok and type(manifest.load) == 'function' and manifest.load() or nil
  local maven = data and type(data.maven) == 'table' and data.maven or {}
  local requested = opts.version
  if requested == nil and type(maven.current) == 'string' and maven.current ~= '' then
    requested = maven.current
  end
  if requested ~= nil then
    requested = tostring(requested)
    local entry = type(maven.installed) == 'table' and maven.installed[requested] or nil
    if type(entry) == 'table' then
      if type(entry.executable) == 'string' and is_file(entry.executable) and is_executable(entry.executable) then
        local entry_path = type(entry.path) == 'string' and entry.path
          or vim.fs.dirname(vim.fs.dirname(entry.executable))
        return {
          executable = entry.executable,
          path = entry_path,
          root = entry_path,
          version = requested,
          source = 'managed (' .. requested .. ')',
          managed = true,
          tracked = true,
          checksum = entry.checksum,
          installed_at = entry.installed_at,
        }
      end
      local via_path = candidate(entry.path, requested)
      if via_path then
        via_path.tracked = true
        return via_path
      end
    end
    local direct = candidate(vim.fs.joinpath(base, requested), requested)
    if direct then
      return direct
    end
    if opts.version ~= nil then
      return nil
    end
  end
  local direct_base = candidate(base, requested or 'managed')
  if direct_base then
    return direct_base
  end
  local names = {}
  local handle = uv.fs_scandir(base)
  if handle then
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if not name:match('^%.') and not name:match('%.old%-') and not name:match('%.staging%-') then
        local dir = vim.fs.joinpath(base, name)
        local st = uv.fs_stat(dir)
        if kind == 'directory' or (st and st.type == 'directory') then
          names[#names + 1] = name
        end
      end
    end
  end
  table.sort(names, version_greater)
  for _, name in ipairs(names) do
    local found = candidate(vim.fs.joinpath(base, name), name)
    if found then
      return found
    end
  end
  return nil
end

--- Resolve the Maven executable for a project root.
--- Precedence: explicit `maven.executable`, project `mvnw` wrapper,
--- `MAVEN_HOME`/`M2_HOME`, existing `mvn` on PATH, plugin-managed Apache Maven.
--- @param root string|nil project root or path inside project
--- @param opts table|nil { cfg = table, explicit = string, prefer_wrapper = boolean, wrapper = string }
--- @return table|nil { executable, source, version? }
--- @return string|nil err
function M.resolve_executable(root, opts)
  opts = opts or {}
  local cfg = opts.cfg or {}
  local maven_cfg = type(cfg.maven) == 'table' and cfg.maven or {}
  local explicit = opts.explicit
  if explicit == nil then
    explicit = maven_cfg.executable
  end
  if explicit ~= nil and explicit ~= '' then
    if type(explicit) ~= 'string' then
      return nil, 'maven.executable must be a path or executable name'
    end
    local expanded = config.expand_path(explicit) or tostring(explicit)
    local resolved = expanded
    if not expanded:find('[/\\]') then
      resolved = vim.fn.exepath(expanded)
    else
      resolved = root_mod.abspath(expanded)
    end
    if not is_executable(resolved) then
      return nil, 'configured Maven executable not found or not executable: ' .. expanded
    end
    return { executable = resolved, source = 'maven.executable' }
  end

  if opts.prefer_wrapper ~= false then
    local wrapper = opts.wrapper
    if type(wrapper) == 'string' and is_executable(wrapper) then
      return { executable = wrapper, source = 'mvnw' }
    end
    if root then
      local found = M.find_wrapper(root)
      if found then
        return { executable = found, source = 'mvnw' }
      end
    end
  end

  local exe_name = maven_exe_name()
  for _, env_name in ipairs({ 'MAVEN_HOME', 'M2_HOME' }) do
    local home = vim.env[env_name]
    if type(home) == 'string' and home ~= '' then
      local candidate = vim.fs.joinpath(vim.fn.expand(home), 'bin', exe_name)
      if is_executable(candidate) then
        return { executable = candidate, source = env_name }
      end
    end
  end
  local on_path = vim.fn.exepath(exe_name)
  if on_path ~= '' and is_executable(on_path) then
    return { executable = on_path, source = 'PATH (' .. exe_name .. ')' }
  end
  local managed = M.find_managed()
  if managed then
    return managed
  end
  return nil, 'Maven executable not found. Add a project mvnw, install Maven (mvn) on PATH, set maven.executable, or run :NbInstall.'
end

--- Resolve the Java runtime for a Maven project.
--- @param cfg table|nil
--- @param root string|nil
--- @param opts table|nil
--- @return table|nil resolution
function M.resolve_jdk(cfg, root, opts)
  return jdk.resolve_maven(cfg, root, opts)
end

local function strip_argument_quotes(value)
  value = vim.trim(value or '')
  if #value >= 2 then
    local first, last = value:sub(1, 1), value:sub(-1)
    if (first == '"' and last == '"') or (first == "'" and last == "'") then
      value = value:sub(2, -2)
    end
  end
  return value
end

local MAVEN_NON_FILE_F_OPTIONS = {
  ['-fae'] = true,
  ['-ff'] = true,
  ['-fn'] = true,
  ['-fail-at-end'] = true,
  ['-fail-fast'] = true,
  ['-fail-never'] = true,
}

local function parse_file_selectors(args)
  if type(args) ~= 'table' then
    return {}, false
  end
  local selectors = {}
  local incomplete = false
  local index = 1
  while index <= #args do
    local arg = args[index]
    if type(arg) == 'string' then
      local value
      if arg == '-f' or arg == '--file' or arg == '-file' then
        local next_arg = args[index + 1]
        if type(next_arg) == 'string' then
          value = next_arg
          index = index + 1
        else
          incomplete = true
        end
      elseif MAVEN_NON_FILE_F_OPTIONS[arg] then
        value = nil
      else
        value = arg:match('^%-%-file=(.*)$')
          or arg:match('^%-file=(.*)$')
          or arg:match('^%-f=(.*)$')
        if value == nil and arg:match('^%-file') then
          -- Maven accepts single-dash long `-file` with `=` or a separate
          -- value; other `-file...` spellings cannot be normalized safely.
          incomplete = true
        elseif value == nil and arg:match('^%-f') then
          -- Short option with an attached value (`-f/path`, `-fsub/pom.xml`).
          value = arg:sub(3)
        end
      end
      if value ~= nil then
        value = strip_argument_quotes(value)
        if value == '' then
          incomplete = true
        else
          selectors[#selectors + 1] = value
        end
      end
    end
    index = index + 1
  end
  return selectors, incomplete
end

local function parse_maven_args_selectors()
  local raw = vim.env.MAVEN_ARGS
  if type(raw) ~= 'string' or raw == '' then
    return {}, false
  end
  local tokens = {}
  for token in raw:gmatch('%S+') do
    tokens[#tokens + 1] = token
  end
  return parse_file_selectors(tokens)
end

local function is_absolute_path(path)
  return path:match('^/') ~= nil or path:match('^%a:[/\\]') ~= nil
end

local function resolve_pom_target(raw, base)
  if is_absolute_path(raw) then
    return root_mod.abspath(raw)
  end
  return root_mod.abspath(vim.fs.joinpath(base or vim.uv.cwd(), raw))
end

local function pom_owner_dir(target)
  if not target then
    return nil
  end
  local st = uv.fs_stat(target)
  if st and st.type == 'directory' then
    return target
  end
  return vim.fs.dirname(target)
end

--- Return the trust owner of the real filesystem path behind `path`. A `.mvn`
--- directory or file inside it maps to the directory that owns that `.mvn`
--- configuration; other paths map to their real containing directory.
local function real_owner_for_path(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local real = uv.fs_realpath(path)
  if not real then
    return nil
  end
  local st = uv.fs_stat(real)
  if st and st.type == 'directory' then
    if vim.fs.basename(real) == '.mvn' then
      return vim.fs.dirname(real)
    end
    return real
  end
  local dir = vim.fs.dirname(real)
  if vim.fs.basename(dir) == '.mvn' then
    return vim.fs.dirname(dir)
  end
  return dir
end

local function pom_real_owner_for(target)
  if not target then
    return nil
  end
  return real_owner_for_path(target)
end

local function maven_config_real_owners(config_owner)
  local owners = {}
  local seen = {}
  local function add(path)
    local owner = real_owner_for_path(path)
    if owner and owner ~= '' then
      local canonical = activation.canonical(owner)
      if not seen[canonical] then
        seen[canonical] = true
        owners[#owners + 1] = owner
      end
    end
  end
  local mvn_dir = vim.fs.joinpath(config_owner, '.mvn')
  add(mvn_dir)
  for _, name in ipairs({ 'maven.config', 'jvm.config', 'extensions.xml' }) do
    add(vim.fs.joinpath(mvn_dir, name))
  end
  return owners
end

local function read_maven_config_tokens(path)
  local text = read_text(path)
  if not text then
    return nil
  end
  local tokens = {}
  for line in text:gmatch('[^\r\n]+') do
    local trimmed = vim.trim(line)
    if trimmed ~= '' and trimmed:sub(1, 1) ~= '#' then
      tokens[#tokens + 1] = strip_argument_quotes(trimmed)
    end
  end
  return tokens
end

--- Locate the `.mvn/maven.config` file the Maven launcher will read for this
--- invocation, mirroring Maven's project-basedir discovery for CLI arguments
--- and `MAVEN_BASEDIR`.
local function find_maven_config_path(run_cwd, cli_args)
  local env_base = vim.env.MAVEN_BASEDIR
  if type(env_base) == 'string' and env_base ~= '' then
    local base = is_absolute_path(env_base) and root_mod.abspath(env_base)
      or root_mod.abspath(vim.fs.joinpath(run_cwd, env_base))
    return base, vim.fs.joinpath(base, '.mvn', 'maven.config'), true
  end
  local base = run_cwd
  if type(cli_args) == 'table' then
    for index, arg in ipairs(cli_args) do
      if arg == '-f' or arg == '--file' then
        local next_arg = cli_args[index + 1]
        if type(next_arg) == 'string' then
          local target = resolve_pom_target(strip_argument_quotes(next_arg), run_cwd)
          local st = uv.fs_stat(target)
          if st and st.type == 'directory' then
            base = target
          else
            base = vim.fs.dirname(target) or base
          end
        end
        break
      end
    end
  end
  local initial = activation.canonical(base)
  local current = initial
  while current and current ~= '' do
    if vim.fn.isdirectory(vim.fs.joinpath(current, '.mvn')) == 1 then
      return current, vim.fs.joinpath(current, '.mvn', 'maven.config'), true
    end
    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      break
    end
    current = parent
  end
  return initial, vim.fs.joinpath(initial, '.mvn', 'maven.config'), false
end

local function resolve_custom_executable(command, cwd)
  if type(command) ~= 'string' or command == '' then
    return nil, 'Maven command is empty'
  end
  if command:find('[/\\]') then
    local path = command
    if not path:match('^/') and not path:match('^%a:[/\\]') then
      path = vim.fs.joinpath(cwd or vim.uv.cwd(), path)
    end
    path = root_mod.abspath(path)
    if not is_executable(path) then
      return nil, 'configured maven.nvim mvn_executable is not executable: ' .. command
    end
    return path, nil
  end
  local found = vim.fn.exepath(command)
  if found ~= '' and is_executable(found) then
    return found, nil
  end
  return nil, 'configured maven.nvim mvn_executable not found: ' .. command
end

--- Ensure a cached launcher script that exports JAVA_HOME only for the Maven
--- process and execs the resolved executable.
--- @param executable string
--- @param java_home string|nil
--- @param root string|nil
--- @return string|nil wrapper_path
--- @return string|nil err
function M.ensure_launcher(executable, java_home, root)
  if vim.fn.has('win32') == 1 then
    return nil, 'Maven launcher wrappers are only supported on macOS and Linux'
  end
  if not is_executable(executable) then
    return nil, 'Maven executable is not executable: ' .. tostring(executable)
  end
  local base = vim.fs.joinpath(state.base(), 'maven', 'run')
  local key = vim.fn.sha256(
    tostring(root or '') .. '\0' .. executable .. '\0' .. tostring(java_home or '')
  ):sub(1, 24)
  local path = vim.fs.joinpath(base, key .. '.sh')
  local lines = {
    '#!/bin/sh',
    '# generated by netbeans-lsp.nvim; do not edit',
  }
  if type(java_home) == 'string' and java_home ~= '' then
    lines[#lines + 1] = 'JAVA_HOME=' .. shell_quote(java_home)
    lines[#lines + 1] = 'export JAVA_HOME'
    lines[#lines + 1] = 'PATH="$JAVA_HOME/bin${PATH:+:$PATH}"'
    lines[#lines + 1] = 'export PATH'
  end
  lines[#lines + 1] = 'exec ' .. shell_quote(executable) .. ' "$@"'
  local content = table.concat(lines, '\n') .. '\n'
  if is_executable(path) and read_text(path) == content then
    return path
  end
  local ok_dir, dir_err = pcall(vim.fn.mkdir, base, 'p')
  if not ok_dir then
    return nil, 'could not create Maven launcher directory: ' .. tostring(dir_err)
  end
  local tmp = path .. '.tmp-' .. tostring(uv.os_getpid()) .. '-' .. tostring(uv.hrtime())
  local fd, open_err = uv.fs_open(tmp, 'w', 493)
  if not fd then
    return nil, 'could not create Maven launcher: ' .. tostring(open_err)
  end
  local written, write_err = uv.fs_write(fd, content, 0)
  if not written or written ~= #content then
    pcall(uv.fs_close, fd)
    pcall(os.remove, tmp)
    return nil, 'could not write Maven launcher: ' .. tostring(write_err or 'short write')
  end
  local synced, sync_err = uv.fs_fsync(fd)
  if not synced then
    pcall(uv.fs_close, fd)
    pcall(os.remove, tmp)
    return nil, 'could not sync Maven launcher: ' .. tostring(sync_err)
  end
  local closed, close_err = uv.fs_close(fd)
  if closed == nil and close_err then
    pcall(os.remove, tmp)
    return nil, 'could not close Maven launcher: ' .. tostring(close_err)
  end
  local chmod_ok, chmod_err = uv.fs_chmod(tmp, 493)
  if not chmod_ok then
    pcall(os.remove, tmp)
    return nil, 'could not make Maven launcher executable: ' .. tostring(chmod_err)
  end
  local moved, move_err = uv.fs_rename(tmp, path)
  if not moved then
    pcall(os.remove, tmp)
    return nil, 'could not install Maven launcher: ' .. tostring(move_err)
  end
  if not is_executable(path) then
    return nil, 'installed Maven launcher is not executable: ' .. path
  end
  return path
end

--- Resolve one Maven console invocation.
--- @param command string|nil command passed to maven.nvim
--- @param args string[]|nil
--- @param cwd string|nil
--- @param cfg table|nil
--- @param opts table|nil { ensure_managed = boolean, project = table, original_cwd = string, source_path = string }
--- @return table|nil invocation
--- @return string|nil err
function M.resolve_invocation(command, args, cwd, cfg, opts)
  cfg = cfg or active_cfg or {}
  opts = opts or {}
  local cli_selectors, cli_incomplete = parse_file_selectors(args)
  if cli_incomplete then
    return nil, 'incomplete -f/--file option in Maven arguments'
  end
  local env_selectors, env_incomplete = parse_maven_args_selectors()
  if env_incomplete then
    return nil, 'incomplete -f/--file option in MAVEN_ARGS'
  end
  local raw_pom = cli_selectors[1]
  local original_cwd = cwd or opts.original_cwd or vim.uv.cwd()
  local project
  local pom_target
  local run_cwd
  if type(opts.project) == 'table' then
    -- Callers such as run_goal preserve the project/wrapper selected from the
    -- editor context independently of a reactor POM passed on the command line.
    project = opts.project
    run_cwd = cwd ~= nil and cwd or (project and project.root) or original_cwd
    if raw_pom then
      pom_target = resolve_pom_target(raw_pom, run_cwd)
    end
  elseif raw_pom and is_absolute_path(raw_pom) then
    pom_target = resolve_pom_target(raw_pom, original_cwd)
    project = M.resolve_project(pom_target)
    if cwd ~= nil then
      run_cwd = cwd
    elseif project and project.root then
      run_cwd = project.root
    else
      run_cwd = pom_owner_dir(pom_target) or original_cwd
    end
  elseif raw_pom then
    -- Relative -f/--file targets are resolved against the same cwd that will
    -- be handed to the Maven process.
    local base_project
    if cwd ~= nil then
      run_cwd = cwd
      base_project = M.resolve_project(cwd)
    else
      base_project = M.resolve_project(opts.source_path or 0)
      run_cwd = (base_project and base_project.root) or original_cwd
    end
    pom_target = resolve_pom_target(raw_pom, run_cwd)
    project = M.resolve_project(pom_target) or base_project
  else
    if cwd ~= nil then
      run_cwd = cwd
      project = M.resolve_project(cwd)
    else
      project = M.resolve_project(opts.source_path or 0)
      run_cwd = (project and project.root) or original_cwd
    end
  end

  local config_owner, config_path, config_owner_relevant = find_maven_config_path(run_cwd, args)
  local config_selectors, config_incomplete = {}, false
  if is_file(config_path) then
    local tokens = read_maven_config_tokens(config_path)
    if tokens then
      config_selectors, config_incomplete = parse_file_selectors(tokens)
    end
  end
  if config_incomplete then
    return nil, 'incomplete -f/--file option in .mvn/maven.config'
  end
  local selector_entries = {}
  local function collect_selectors(source, selectors)
    for _, raw in ipairs(selectors) do
      local target = resolve_pom_target(raw, run_cwd)
      selector_entries[#selector_entries + 1] = {
        source = source,
        raw = raw,
        target = target,
        canonical = activation.canonical(target),
      }
    end
  end
  collect_selectors('Maven arguments', cli_selectors)
  collect_selectors('MAVEN_ARGS', env_selectors)
  collect_selectors('.mvn/maven.config', config_selectors)
  local distinct = {}
  local seen_targets = {}
  for _, entry in ipairs(selector_entries) do
    if not seen_targets[entry.canonical] then
      seen_targets[entry.canonical] = true
      distinct[#distinct + 1] = entry
    end
  end
  if #distinct > 1 then
    local labels = {}
    for _, entry in ipairs(distinct) do
      labels[#labels + 1] = ('%s (%s)'):format(entry.target, entry.source)
    end
    return nil,
      'competing Maven POM selectors were provided; refusing to run because the trusted build target is ambiguous: '
        .. table.concat(labels, ', ')
  end
  if #distinct == 1 then
    local selected = distinct[1]
    pom_target = selected.target
    if type(opts.project) ~= 'table' then
      local selected_project = M.resolve_project(pom_target)
      if selected_project then
        project = selected_project
      end
    end
  end
  local root = project and project.root or nil
  local descriptor_target = pom_target
  if descriptor_target then
    local st = uv.fs_stat(descriptor_target)
    if st and st.type == 'directory' then
      descriptor_target = vim.fs.joinpath(descriptor_target, 'pom.xml')
    end
  else
    -- Without an explicit selector Maven opens the default descriptor in the
    -- final launch cwd, which can be a module directory inside the reactor.
    local default_pom = vim.fs.joinpath(run_cwd, 'pom.xml')
    if is_file(default_pom) then
      descriptor_target = default_pom
    end
  end
  local pom_owner = pom_owner_dir(pom_target or descriptor_target)
  local pom_real_owner = pom_real_owner_for(descriptor_target)
  if pom_target == nil then
    pom_target = descriptor_target
  end
  local config_real_owners = {}
  if config_owner_relevant and config_owner then
    config_real_owners = maven_config_real_owners(config_owner)
  end

  local executable, err
  local executable_source
  local custom = type(command) == 'string' and command ~= '' and command ~= 'mvn' and command ~= 'mvnw'
  if custom then
    executable, err = resolve_custom_executable(command, run_cwd)
    executable_source = 'maven.nvim mvn_executable'
  else
    local resolved
    resolved, err = M.resolve_executable(root, {
      cfg = cfg,
      wrapper = project and project.wrapper or opts.wrapper or nil,
    })
    if resolved then
      executable = resolved.executable
      executable_source = resolved.source
    end
  end
  local wrapper_owner
  local wrapper_real_owner
  if executable_source == 'mvnw' and executable then
    wrapper_owner = vim.fs.dirname(executable)
    wrapper_real_owner = real_owner_for_path(executable)
  end

  if not executable and opts.ensure_managed ~= false then
    local missing_only = not err
      or (type(err) == 'string' and err:find('Maven executable not found', 1, true) ~= nil)
    local maven_cfg = type(cfg.maven) == 'table' and cfg.maven or {}
    local auto_allowed = (cfg.auto_install ~= false and maven_cfg.auto_install ~= false)
    if missing_only and auto_allowed then
      local managed, managed_err = M.ensure_managed(cfg, {})
      if managed then
        executable = managed.executable
        err = nil
      else
        err = managed_err or err
      end
    end
  end
  if not executable then
    return nil, err or 'Maven executable not found'
  end

  local invocation = {
    executable = executable,
    project = project,
    root = root,
    pom_xml = project and project.pom_xml or nil,
    pom_target = pom_target,
    pom_descriptor = descriptor_target,
    pom_owner = pom_owner,
    pom_real_owner = pom_real_owner,
    wrapper_selected = wrapper_owner ~= nil,
    wrapper_owner = wrapper_owner,
    wrapper_real_owner = wrapper_real_owner,
    config_owner = config_owner_relevant and config_owner or nil,
    config_real_owners = config_real_owners,
    config_file = config_path,
    cwd = run_cwd,
    source = custom and 'maven.nvim mvn_executable' or 'resolved',
  }
  if opts.skip_jdk then
    return invocation
  end
  return M.finish_invocation(invocation, cfg, opts)
end

--- Resolve JDK + launcher for a prepared invocation (post-trust-gate).
--- @param invocation table from M.prepare_invocation
--- @param cfg table|nil
--- @param opts table|nil { jdk_opts = table|nil }
--- @return table|nil
--- @return string|nil err
function M.finish_invocation(invocation, cfg, opts)
  cfg = cfg or active_cfg or {}
  opts = opts or {}
  local root = invocation.root
  local jdk_resolution
  local jdk_err
  if root then
    jdk_resolution = M.resolve_jdk(cfg, root, opts.jdk_opts or {})
    if jdk_resolution and jdk_resolution.error then
      jdk_err = jdk_resolution.error
      jdk_resolution = nil
    end
  else
    local ok, server = pcall(jdk.resolve_server, cfg, opts.jdk_opts or {})
    if ok and server and not server.error and server.home then
      jdk_resolution = server
    elseif ok and server and server.error then
      jdk_err = server.error
    end
  end
  if jdk_err then
    return nil, 'Maven JDK: ' .. tostring(jdk_err)
  end
  local java_home = jdk_resolution and jdk_resolution.home or nil
  local launcher, launcher_err = M.ensure_launcher(invocation.executable, java_home, root or invocation.cwd)
  if not launcher then
    return nil, launcher_err
  end
  invocation.launcher = launcher
  invocation.java_home = java_home
  invocation.jdk = jdk_resolution
  return invocation
end

--- Prepare an invocation without JDK/launcher resolution or managed
--- downloads, so callers can gate trust on the computed owners first
--- (mirrors the Gradle prepare/resolve split).
function M.prepare_invocation(command, args, cwd, cfg, opts)
  local o = vim.deepcopy(opts or {})
  o.skip_jdk = true
  return M.resolve_invocation(command, args, cwd, cfg, o)
end

local start_console_job
local pump_console_jobs
local cancel_parked_console_jobs
local console_cancel_autocmd_installed = false

cancel_parked_console_jobs = function()
  if #console_jobs == 0 then
    return
  end
  local jobs = console_jobs
  console_jobs = {}
  for _, job in ipairs(jobs) do
    if not job.cancelled then
      job.cancelled = true
      if type(job.callback) == 'function' then
        local ok, err = pcall(job.callback, 'FAILED')
        if not ok then
          notify('Maven console callback failed: ' .. tostring(err), vim.log.levels.WARN)
        end
      end
    end
  end
end

local function ensure_console_cancel_autocmd()
  if console_cancel_autocmd_installed then
    return
  end
  console_cancel_autocmd_installed = true
  local group = vim.api.nvim_create_augroup('NetBeansLspMavenConsole', { clear = true })
  vim.api.nvim_create_autocmd('BufUnload', {
    group = group,
    pattern = 'maven://MavenConsole',
    callback = function()
      cancel_parked_console_jobs()
    end,
  })
end

local function fail_console_job(job)
  if job.failed then
    return
  end
  job.failed = true
  if type(job.callback) == 'function' then
    local callback = job.callback
    vim.schedule(function()
      local ok, err = pcall(callback, 'FAILED')
      if not ok then
        notify('Maven console callback failed: ' .. tostring(err), vim.log.levels.WARN)
      end
    end)
  end
end

pump_console_jobs = function()
  while not console_job_active and #console_jobs > 0 do
    local job = table.remove(console_jobs, 1)
    if not job.cancelled then
      start_console_job(job)
    end
  end
end

start_console_job = function(job)
  -- Re-resolve the invocation against the current environment and config
  -- files immediately before dispatch. Trust decisions are validated against
  -- the fresh effective roots (including changed MAVEN_ARGS or maven.config).
  local cfg = active_cfg or job.cfg
  local refresh_opts = type(job.context) == 'table' and vim.deepcopy(job.context) or {}
  if job.original_cwd ~= nil then
    refresh_opts.original_cwd = job.original_cwd
  end
  if type(job.source_path) == 'string' and job.source_path ~= '' then
    refresh_opts.source_path = job.source_path
  end
  local fresh_invocation, fresh_err = M.resolve_invocation(
    job.command,
    job.args,
    job.input_cwd,
    cfg,
    refresh_opts
  )
  if not fresh_invocation then
    notify('Maven: ' .. tostring(fresh_err), vim.log.levels.ERROR)
    fail_console_job(job)
    return false
  end
  local denied = first_untrusted_invocation_root(fresh_invocation, cfg)
  if denied then
    notify_untrusted_root(denied)
    fail_console_job(job)
    return false
  end
  job.invocation = fresh_invocation
  job.cfg = cfg
  local callback_signaled = false
  local terminal = false
  local function complete(state, ...)
    local terminal_state = state == 'SUCCEED' or state == 'FAILED'
    if terminal_state and terminal then
      return
    end
    if terminal_state then
      terminal = true
    end
    callback_signaled = true
    if type(job.callback) == 'function' then
      local ok, err = pcall(job.callback, state, ...)
      if not ok then
        notify('Maven console callback failed: ' .. tostring(err), vim.log.levels.WARN)
      end
    end
    if terminal_state then
      console_job_active = false
      vim.schedule(pump_console_jobs)
    end
  end
  console_job_active = true
  local ok, result = pcall(
    console_original,
    fresh_invocation.launcher,
    job.args,
    job.show_output,
    complete,
    fresh_invocation.cwd
  )
  if not ok then
    if not terminal then
      terminal = true
      console_job_active = false
      notify('Maven console failed to dispatch: ' .. tostring(result), vim.log.levels.ERROR)
      if not callback_signaled then
        callback_signaled = true
        local callback = job.callback
        if type(callback) == 'function' then
          vim.schedule(function()
            pcall(callback, 'FAILED')
          end)
        end
      end
      vim.schedule(pump_console_jobs)
    end
    return
  end
  if not callback_signaled then
    -- Test doubles may not invoke maven.nvim callbacks; release the slot so
    -- queued commands cannot remain blocked.
    if not terminal then
      terminal = true
      console_job_active = false
    end
  end
end

local function enqueue_console_job(job)
  if console_job_active or #console_jobs > 0 then
    if type(job.callback) == 'function' then
      local ok, err = pcall(job.callback, 'PENDING')
      if not ok then
        notify('Maven console callback failed: ' .. tostring(err), vim.log.levels.WARN)
      end
    end
    console_jobs[#console_jobs + 1] = job
    if not console_job_active then
      vim.schedule(pump_console_jobs)
    end
    return
  end
  start_console_job(job)
end

--- Install the Maven console hook. Safe to call repeatedly and before
--- maven.nvim is loaded; the shared module table is patched in place.
--- @return boolean available
function M.install_console_hook()
  local ok, console = pcall(require, 'maven.utils.console')
  if not ok or type(console) ~= 'table' or type(console.execute_command) ~= 'function' then
    return false
  end
  if console.execute_command ~= console_wrapped then
    console_original = console.execute_command
    ensure_console_cancel_autocmd()
    console_wrapped = function(command, args, show_output, callback, cwd, context)
      if not active_cfg then
        return console_original(command, args, show_output, callback, cwd)
      end
      local editor_cwd = vim.uv.cwd()
      local source_buf = vim.api.nvim_get_current_buf()
      local source_path = editor_cwd
      if
        vim.api.nvim_buf_is_valid(source_buf)
        and vim.bo[source_buf].buftype == ''
      then
        local name = vim.api.nvim_buf_get_name(source_buf)
        if type(name) == 'string' and name ~= '' then
          source_path = name
        end
      end
      local invocation, err = M.resolve_invocation(command, args, cwd, active_cfg, context)
      if not invocation then
        notify('Maven: ' .. tostring(err), vim.log.levels.ERROR)
        if type(callback) == 'function' then
          vim.schedule(function()
            callback('FAILED')
          end)
        end
        return
      end
      local function queue()
        enqueue_console_job({
          command = command,
          args = args,
          input_cwd = cwd,
          context = context,
          original_cwd = editor_cwd,
          source_path = source_path,
          invocation = invocation,
          show_output = show_output,
          callback = callback,
          cfg = active_cfg,
        })
      end
      local function deny()
        if type(callback) == 'function' then
          vim.schedule(function()
            callback('FAILED')
          end)
        end
      end
      local allowed = gate_invocation_trust(invocation, active_cfg, queue, deny)
      if not allowed then
        return nil
      end
      -- When trust was granted synchronously queue() has already dispatched or
      -- queued the command; async interactive prompts dispatch after approval.
      return true
    end
    console.execute_command = console_wrapped
  end
  return true
end

--- Configure Maven integration and register shortcuts without replacing user
--- mappings, maven.nvim options, or existing commands.
--- @param cfg table|nil resolved setup config
function M.setup(cfg)
  active_cfg = (cfg and type(cfg.features) == 'table' and cfg.features.maven == true) and cfg or nil
  if active_cfg then
    M.install_console_hook()
  end
  M.setup_keymaps(cfg)
end

local KEYMAP_DEFS = {
  { key = 'projects', label = 'Maven projects and goals' },
  { key = 'execute', label = 'Execute Maven command' },
  { key = 'clean', label = 'Maven clean' },
  { key = 'test', label = 'Maven test' },
  { key = 'package', label = 'Maven package' },
  { key = 'install', label = 'Maven install' },
  { key = 'verify', label = 'Maven verify' },
}

local function action_for(key)
  if key == 'projects' then
    return function()
      M.open_projects()
    end
  elseif key == 'execute' then
    return function()
      M.open_execute()
    end
  end
  return function()
    M.run_goal(key)
  end
end

local function canonical_lhs(lhs)
  if type(lhs) ~= 'string' then
    return lhs
  end
  local ok, raw = pcall(vim.api.nvim_replace_termcodes, lhs, true, true, true)
  return ok and raw or lhs
end

local function global_mapping(lhs)
  if type(lhs) ~= 'string' or lhs == '' then
    return nil
  end
  local raw = canonical_lhs(lhs)
  for _, entry in ipairs(vim.api.nvim_get_keymap('n')) do
    if
      canonical_lhs(entry.lhs) == raw
      or entry.lhsrawalt == raw
      or entry.lhsraw == raw
    then
      return entry
    end
  end
  return nil
end

local function is_owned_mapping(existing, owned)
  return type(existing) == 'table'
    and type(owned) == 'table'
    and existing.callback == owned.callback
    and existing.desc == owned.desc
end

local function find_owned_global(owned)
  for _, entry in ipairs(vim.api.nvim_get_keymap('n')) do
    if is_owned_mapping(entry, owned) then
      return entry
    end
  end
  return nil
end

--- Register configured Maven shortcuts only when the Maven feature and
--- shortcuts are enabled, preserving existing user mappings. Only global
--- normal-mode mappings are inspected/removed so buffer-local shadows are
--- preserved and cannot hide an owned global mapping during cleanup.
--- @param cfg table|nil
function M.setup_keymaps(cfg)
  local enabled = cfg ~= nil
    and type(cfg.features) == 'table'
    and cfg.features.maven == true
    and cfg.features.shortcuts == true
  local configured = {}
  if enabled then
    local keymaps = type(cfg.maven) == 'table' and cfg.maven.keymaps or nil
    for _, def in ipairs(KEYMAP_DEFS) do
      local lhs = type(keymaps) == 'table' and keymaps[def.key] or nil
      if type(lhs) == 'string' and lhs ~= '' then
        configured[lhs] = def
      end
    end
  end
  for lhs, owned in pairs(keymap_owned) do
    if not configured[lhs] then
      local existing = find_owned_global(owned)
      if existing then
        pcall(vim.keymap.del, 'n', existing.lhs)
      end
      keymap_owned[lhs] = nil
    end
  end
  for lhs, def in pairs(configured) do
    local existing = global_mapping(lhs)
    local own = keymap_owned[lhs]
    local desc = 'NetBeans LSP: ' .. def.label
    if not existing or (own and is_owned_mapping(existing, own)) then
      local callback = action_for(def.key)
      vim.keymap.set('n', lhs, callback, { silent = true, desc = desc })
      keymap_owned[lhs] = { lhs = lhs, desc = desc, callback = callback }
    end
  end
end

local function ensure_maven()
  M.install_console_hook()
  local ok, maven = pcall(require, 'maven')
  if not ok or type(maven) ~= 'table' then
    notify('maven.nvim is not installed; install the full profile or add oclay1st/maven.nvim', vim.log.levels.WARN)
    return nil
  end
  if type(maven.setup) == 'function' and not maven_prepared then
    -- Empty options preserve any existing maven.nvim options (deep-extended in
    -- place) while initializing its data directory/highlights for plain
    -- package installs where no plugin manager calls setup() for it.
    local ok_setup, setup_err = pcall(maven.setup, {})
    if ok_setup then
      maven_prepared = true
    else
      notify('could not initialize maven.nvim: ' .. tostring(setup_err), vim.log.levels.WARN)
    end
  end
  M.install_console_hook()
  return maven
end

--- Open maven.nvim's projects/goals view.
--- @return boolean
function M.open_projects()
  local maven = ensure_maven()
  if not maven then
    return false
  end
  if type(maven.toggle_projects_view) == 'function' then
    maven.toggle_projects_view()
    return true
  end
  notify('maven.nvim does not expose toggle_projects_view()', vim.log.levels.WARN)
  return false
end

--- Open maven.nvim's execute-command view.
--- @return boolean
function M.open_execute()
  local maven = ensure_maven()
  if not maven then
    return false
  end
  if type(maven.show_execution_view) == 'function' then
    maven.show_execution_view()
    return true
  end
  notify('maven.nvim does not expose show_execution_view()', vim.log.levels.WARN)
  return false
end

--- Gate a resolved invocation on the same trust policy as direct runs.
--- Exported for other integrations (dap) that execute Maven goals.
M.gate_invocation_trust = gate_invocation_trust

local function build_goal_args(pom_xml, goals)
  local args = { '-B', '--file=' .. pom_xml }
  for _, goal in ipairs(goals or {}) do
    args[#args + 1] = goal
  end
  local ok, maven_config = pcall(require, 'maven.config')
  if ok and type(maven_config) == 'table' and type(maven_config.options) == 'table' then
    local defaults = type(maven_config.options.default_arguments_view) == 'table'
      and maven_config.options.default_arguments_view.arguments
      or nil
    if type(defaults) == 'table' then
      for _, argument in ipairs(defaults) do
        if type(argument) == 'table' and argument.enabled == true and type(argument.arg) == 'string' then
          args[#args + 1] = argument.arg
            .. (argument.value ~= nil and ('=' .. tostring(argument.value)) or '')
        end
      end
    end
  end
  return args
end

--- Exported for other integrations (dap) building Maven goal arguments.
M.build_goal_args = build_goal_args

local function current_project_path()
  local bufnr = vim.api.nvim_get_current_buf()
  if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].buftype == '' then
    local name = vim.api.nvim_buf_get_name(bufnr)
    if type(name) == 'string' and name ~= '' then
      return name
    end
  end
  return vim.uv.cwd()
end

local function run_direct(command, args, opts)
  local cfg = active_cfg or opts.cfg
  local invocation, err = M.resolve_invocation(command, args, nil, cfg, opts.invocation)
  if not invocation then
    notify('Maven: ' .. tostring(err), vim.log.levels.ERROR)
    if type(opts.callback) == 'function' then
      vim.schedule(function()
        opts.callback('FAILED')
      end)
    end
    return false
  end
  local function launch()
    local cmd = { invocation.launcher }
    vim.list_extend(cmd, args)
    vim.system(cmd, { cwd = invocation.cwd, text = true }, function(obj)
      vim.schedule(function()
        local ok = obj.code == 0
        if opts.callback then
          opts.callback(ok and 'SUCCEED' or 'FAILED', obj)
        end
        if not ok then
          local detail = (obj.stderr or ''):match('[^\n]+') or (obj.stdout or ''):match('[^\n]+') or ''
          notify('Maven command failed: ' .. tostring(detail), vim.log.levels.ERROR)
        elseif not opts.silent then
          notify('Maven ' .. table.concat(opts.goals or {}, ' ') .. ' completed.', vim.log.levels.INFO)
        end
      end)
    end)
  end
  local function deny()
    if type(opts.callback) == 'function' then
      vim.schedule(function()
        opts.callback('FAILED')
      end)
    end
  end
  return gate_invocation_trust(invocation, cfg, launch, deny)
end

--- Execute one or more Maven goals for the current/nested Maven project.
--- Prefers maven.nvim's console UI when available, otherwise runs directly.
--- @param goal string|string[]
--- @param opts table|nil { path = string, callback = function, silent = boolean }
--- @return boolean
function M.run_goal(goal, opts)
  opts = opts or {}
  local goals = type(goal) == 'table' and goal or { tostring(goal) }
  local project = M.resolve_project(opts.path or current_project_path())
  if not project then
    notify('no Maven project found for the current buffer/directory', vim.log.levels.WARN)
    return false
  end
  local function goal_command()
    local command = 'mvn'
    local ok_config, maven_config = pcall(require, 'maven.config')
    if ok_config and type(maven_config) == 'table' and type(maven_config.options) == 'table' then
      if type(maven_config.options.mvn_executable) == 'string' and maven_config.options.mvn_executable ~= '' then
        command = maven_config.options.mvn_executable
      end
    end
    return command
  end
  local function execute_goal()
    local args = build_goal_args(project.pom_xml, goals)
    local command = goal_command()
    if active_cfg then
      M.install_console_hook()
    end
    local ok_console, console = pcall(require, 'maven.utils.console')
    if ok_console and type(console) == 'table' and type(console.execute_command) == 'function' then
      if active_cfg == nil then
        active_cfg = config.resolve({ opts and opts.setup_opts or { profile = 'full' } }) or {}
        M.install_console_hook()
      end
      -- Preserve the editor-selected project and wrapper even when the reactor
      -- POM passed on the command line lives at an ancestor root.
      console.execute_command(command, args, true, opts.callback, nil, { project = project })
      return true
    end
    opts.goals = goals
    local invocation_opts = type(opts.invocation) == 'table' and vim.deepcopy(opts.invocation) or {}
    invocation_opts.project = project
    opts.invocation = invocation_opts
    return run_direct(command, args, opts)
  end
  local result
  local function on_trusted()
    result = execute_goal()
  end
  local function on_denied()
    if type(opts.callback) == 'function' then
      vim.schedule(function()
        opts.callback('FAILED')
      end)
    end
  end
  local command = goal_command()
  local wrapper_owner
  local wrapper_real_owner
  if command == 'mvn' or command == 'mvnw' then
    local resolved = M.resolve_executable(project.root, {
      cfg = active_cfg or opts.cfg or {},
      wrapper = project.wrapper,
    })
    if resolved and resolved.source == 'mvnw' then
      wrapper_owner = vim.fs.dirname(resolved.executable)
      wrapper_real_owner = real_owner_for_path(resolved.executable)
    end
  end
  local gated = gate_invocation_trust({
    project = project,
    wrapper_owner = wrapper_owner,
    wrapper_real_owner = wrapper_real_owner,
  }, active_cfg or opts.cfg, on_trusted, on_denied)
  if result ~= nil then
    return result
  end
  return gated
end

-- Managed Maven installation -------------------------------------------------

local function find_extracted_maven(staging)
  local exe_name = maven_exe_name()
  local visited = 0
  local function visit(dir, depth)
    if depth > 3 or visited > 100 then
      return nil
    end
    visited = visited + 1
    local exe = vim.fs.joinpath(dir, 'bin', exe_name)
    if is_file(exe) then
      return dir, exe
    end
    local handle = uv.fs_scandir(dir)
    if not handle then
      return nil
    end
    local names = {}
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if name ~= '.' and name ~= '..' then
        local child = vim.fs.joinpath(dir, name)
        local st = uv.fs_stat(child)
        if kind == 'directory' or (st and st.type == 'directory') then
          names[#names + 1] = name
        end
      end
    end
    table.sort(names)
    for _, name in ipairs(names) do
      local found, exe = visit(vim.fs.joinpath(dir, name), depth + 1)
      if found then
        return found, exe
      end
    end
    return nil
  end
  return visit(staging, 0)
end

local function record_managed_maven(result)
  local ok_manifest, manifest = pcall(require, 'netbeans_lsp.manifest')
  if not ok_manifest or type(manifest) ~= 'table' then
    return true
  end
  local saved, err = manifest.transaction(function(data)
    if type(data.maven) ~= 'table' or vim.islist(data.maven) then
      data.maven = {}
    end
    if type(data.maven.installed) ~= 'table' or vim.islist(data.maven.installed) then
      data.maven.installed = {}
    end
    local existing = data.maven.installed[result.version]
    data.maven.installed[result.version] = {
      version = result.version,
      path = result.path,
      executable = result.executable,
      checksum = result.checksum or (type(existing) == 'table' and existing.checksum) or nil,
      installed_at = (type(existing) == 'table' and existing.installed_at) or result.installed_at or os.time(),
    }
    data.maven.current = result.version
    return true
  end)
  if not saved then
    return nil, err
  end
  return true
end

local function validate_managed_maven_dir(dir)
  if type(dir) ~= 'string' or dir == '' then
    return nil
  end
  local executable = vim.fs.joinpath(dir, 'bin', maven_exe_name())
  if is_file(executable) then
    pcall(uv.fs_chmod, executable, 493)
  end
  if is_file(executable) and is_executable(executable) then
    return executable
  end
  return nil
end

--- Recover validated `.old-*` backups left by an interrupted replacement, or
--- clean leftover staging directories. The caller holds the per-version
--- installation lock when recovery can race another install.
--- @param version_filter string|nil
--- @return string[] recovered_versions
function M.recover_managed_backups(version_filter)
  local ok_manifest, manifest = pcall(require, 'netbeans_lsp.manifest')
  local function valid_version(version)
    return not ok_manifest
      or type(manifest.valid_version) ~= 'function'
      or manifest.valid_version(version)
  end
  local filter = version_filter ~= nil and tostring(version_filter) or nil
  if filter ~= nil and not valid_version(filter) then
    return {}
  end
  local paths = state.ensure_data_dirs()
  local handle = uv.fs_scandir(paths.maven)
  if not handle then
    return {}
  end
  local entries = {}
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    entries[#entries + 1] = name
  end
  for _, name in ipairs(entries) do
    local staging_version = name:match('^%.staging%-maven%-(.+)%-%d+%-%d+$')
    if staging_version and (filter == nil or staging_version == filter) then
      vim.fn.delete(vim.fs.joinpath(paths.maven, name), 'rf')
    end
  end
  local recovered = {}
  for _, name in ipairs(entries) do
    local base = name:match('^(.+)%.old%-')
    if base and valid_version(base) and (filter == nil or base == filter) then
      local target = vim.fs.joinpath(paths.maven, base)
      local backup_path = vim.fs.joinpath(paths.maven, name)
      local target_executable = validate_managed_maven_dir(target)
      local backup_executable = validate_managed_maven_dir(backup_path)
      if not target_executable and backup_executable then
        if vim.fn.isdirectory(target) == 1 or vim.fn.filereadable(target) == 1 then
          vim.fn.delete(target, 'rf')
        end
        if uv.fs_rename(backup_path, target) then
          local executable = validate_managed_maven_dir(target)
          if executable then
            local recorded, record_err = record_managed_maven({
              version = base,
              path = target,
              root = target,
              executable = executable,
              managed = true,
              installed = false,
            })
            if not recorded then
              return recovered, ('could not record recovered Maven %s: %s'):format(
                base,
                tostring(record_err)
              )
            end
            recovered[#recovered + 1] = base
          end
        end
      elseif target_executable or not backup_executable then
        vim.fn.delete(backup_path, 'rf')
      end
    end
  end
  table.sort(recovered)
  return recovered
end

--- Finalize an extracted Maven staging directory atomically with backup and
--- manifest commit.
--- @param staging string
--- @param version string
--- @param opts table|nil
--- @return table|nil result
--- @return string|nil err
function M._finish_managed_staging(staging, version, opts)
  opts = opts or {}
  version = tostring(version)
  local ok_manifest, manifest = pcall(require, 'netbeans_lsp.manifest')
  if ok_manifest and type(manifest.valid_version) == 'function' and not manifest.valid_version(version) then
    vim.fn.delete(staging, 'rf')
    return nil, ('invalid Maven version selector %q'):format(version)
  end
  local function cleanup()
    pcall(vim.fn.delete, staging, 'rf')
  end
  local source, _ = find_extracted_maven(staging)
  if not source then
    cleanup()
    return nil, 'Maven archive does not contain bin/' .. maven_exe_name()
  end
  local paths = state.ensure_data_dirs()
  local target = vim.fs.joinpath(paths.maven, version)
  local exe_name = maven_exe_name()
  if vim.fn.filereadable(vim.fs.joinpath(source, 'bin', exe_name)) == 1 then
    pcall(uv.fs_chmod, vim.fs.joinpath(source, 'bin', exe_name), 493)
  end
  if not is_executable(vim.fs.joinpath(source, 'bin', exe_name)) then
    cleanup()
    return nil, 'extracted Maven is missing an executable bin/' .. exe_name
  end
  local backup
  if vim.fn.isdirectory(target) == 1 or vim.fn.filereadable(target) == 1 then
    backup = target .. '.old-' .. tostring(uv.os_getpid()) .. '-' .. tostring(uv.hrtime())
    local moved, move_err = uv.fs_rename(target, backup)
    if not moved then
      cleanup()
      return nil, 'could not move existing Maven installation aside: ' .. tostring(move_err)
    end
  end
  local moved, move_err = uv.fs_rename(source, target)
  if not moved then
    if backup then
      uv.fs_rename(backup, target)
    end
    cleanup()
    return nil, 'could not move extracted Maven into place: ' .. tostring(move_err)
  end
  local executable = vim.fs.joinpath(target, 'bin', exe_name)
  pcall(uv.fs_chmod, executable, 493)
  if not is_executable(executable) then
    vim.fn.delete(target, 'rf')
    if backup then
      uv.fs_rename(backup, target)
    end
    cleanup()
    return nil, 'installed Maven failed validation'
  end
  local result = {
    executable = executable,
    path = target,
    root = target,
    version = version,
    source = 'managed (' .. version .. ')',
    managed = true,
    checksum = opts.checksum,
    installed_at = os.time(),
    installed = true,
  }
  if opts.record ~= false then
    local ok, err = record_managed_maven(result)
    if not ok then
      vim.fn.delete(target, 'rf')
      if backup then
        uv.fs_rename(backup, target)
      end
      cleanup()
      return nil, err
    end
  end
  if backup then
    vim.fn.delete(backup, 'rf')
  end
  cleanup()
  return result
end

--- Install an Apache Maven binary archive into data/maven/<version>.
--- @param archive string
--- @param version string
--- @param opts table|nil { force = boolean, checksum = string, record = boolean }
--- @return table|nil result
--- @return string|nil err
function M.install_from_archive(archive, version, opts)
  opts = opts or {}
  version = tostring(version)
  local ok_manifest, manifest = pcall(require, 'netbeans_lsp.manifest')
  if ok_manifest and type(manifest.valid_version) == 'function' and not manifest.valid_version(version) then
    return nil, ('invalid Maven version selector %q'):format(version)
  end
  local paths = state.ensure_data_dirs()
  local target = vim.fs.joinpath(paths.maven, version)
  local exe = vim.fs.joinpath(target, 'bin', maven_exe_name())
  if is_executable(exe) and not opts.force then
    local result = {
      executable = exe,
      path = target,
      root = target,
      version = version,
      source = 'managed (' .. version .. ')',
      managed = true,
      installed = false,
      cached = true,
      checksum = opts.checksum,
    }
    if opts.record ~= false then
      local ok, err = record_managed_maven(result)
      if not ok then
        return nil, err
      end
    end
    return result
  end
  local download = require('netbeans_lsp.download')
  if opts.checksum ~= nil and opts.checksum ~= '' then
    local verified, verify_err = download.verify_checksum(archive, 'sha512', opts.checksum)
    if verified ~= true then
      return nil, verify_err or 'Maven archive checksum verification failed'
    end
  end
  local staging = vim.fs.joinpath(
    paths.maven,
    ('.staging-maven-%s-%d-%d'):format(version, uv.os_getpid(), uv.hrtime())
  )
  local mkdir_ok, mkdir_err = pcall(vim.fn.mkdir, staging, 'p')
  if not mkdir_ok or vim.fn.isdirectory(staging) ~= 1 then
    pcall(vim.fn.delete, staging, 'rf')
    return nil, 'could not create Maven staging directory: ' .. tostring(mkdir_err or staging)
  end
  local ok_extract, extract_err = download.extract_tar_gz(archive, staging)
  if not ok_extract then
    vim.fn.delete(staging, 'rf')
    return nil, extract_err
  end
  return M._finish_managed_staging(staging, version, opts)
end

--- Ensure a managed Maven installation exists, downloading pinned Maven if
--- needed. Uses the installer lock and manifest transaction for safety.
--- @param cfg table|nil
--- @param opts table|nil { version, force, url, sha512, http_text, transport, platform, lock_timeout, on_wait }
--- @return table|nil result
--- @return string|nil err
function M.ensure_managed(cfg, opts)
  opts = opts or {}
  cfg = cfg or {}
  local version = tostring(opts.version or M.MANAGED_VERSION)
  local ok_manifest, manifest = pcall(require, 'netbeans_lsp.manifest')
  if ok_manifest and type(manifest.valid_version) == 'function' and not manifest.valid_version(version) then
    return nil, ('invalid Maven version selector %q'):format(version)
  end
  local function existing()
    local resolved = M.find_managed({ version = version })
    if resolved and resolved.version == version then
      resolved.installed = false
      resolved.cached = true
      return resolved
    end
    return nil
  end
  local found = not opts.force and existing()
  if found and found.tracked then
    return found
  end
  local maven_cfg = type(cfg.maven) == 'table' and cfg.maven or {}
  local auto_allowed = cfg.auto_install ~= false and maven_cfg.auto_install ~= false
  local installer = require('netbeans_lsp.installer')
  local download = require('netbeans_lsp.download')
  local progress = require('netbeans_lsp.progress')
  local lock, lock_err = installer.with_lock('maven-' .. version, {
    wait_timeout = opts.lock_timeout or 600000,
    on_wait = opts.on_wait,
  }, function()
    local _, recovery_err = M.recover_managed_backups(version)
    if recovery_err then
      return nil, recovery_err
    end
    found = not opts.force and existing()
    if found then
      if not found.tracked then
        local recorded, record_err = record_managed_maven({
          version = version,
          path = found.path,
          root = found.root,
          executable = found.executable,
          checksum = found.checksum,
          installed_at = found.installed_at,
        })
        if not recorded then
          return nil, record_err or 'could not record managed Maven installation'
        end
        found.tracked = true
      end
      return found
    end
    if not auto_allowed and not opts.force and not opts.explicit then
      return nil, 'managed Maven installation is disabled by auto_install = false'
    end
    local url = opts.url
    local sha512 = opts.sha512
    if url == nil and version == M.MANAGED_VERSION then
      url = M.MANAGED_URL
      sha512 = sha512 or M.MANAGED_SHA512
    end
    if type(url) ~= 'string' or url == '' then
      return nil, ('no Apache Maven download URL configured for version %s'):format(version)
    end
    if type(sha512) ~= 'string' or sha512 == '' then
      return nil, ('Apache Maven %s requires a pinned SHA-512 checksum'):format(version)
    end
    local paths = state.ensure_data_dirs()
    local filename = opts.filename or ('apache-maven-' .. version .. '-bin.tar.gz')
    local archive = vim.fs.joinpath(paths.downloads, filename)
    pcall(progress.install_progress, 'Downloading Apache Maven ' .. version)
    local dl, dl_err = download.download(url, archive, {
      algorithm = 'sha512',
      checksum = sha512,
      on_progress = function(info)
        local text = 'Downloading Apache Maven ' .. version .. ' ' .. platform.human_bytes(info.received or 0)
        if info.total then
          text = text .. ' / ' .. platform.human_bytes(info.total)
        end
        if info.percent then
          text = text .. (' (%d%%)'):format(math.floor(info.percent))
        end
        pcall(progress.install_progress, text, info.percent)
      end,
      http_text = opts.http_text,
      transport = opts.transport,
      total_size = opts.total_size,
      no_head = opts.no_head,
      stall_timeout = opts.stall_timeout,
    })
    if not dl then
      pcall(progress.finish_install_progress, 'Apache Maven download failed: ' .. tostring(dl_err), vim.log.levels.ERROR)
      return nil, dl_err
    end
    pcall(progress.install_progress, 'Installing Apache Maven ' .. version)
    local installed, install_err = M.install_from_archive(archive, version, {
      checksum = dl.checksum,
      force = opts.force == true,
      record = true,
    })
    if not installed then
      pcall(progress.finish_install_progress, 'Apache Maven installation failed: ' .. tostring(install_err), vim.log.levels.ERROR)
      return nil, install_err
    end
    pcall(
      progress.finish_install_progress,
      ('Installed Apache Maven %s at %s'):format(version, installed.path),
      vim.log.levels.INFO
    )
    installed.cached = dl.cached == true
    installed.archive = archive
    return installed
  end)
  if lock == nil and lock_err ~= nil then
    return nil, lock_err
  end
  return lock
end

--- Whether :NbInstall should install managed Maven for the current config.
--- @param cfg table|nil
--- @return boolean
function M.needs_managed_install(cfg)
  cfg = cfg or {}
  if not (cfg.features and cfg.features.maven) then
    return false
  end
  local maven_cfg = type(cfg.maven) == 'table' and cfg.maven or {}
  if maven_cfg.executable ~= nil and maven_cfg.executable ~= '' then
    return false
  end
  if vim.fn.exepath(maven_exe_name()) ~= '' then
    return false
  end
  for _, env_name in ipairs({ 'MAVEN_HOME', 'M2_HOME' }) do
    local home = vim.env[env_name]
    if type(home) == 'string' and home ~= '' then
      local candidate = vim.fs.joinpath(vim.fn.expand(home), 'bin', maven_exe_name())
      if is_executable(candidate) then
        return false
      end
    end
  end
  return M.find_managed() == nil
end

return M
