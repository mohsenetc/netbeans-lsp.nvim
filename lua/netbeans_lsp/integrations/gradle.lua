--- Gradle integration backed by stevearc/overseer.nvim.
---
--- Detects Gradle projects (Groovy and Kotlin DSL), project wrappers and
--- wrapper versions, shares the NetBeans importer's runtime JDK resolver,
--- gates build execution on the plugin trust policy, registers picker tasks
--- with Overseer, discovers additional tasks on demand, and exposes task
--- cancellation/output through Overseer. User configuration and keymaps are
--- left intact; generated state and caches stay under Neovim's directories.

local M = {}

local uv = vim.uv or vim.loop
local activation = require('netbeans_lsp.activation')
local config = require('netbeans_lsp.config')
local gradle_core = require('netbeans_lsp.gradle')
local jdk = require('netbeans_lsp.jdk')
local root_mod = require('netbeans_lsp.root')

local active_cfg ---@type table|nil
local setup_generation = 0
local keymap_owned = {}
local overseer_registered = false
local discovery_cache = {}
local discovery_cache_sequence = 0
local discovery_job_sequence = 0
local active_discoveries = {}

M.STANDARD_TASKS = {
  {
    name = 'build',
    description = 'Assembles and tests this project.',
    group = 'Build tasks',
  },
  {
    name = 'test',
    description = 'Runs the test suite.',
    group = 'Verification tasks',
  },
  {
    name = 'run',
    description = 'Runs this project as a JVM application.',
    group = 'Application tasks',
  },
  {
    name = 'clean',
    description = 'Deletes the build directory.',
    group = 'Build tasks',
  },
}

local GRADLE_OWNER_FILES = {
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
  'gradle.properties',
  'gradle/libs.versions.toml',
  'gradle/wrapper/gradle-wrapper.properties',
  'gradle-wrapper.properties',
  '.java-version',
  '.sdkmanrc',
}

local GRADLE_FINGERPRINT_FILES = {
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
  'gradle.properties',
  'gradle/libs.versions.toml',
  'gradle/wrapper/gradle-wrapper.properties',
  'gradle-wrapper.properties',
}

local function notify(text, level)
  vim.notify('NetBeans LSP: ' .. text, level or vim.log.levels.INFO)
end

local function configured_gradle_cfg(explicit)
  if explicit ~= nil then
    return explicit
  end
  if active_cfg then
    return active_cfg
  end
  local ok, plugin = pcall(require, 'netbeans_lsp')
  if ok and type(plugin) == 'table' then
    if type(plugin.config) == 'table' then
      if plugin.config.setup_error then
        return nil
      end
      local options = plugin.config.options
      if
        type(options) == 'table'
        and type(options.features) == 'table'
        and options.features.gradle == true
      then
        return options
      end
      return nil
    end
    return config.resolve({ profile = 'full' })
  end
  return config.resolve({ profile = 'full' })
end

local function is_file(path)
  local st = uv.fs_stat(path)
  return st ~= nil and st.type == 'file'
end

local function is_directory(path)
  local st = uv.fs_stat(path)
  return st ~= nil and st.type == 'directory'
end

local function is_executable(path)
  return type(path) == 'string' and path ~= '' and is_file(path) and vim.fn.executable(path) == 1
end

local function is_absolute_path(path)
  return path:match('^/') ~= nil or path:match('^%a:[/\\]') ~= nil
end

local function canonical(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local normalized = root_mod.abspath(vim.fn.expand(path))
  return uv.fs_realpath(normalized) or normalized
end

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
    return real
  end
  local dir = vim.fs.dirname(real)
  if dir and dir ~= '' then
    return dir
  end
  return nil
end

local function trim_quotes(value)
  value = vim.trim(value or '')
  if #value >= 2 then
    local first, last = value:sub(1, 1), value:sub(-1)
    if (first == '"' and last == '"') or (first == "'" and last == "'") then
      value = value:sub(2, -2)
    end
  end
  return value
end

--- Split a command line into Gradle arguments without invoking a shell.
--- Supports single/double quotes and backslash escapes; returns nil, err on
--- an unterminated quote.
--- @param input string
--- @return string[]|nil args
--- @return string|nil err
function M.split_args(input)
  if type(input) ~= 'string' then
    return {}
  end
  local args = {}
  local current = nil
  local quote = nil
  local index = 1
  while index <= #input do
    local char = input:sub(index, index)
    if quote then
      if char == quote then
        quote = nil
      elseif char == '\\' and quote == '"' and index < #input then
        index = index + 1
        current = (current or '') .. input:sub(index, index)
      else
        current = (current or '') .. char
      end
    elseif char == '"' or char == "'" then
      quote = char
      current = current or ''
    elseif char == '\\' and index < #input then
      index = index + 1
      current = (current or '') .. input:sub(index, index)
    elseif char:match('%s') then
      if current ~= nil then
        args[#args + 1] = current
        current = nil
      end
    else
      current = (current or '') .. char
    end
    index = index + 1
  end
  if quote then
    return nil, 'unterminated quote in Gradle arguments'
  end
  if current ~= nil then
    args[#args + 1] = current
  end
  return args
end

local function normalize_args(args)
  if type(args) == 'string' then
    return M.split_args(args)
  end
  if type(args) ~= 'table' then
    return nil, 'Gradle task arguments must be a string or a list of strings'
  end
  local out = {}
  for _, arg in ipairs(args) do
    if type(arg) ~= 'string' then
      return nil, 'Gradle task arguments must be strings'
    end
    out[#out + 1] = arg
  end
  return out
end

local function wrapper_name()
  return vim.fn.has('win32') == 1 and 'gradlew.bat' or 'gradlew'
end

local function gradle_exe_name()
  return vim.fn.has('win32') == 1 and 'gradle.bat' or 'gradle'
end

--- Locate a Gradle wrapper from a starting directory or buffer, stopping at a
--- Git boundary. Returns the wrapper and the directory containing it, even if
--- the script is not executable so callers can report an actionable error.
--- @param start string|integer|nil
--- @return string|nil wrapper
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
    root = is_directory(abs) and abs or vim.fs.dirname(abs)
  else
    root = vim.uv.cwd()
  end
  local current = canonical(root) or root
  local name = wrapper_name()
  while current and current ~= '' do
    local candidate = vim.fs.joinpath(current, name)
    if is_file(candidate) then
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

local function project_from_dir(root, info, nearest, raw_root)
  local root_abs = canonical(root) or root
  local build_files = {}
  local settings_file
  local build_file
  local has_groovy = false
  local has_kotlin = false
  for _, name in ipairs({
    'settings.gradle',
    'settings.gradle.kts',
    'build.gradle',
    'build.gradle.kts',
  }) do
    local path = vim.fs.joinpath(root_abs, name)
    if is_file(path) then
      build_files[#build_files + 1] = path
      if name:match('%.kts$') then
        has_kotlin = true
      else
        has_groovy = true
      end
      if name:match('^settings%.gradle') and not settings_file then
        settings_file = path
      elseif name:match('^build%.gradle') and not build_file then
        build_file = path
      end
    end
  end
  local dsl
  if has_groovy and has_kotlin then
    dsl = 'mixed'
  elseif has_kotlin then
    dsl = 'kotlin'
  elseif has_groovy then
    dsl = 'groovy'
  end

  local search_start = nearest or root_abs
  local wrapper, wrapper_root = M.find_wrapper(search_start)
  if not wrapper and canonical(search_start) ~= root_abs then
    wrapper, wrapper_root = M.find_wrapper(root_abs)
  end
  local wrapper_props
  if wrapper_root then
    wrapper_props = jdk.gradle_wrapper(wrapper_root)
  end
  if not wrapper_props then
    wrapper_props = jdk.gradle_wrapper(root_abs)
  end
  return {
    root = root_abs,
    raw_root = raw_root or root_abs,
    kind = 'gradle',
    info = info,
    nearest_build_dir = canonical(nearest or root_abs) or (nearest or root_abs),
    build_files = build_files,
    build_file = build_file,
    settings_file = settings_file,
    dsl = dsl,
    wrapper = wrapper,
    wrapper_root = wrapper_root,
    wrapper_executable = wrapper ~= nil and is_executable(wrapper),
    wrapper_version = wrapper_props and wrapper_props.version or nil,
    wrapper_properties = wrapper_props and wrapper_props.file or nil,
  }
end

--- Resolve a Gradle project from a buffer, file path, directory, or nil for
--- the current buffer/cwd. Subprojects resolve to their settings root and
--- nested independent builds keep their own root through root.lua.
--- @param source integer|string|nil
--- @return table|nil project
function M.resolve_project(source)
  if source == nil or source == '' then
    source = 0
  end
  local info = root_mod.resolve(source)
  local raw_root = info and info.root
  if not raw_root then
    local path
    if type(source) == 'number' then
      if vim.api.nvim_buf_is_valid(source) then
        local name = vim.api.nvim_buf_get_name(source)
        if type(name) == 'string' and name ~= '' then
          path = name
        end
      end
    elseif type(source) == 'string' then
      path = source
    end
    local dir
    if path then
      local abs = canonical(path) or root_mod.abspath(path)
      dir = is_directory(abs) and abs or vim.fs.dirname(abs)
    else
      dir = canonical(vim.uv.cwd()) or vim.uv.cwd()
    end
    if dir and jdk.is_gradle_root(dir) then
      raw_root = dir
      info = {
        root = dir,
        kind = 'gradle',
        markers = {},
        nearest_build_dir = dir,
      }
    end
  end
  if not raw_root then
    return nil
  end
  local kind = info and info.kind
  if kind ~= 'gradle' and not jdk.is_gradle_root(raw_root) then
    return nil
  end
  local nearest = (info and info.nearest_build_dir) or raw_root
  return project_from_dir(raw_root, info, nearest, raw_root)
end

local function nearest_build_dir_between(dir, root)
  local current = canonical(dir) or dir
  local root_resolved = canonical(root) or root
  while current and current ~= '' do
    if
      is_file(vim.fs.joinpath(current, 'settings.gradle'))
      or is_file(vim.fs.joinpath(current, 'settings.gradle.kts'))
      or is_file(vim.fs.joinpath(current, 'build.gradle'))
      or is_file(vim.fs.joinpath(current, 'build.gradle.kts'))
    then
      return current
    end
    if current == root_resolved then
      break
    end
    local parent = vim.fs.dirname(current)
    if not parent or parent == current or not root_mod.is_ancestor(root_resolved, parent) then
      break
    end
    current = parent
  end
  return root_resolved
end

--- Resolve the actual Gradle build/settings root for a launch directory or
--- project-directory selector. Gradle searches parent directories for
--- settings.gradle[.kts] even across Git boundaries, so trust must include
--- that enclosing build rather than only the selected subdirectory.
--- @param dir string|nil
--- @return table|nil project
local function resolve_project_for_dir(dir)
  if type(dir) ~= 'string' or dir == '' then
    return nil
  end
  local abs = canonical(dir) or root_mod.abspath(dir)
  local current = abs
  while current and current ~= '' do
    if
      is_file(vim.fs.joinpath(current, 'settings.gradle'))
      or is_file(vim.fs.joinpath(current, 'settings.gradle.kts'))
    then
      local nearest = nearest_build_dir_between(abs, current)
      return project_from_dir(current, nil, nearest, current)
    end
    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      break
    end
    current = parent
  end
  local project = M.resolve_project(abs)
  if project then
    return project
  end
  if is_directory(abs) then
    return project_from_dir(abs, nil, abs, abs)
  end
  return nil
end

--- Resolve the Gradle executable for a project.
--- Precedence: project wrapper (`gradlew`), `GRADLE_HOME`, `gradle` on PATH.
--- A present but non-executable wrapper is an error instead of silently using
--- a different Gradle version.
--- @param project table|string|nil
--- @param opts table|nil { search_start = string, cfg = table }
--- @return table|nil { executable, source, wrapper?, wrapper_root?, wrapper_version? }
--- @return string|nil err
function M.resolve_executable(project, opts)
  opts = opts or {}
  local search_start = opts.search_start
  if not search_start then
    if type(project) == 'table' then
      search_start = project.nearest_build_dir or project.root
    else
      search_start = project
    end
  end
  local wrapper, wrapper_root = M.find_wrapper(search_start)
  if not wrapper and type(project) == 'table' and project.wrapper then
    wrapper, wrapper_root = project.wrapper, project.wrapper_root
  end
  if wrapper then
    if not is_executable(wrapper) then
      return nil, 'Gradle wrapper is not executable: ' .. wrapper
    end
    local props = wrapper_root and jdk.gradle_wrapper(wrapper_root) or nil
    if not props and type(project) == 'table' then
      props = jdk.gradle_wrapper(project.root)
    end
    return {
      executable = wrapper,
      source = 'gradlew',
      wrapper = true,
      wrapper_root = wrapper_root,
      wrapper_version = (props and props.version) or (type(project) == 'table' and project.wrapper_version) or nil,
      wrapper_properties = (props and props.file) or (type(project) == 'table' and project.wrapper_properties) or nil,
    }
  end
  local exe_name = gradle_exe_name()
  local gradle_home = vim.env.GRADLE_HOME
  if type(gradle_home) == 'string' and gradle_home ~= '' then
    local candidate = vim.fs.joinpath(vim.fn.expand(gradle_home), 'bin', exe_name)
    if is_executable(candidate) then
      return { executable = candidate, source = 'GRADLE_HOME' }
    end
  end
  local on_path = vim.fn.exepath(exe_name)
  if on_path ~= '' and is_executable(on_path) then
    return { executable = on_path, source = 'PATH (' .. exe_name .. ')' }
  end
  return nil,
    ('Gradle executable not found. Add a project %s wrapper or install Gradle (%s) on PATH/GRADLE_HOME.'):format(
      wrapper_name(),
      exe_name
    )
end

local function snapshot_jdk_opts(opts)
  if type(opts) ~= 'table' then
    return nil
  end
  local snapshot = {}
  local any = false
  if type(opts.dirs) == 'table' then
    snapshot.dirs = vim.deepcopy(opts.dirs)
    any = true
  end
  for _, key in ipairs({ 'scan_system', 'toolchains', 'include_env', 'allow_fallback' }) do
    if type(opts[key]) == 'boolean' then
      snapshot[key] = opts[key]
      any = true
    end
  end
  return any and snapshot or nil
end

local function launch_env(java_home)
  if type(java_home) ~= 'string' or java_home == '' then
    return {}
  end
  local separator = vim.fn.has('win32') == 1 and ';' or ':'
  local bin = vim.fs.joinpath(java_home, 'bin')
  local path = vim.env.PATH or ''
  return {
    JAVA_HOME = java_home,
    PATH = path ~= '' and (bin .. separator .. path) or bin,
  }
end

--- Resolve the Gradle runtime JDK with the exact shared logic used by the
--- NetBeans importer, falling back to the server JDK for effective=server.
--- @param cfg table|nil
--- @param root string|nil
--- @param opts table|nil { jdk_opts = table, ensure_jdk = boolean }
--- @return table resolution
function M.resolve_jdk(cfg, root, opts)
  opts = opts or {}
  cfg = cfg or {}
  local ensure_jdk = opts.ensure_jdk ~= false
  local runtime = gradle_core.resolve_runtime(cfg, root, {
    resolve_from_cfg = true,
    resolve_default = true,
    jdk_opts = opts.jdk_opts,
    ensure = ensure_jdk,
    wrapper_version = opts.wrapper_version,
    wrapper_file = opts.wrapper_file,
    wrapper_override = opts.wrapper_override,
  })
  if runtime and runtime.error then
    return runtime
  end
  if runtime and runtime.effective == 'gradle_jdk' and runtime.home then
    runtime.jdk_home = runtime.home
    return runtime
  end

  local server = jdk.resolve_server(cfg, opts.jdk_opts or {})
  if type(server) == 'table' and server.error then
    if runtime then
      runtime.error = server.error
      return runtime
    end
    return { error = server.error, effective = 'server' }
  end
  if not (type(server) == 'table' and server.home) then
    local err = 'no Gradle JDK or server JDK available'
    if runtime then
      runtime.error = err
      return runtime
    end
    return { error = err, effective = 'server' }
  end
  local resolution = runtime or {}
  resolution.effective = 'server'
  resolution.home = server.home
  resolution.jdk_home = server.home
  resolution.info = server.info
  resolution.major = server.major or (server.info and server.info.major)
  resolution.source = server.source or 'server'
  if resolution.notes == nil then
    resolution.notes = server.notes
  end
  resolution.server = server
  return resolution
end

local function selector_owner_dir(path)
  local st = uv.fs_stat(path)
  if st and st.type == 'directory' then
    return canonical(path) or path
  end
  local dir = vim.fs.dirname(path)
  return canonical(dir) or dir or path
end

local function resolve_selector_path(raw, base_cwd)
  if is_absolute_path(raw) then
    return root_mod.abspath(raw)
  end
  return root_mod.abspath(vim.fs.joinpath(base_cwd or vim.uv.cwd(), raw))
end

local function parse_selectors(args, base_cwd)
  local selectors = {
    project_dirs = {},
    build_files = {},
    settings_files = {},
    init_scripts = {},
    include_builds = {},
    gradle_user_homes = {},
  }
  local function add(kind, raw, option)
    local value = trim_quotes(raw)
    if value == '' then
      return nil, ('incomplete %s option in Gradle arguments'):format(option)
    end
    selectors[kind][#selectors[kind] + 1] = resolve_selector_path(value, base_cwd)
    return true
  end

  local index = 1
  local options_ended = false
  while index <= #args do
    local arg = args[index]
    if options_ended then
      -- Task names and arguments after -- are not parsed as selectors.
    elseif arg == '--' then
      options_ended = true
    else
      local option, raw, kind
      if arg == '-p' or arg == '--project-dir' then
        option, kind = arg, 'project_dirs'
        raw = args[index + 1]
        if type(raw) == 'string' then
          index = index + 1
        else
          return nil, ('incomplete %s option in Gradle arguments'):format(arg)
        end
      elseif arg == '-b' or arg == '--build-file' then
        option, kind = arg, 'build_files'
        raw = args[index + 1]
        if type(raw) == 'string' then
          index = index + 1
        else
          return nil, ('incomplete %s option in Gradle arguments'):format(arg)
        end
      elseif arg == '-c' or arg == '--settings-file' then
        option, kind = arg, 'settings_files'
        raw = args[index + 1]
        if type(raw) == 'string' then
          index = index + 1
        else
          return nil, ('incomplete %s option in Gradle arguments'):format(arg)
        end
      elseif arg == '-I' or arg == '--init-script' then
        option, kind = arg, 'init_scripts'
        raw = args[index + 1]
        if type(raw) == 'string' then
          index = index + 1
        else
          return nil, ('incomplete %s option in Gradle arguments'):format(arg)
        end
      elseif arg == '--include-build' then
        option, kind = arg, 'include_builds'
        raw = args[index + 1]
        if type(raw) == 'string' then
          index = index + 1
        else
          return nil, ('incomplete %s option in Gradle arguments'):format(arg)
        end
      elseif arg == '-g' or arg == '--gradle-user-home' then
        option, kind = arg, 'gradle_user_homes'
        raw = args[index + 1]
        if type(raw) == 'string' then
          index = index + 1
        else
          return nil, ('incomplete %s option in Gradle arguments'):format(arg)
        end
      elseif arg:match('^%-%-project%-dir=') then
        option, kind = '--project-dir', 'project_dirs'
        raw = arg:match('^%-%-project%-dir=(.*)$')
      elseif arg:match('^%-p=') then
        option, kind = '-p=', 'project_dirs'
        raw = arg:match('^%-p=(.*)$')
      elseif arg:sub(1, 2) == '-p' and #arg > 2 then
        option, kind = '-p', 'project_dirs'
        raw = arg:sub(3)
      elseif arg:match('^%-%-build%-file=') then
        option, kind = '--build-file', 'build_files'
        raw = arg:match('^%-%-build%-file=(.*)$')
      elseif arg:match('^%-b=') then
        option, kind = '-b=', 'build_files'
        raw = arg:match('^%-b=(.*)$')
      elseif arg:sub(1, 2) == '-b' and #arg > 2 then
        option, kind = '-b', 'build_files'
        raw = arg:sub(3)
      elseif arg:match('^%-%-settings%-file=') then
        option, kind = '--settings-file', 'settings_files'
        raw = arg:match('^%-%-settings%-file=(.*)$')
      elseif arg:match('^%-c=') then
        option, kind = '-c=', 'settings_files'
        raw = arg:match('^%-c=(.*)$')
      elseif arg:sub(1, 2) == '-c' and #arg > 2 then
        option, kind = '-c', 'settings_files'
        raw = arg:sub(3)
      elseif arg:match('^%-%-init%-script=') then
        option, kind = '--init-script', 'init_scripts'
        raw = arg:match('^%-%-init%-script=(.*)$')
      elseif arg:match('^%-I=') then
        option, kind = '-I=', 'init_scripts'
        raw = arg:match('^%-I=(.*)$')
      elseif arg:sub(1, 2) == '-I' and #arg > 2 then
        option, kind = '-I', 'init_scripts'
        raw = arg:sub(3)
      elseif arg:match('^%-%-include%-build=') then
        option, kind = '--include-build', 'include_builds'
        raw = arg:match('^%-%-include%-build=(.*)$')
      elseif arg:match('^%-%-gradle%-user%-home=') then
        option, kind = '--gradle-user-home', 'gradle_user_homes'
        raw = arg:match('^%-%-gradle%-user%-home=(.*)$')
      elseif arg:match('^%-g=') then
        option, kind = '-g=', 'gradle_user_homes'
        raw = arg:match('^%-g=(.*)$')
      elseif arg:sub(1, 2) == '-g' and #arg > 2 then
        option, kind = '-g', 'gradle_user_homes'
        raw = arg:sub(3)
      end
      if option then
        local ok, err = add(kind, raw, option)
        if not ok then
          return nil, err
        end
      end
    end
    index = index + 1
  end
  return selectors
end

local OWNER_SCAN_IGNORED = {
  ['.git'] = true,
  ['.gradle'] = true,
  ['.idea'] = true,
  ['node_modules'] = true,
  ['build'] = true,
  ['out'] = true,
  ['target'] = true,
  ['dist'] = true,
}

local function collect_owner_files_for_root(root)
  local files = {}
  local seen_files = {}
  local seen_dirs = {}
  local scanned_dirs = 0
  local function add_file(path)
    if type(path) ~= 'string' or path == '' then
      return
    end
    local canonical_path = canonical(path) or path
    if not seen_files[canonical_path] and uv.fs_stat(path) then
      if #files >= 512 then
        return
      end
      seen_files[canonical_path] = true
      files[#files + 1] = path
    end
  end
  local function scan(dir, depth)
    if depth > 4 or scanned_dirs >= 128 then
      return
    end
    local real = canonical(dir) or dir
    if seen_dirs[real] then
      return
    end
    seen_dirs[real] = true
    scanned_dirs = scanned_dirs + 1
    for _, rel in ipairs(GRADLE_OWNER_FILES) do
      add_file(vim.fs.joinpath(dir, rel))
    end
    if depth >= 4 then
      return
    end
    local handle = uv.fs_scandir(dir)
    if not handle then
      return
    end
    local children = {}
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if not name:match('^%.') and not OWNER_SCAN_IGNORED[name] then
        local child = vim.fs.joinpath(dir, name)
        local st = uv.fs_stat(child)
        if st and st.type == 'directory' and (kind == 'directory' or kind == 'link') then
          children[#children + 1] = child
        end
      end
    end
    table.sort(children)
    for _, child in ipairs(children) do
      scan(child, depth + 1)
      if scanned_dirs >= 128 then
        break
      end
    end
  end
  scan(root, 0)
  return files
end

local function parse_system_property_user_home(args)
  local value
  if type(args) ~= 'table' then
    return nil
  end
  local function set_value(raw)
    if type(raw) ~= 'string' then
      return
    end
    local trimmed = trim_quotes(raw)
    if trimmed ~= '' then
      value = trimmed
    end
  end
  local index = 1
  while index <= #args do
    local arg = args[index]
    if type(arg) == 'string' then
      local attached = arg:match('^%-Dgradle%.user%.home=(.*)$')
      if attached ~= nil then
        set_value(attached)
      elseif arg == '-D' then
        local next_arg = args[index + 1]
        if type(next_arg) == 'string' then
          local next_attached = next_arg:match('^gradle%.user%.home=(.*)$')
          if next_attached ~= nil then
            set_value(next_attached)
            index = index + 1
          elseif next_arg == 'gradle.user.home' and type(args[index + 2]) == 'string' and not args[index + 2]:match('^%-') then
            set_value(args[index + 2])
            index = index + 2
          end
        end
      elseif arg == '-Dgradle.user.home' and type(args[index + 1]) == 'string' then
        local next_arg = args[index + 1]
        if not next_arg:match('^%-') then
          set_value(next_arg)
          index = index + 1
        end
      elseif arg == '--system-prop' then
        local next_arg = args[index + 1]
        if type(next_arg) == 'string' then
          local next_attached = next_arg:match('^gradle%.user%.home=(.*)$')
          if next_attached ~= nil then
            set_value(next_attached)
            index = index + 1
          elseif next_arg == 'gradle.user.home' and type(args[index + 2]) == 'string' and not args[index + 2]:match('^%-') then
            set_value(args[index + 2])
            index = index + 2
          end
        end
      elseif arg:match('^%-%-system%-prop=') then
        local option_value = arg:match('^%-%-system%-prop=(.*)$')
        local attached_value = option_value:match('^gradle%.user%.home=(.*)$')
        if attached_value ~= nil then
          set_value(attached_value)
        elseif
          option_value == 'gradle.user.home'
          and type(args[index + 1]) == 'string'
          and not args[index + 1]:match('^%-')
        then
          set_value(args[index + 1])
          index = index + 1
        end
      end
    end
    index = index + 1
  end
  return value
end

local function parse_env_opts_user_home()
  local value
  for _, env_name in ipairs({ 'JAVA_OPTS', 'GRADLE_OPTS' }) do
    local raw = vim.env[env_name]
    if type(raw) == 'string' and raw ~= '' then
      local tokens = M.split_args(raw) or {}
      local parsed = parse_system_property_user_home(tokens)
      if parsed then
        value = parsed
      end
    end
  end
  return value
end

--- Resolve Gradle's effective user home using Gradle's precedence:
--- -g/--gradle-user-home > -Dgradle.user.home > GRADLE_USER_HOME > ~/.gradle.
--- @param args string[]
--- @param selectors table
--- @param base_cwd string
--- @return table|nil { path, source, explicit }
local function resolve_gradle_user_home(args, selectors, base_cwd)
  local function resolve_home(value)
    local trimmed = trim_quotes(value)
    if trimmed == '' then
      return nil
    end
    return resolve_selector_path(trimmed, base_cwd)
  end
  local home
  local source
  local env_home = vim.env.GRADLE_USER_HOME
  if type(env_home) == 'string' and env_home ~= '' then
    local resolved = resolve_home(env_home)
    if resolved then
      home = resolved
      source = 'GRADLE_USER_HOME'
    end
  end
  local env_system_prop = parse_env_opts_user_home()
  if env_system_prop then
    local resolved = resolve_home(env_system_prop)
    if resolved then
      home = resolved
      source = '-Dgradle.user.home (JVM options)'
    end
  end
  local cli_system_prop = parse_system_property_user_home(args)
  if cli_system_prop then
    local resolved = resolve_home(cli_system_prop)
    if resolved then
      home = resolved
      source = '-Dgradle.user.home'
    end
  end
  local cli_dirs = selectors and selectors.gradle_user_homes or {}
  if #cli_dirs > 0 then
    home = cli_dirs[#cli_dirs]
    source = '-g/--gradle-user-home'
  end
  if not home then
    local user_home = vim.env.HOME
    if type(user_home) ~= 'string' or user_home == '' then
      user_home = vim.fn.expand('~')
    end
    if type(user_home) == 'string' and user_home ~= '' then
      home = resolve_selector_path('.gradle', user_home)
      source = 'default'
    end
  end
  if not home then
    return nil
  end
  return {
    path = canonical(home) or root_mod.abspath(home),
    source = source or 'default',
    explicit = source ~= nil and source ~= 'default',
  }
end

local function normal_gradle_user_home()
  local user_home = vim.env.HOME
  if type(user_home) ~= 'string' or user_home == '' then
    user_home = vim.fn.expand('~')
  end
  if type(user_home) ~= 'string' or user_home == '' then
    return nil
  end
  return canonical(vim.fs.joinpath(user_home, '.gradle'))
end

local function gradle_user_home_files(home)
  local files = {}
  local seen = {}
  local function add(path)
    if not is_file(path) then
      return
    end
    local resolved = canonical(path) or path
    if not seen[resolved] then
      seen[resolved] = true
      files[#files + 1] = path
    end
  end
  add(vim.fs.joinpath(home, 'init.gradle'))
  add(vim.fs.joinpath(home, 'init.gradle.kts'))
  add(vim.fs.joinpath(home, 'gradle.properties'))
  local init_dir = vim.fs.joinpath(home, 'init.d')
  if is_directory(init_dir) then
    local handle = uv.fs_scandir(init_dir)
    if handle then
      local names = {}
      while true do
        local name = uv.fs_scandir_next(handle)
        if not name then
          break
        end
        if name:match('%.gradle$') or name:match('%.gradle%.kts$') then
          names[#names + 1] = name
        end
      end
      table.sort(names)
      for _, name in ipairs(names) do
        add(vim.fs.joinpath(init_dir, name))
      end
    end
  end
  return files
end

local function discovery_context_key_values(root, executable, wrapper_version, cwd, user_home)
  local root_key = type(root) == 'string' and (canonical(root) or root_mod.abspath(root)) or ''
  local executable_key = type(executable) == 'string' and executable ~= ''
      and root_mod.abspath(executable)
    or ''
  local executable_real = executable_key ~= '' and (canonical(executable_key) or executable_key) or ''
  local cwd_key = type(cwd) == 'string' and cwd ~= '' and (canonical(cwd) or root_mod.abspath(cwd)) or ''
  local home_key = type(user_home) == 'string' and user_home ~= ''
      and (canonical(user_home) or root_mod.abspath(user_home))
    or ''
  return vim.fn.sha256(table.concat({
    root_key,
    executable_key,
    executable_real,
    tostring(wrapper_version or ''),
    cwd_key,
    home_key,
  }, '\0'))
end

local function runtime_identity_from_resolution(resolution)
  if type(resolution) ~= 'table' then
    return 'unknown'
  end
  if resolution.home then
    return 'home:' .. (canonical(resolution.home) or resolution.home)
  end
  if resolution.error then
    return 'error:' .. tostring(resolution.requested_major or '') .. ':' .. tostring(resolution.error)
  end
  if resolution.requested_major then
    return 'missing:' .. tostring(resolution.requested_major)
  end
  return 'unknown'
end

local function configured_jdk_hint(cfg, root)
  local explicit = cfg.gradle_jdk
  if type(explicit) == 'function' then
    -- Never invoke the user's dynamic resolver for lookup keys before trust.
    return 'jdk_function:' .. tostring(explicit)
  end
  if type(explicit) == 'table' then
    explicit = explicit.home or explicit.jdk_home or explicit.error or 'table'
  end
  if type(explicit) == 'string' and explicit ~= '' then
    return 'explicit:' .. (canonical(explicit) or root_mod.abspath(explicit))
  end
  if explicit ~= nil and explicit ~= '' then
    return 'invalid:' .. tostring(explicit)
  end
  local jdk_home = cfg.jdk_home
  if type(jdk_home) == 'string' and jdk_home ~= '' then
    return 'jdk_home:' .. (canonical(jdk_home) or root_mod.abspath(jdk_home))
  end
  local env_jdk = vim.env.JAVA_HOME
  if type(env_jdk) == 'string' and env_jdk ~= '' then
    return 'env_java_home:' .. (canonical(env_jdk) or root_mod.abspath(env_jdk))
  end
  return 'auto'
end

local function config_signature(cfg, root)
  cfg = cfg or {}
  local jdk_cfg = type(cfg.jdk) == 'table' and cfg.jdk or {}
  local _ = root
  return vim.fn.sha256(table.concat({
    configured_jdk_hint(cfg, root),
    tostring(jdk_cfg.server_major or ''),
    tostring(jdk_cfg.scan_system),
    tostring(jdk_cfg.toolchains),
    tostring(jdk_cfg.auto_install),
    tostring(cfg.auto_install),
  }, '\0'))
end

local function discovery_context_key_values(root, executable, wrapper_version, cwd, user_home)
  local root_key = type(root) == 'string' and (canonical(root) or root_mod.abspath(root)) or ''
  local executable_key = type(executable) == 'string' and executable ~= ''
      and root_mod.abspath(executable)
    or ''
  local executable_real = executable_key ~= '' and (canonical(executable_key) or executable_key) or ''
  local cwd_key = type(cwd) == 'string' and cwd ~= '' and (canonical(cwd) or root_mod.abspath(cwd)) or ''
  local home_key = type(user_home) == 'string' and user_home ~= ''
      and (canonical(user_home) or root_mod.abspath(user_home))
    or ''
  return vim.fn.sha256(table.concat({
    root_key,
    executable_key,
    executable_real,
    tostring(wrapper_version or ''),
    cwd_key,
    home_key,
  }, '\0'))
end

local function discovery_context_key(prepared)
  local user_home = prepared.gradle_user_home and prepared.gradle_user_home.path or nil
  return discovery_context_key_values(
    prepared.root,
    prepared.executable,
    prepared.wrapper_version,
    prepared.cwd,
    user_home
  )
end

local function full_discovery_key_from_base(
  base_key,
  cfg,
  root,
  generation,
  runtime_identity,
  fingerprint
)
  local config_key = config_signature(cfg, root)
  local gen = generation or setup_generation
  local full_key = vim.fn.sha256(table.concat({
    base_key,
    tostring(runtime_identity or ''),
    config_key,
    tostring(gen),
    tostring(fingerprint or ''),
  }, '\0'))
  return full_key, {
    base_key = base_key,
    runtime_identity = runtime_identity,
    config_signature = config_key,
    generation = gen,
    fingerprint = fingerprint,
  }
end


local function full_discovery_key(prepared, cfg, generation, runtime_identity, fingerprint)
  return full_discovery_key_from_base(
    discovery_context_key(prepared),
    cfg,
    prepared.root,
    generation,
    runtime_identity,
    fingerprint
  )
end

local function project_base_context_key(project, cfg)
  if type(project) ~= 'table' or type(project.root) ~= 'string' then
    return nil
  end
  local executable_info = M.resolve_executable(project, { cfg = cfg or active_cfg or {} })
  local executable = executable_info and executable_info.executable or ''
  local wrapper_version = (executable_info and executable_info.wrapper_version)
    or project.wrapper_version
    or nil
  local user_home = resolve_gradle_user_home({}, {}, project.root)
  return discovery_context_key_values(
    project.root,
    executable,
    wrapper_version,
    project.root,
    user_home and user_home.path
  )
end

local function project_owner_files(project)
  local files = {}
  local seen = {}
  local function add(path)
    if type(path) ~= 'string' or path == '' then
      return
    end
    local canonical_path = canonical(path) or path
    if not seen[canonical_path] and uv.fs_stat(path) then
      seen[canonical_path] = true
      files[#files + 1] = path
    end
  end
  if type(project) ~= 'table' or type(project.root) ~= 'string' then
    return files
  end
  for _, file in ipairs(collect_owner_files_for_root(project.root)) do
    add(file)
  end
  if type(project.build_files) == 'table' then
    for _, path in ipairs(project.build_files) do
      add(path)
    end
  end
  add(project.wrapper_properties)
  if project.wrapper then
    add(project.wrapper)
  end
  return files
end

local function compute_trust_roots(prepared, cfg)
  cfg = cfg or {}
  local roots = {}
  local seen = {}
  local scopes = {}
  local scope_seen = {}

  local function add_unique(list, seen_set, path)
    if type(path) ~= 'string' or path == '' then
      return nil
    end
    local resolved = canonical(path) or path
    if not seen_set[resolved] then
      seen_set[resolved] = true
      list[#list + 1] = resolved
    end
    return resolved
  end

  local function add_root(path)
    return add_unique(roots, seen, path)
  end

  local function add_scope(path)
    if type(path) ~= 'string' or path == '' then
      return
    end
    local resolved = canonical(path) or path
    if not scope_seen[resolved] then
      scope_seen[resolved] = true
      scopes[#scopes + 1] = resolved
    end
  end

  local function covered_by_scopes(path)
    for _, scope in ipairs(scopes) do
      if root_mod.is_ancestor(scope, path) then
        return true
      end
    end
    return false
  end

  local function add_extra(path)
    if type(path) ~= 'string' or path == '' then
      return
    end
    local resolved = canonical(path) or path
    local explicitly_denied = activation.get_decision(resolved, cfg) == false
    if not covered_by_scopes(resolved) or explicitly_denied then
      add_root(resolved)
    end
  end

  local function add_directory_build_owners(dir)
    for _, file in ipairs(collect_owner_files_for_root(dir)) do
      add_extra(vim.fs.dirname(file))
      add_extra(real_owner_for_path(file))
    end
  end

  local context_project = prepared.context_project
  local effective_project = prepared.project
  local primary_root = context_project and context_project.root or (effective_project and effective_project.root)
  if primary_root then
    add_root(primary_root)
    add_scope(primary_root)
  end
  if effective_project and effective_project.root then
    local effective_root = canonical(effective_project.root) or effective_project.root
    add_extra(effective_root)
    add_scope(effective_root)
  end

  local function add_project_owners(project)
    if type(project) ~= 'table' then
      return
    end
    for _, file in ipairs(project_owner_files(project)) do
      add_extra(vim.fs.dirname(file))
      add_extra(real_owner_for_path(file))
    end
    if project.wrapper then
      add_extra(vim.fs.dirname(project.wrapper))
      add_extra(real_owner_for_path(project.wrapper))
    end
    if project.wrapper_properties then
      add_extra(vim.fs.dirname(project.wrapper_properties))
      add_extra(real_owner_for_path(project.wrapper_properties))
    end
  end

  add_project_owners(context_project)
  if effective_project ~= context_project then
    add_project_owners(effective_project)
  end
  if prepared.wrapper_path then
    add_extra(vim.fs.dirname(prepared.wrapper_path))
    add_extra(real_owner_for_path(prepared.wrapper_path))
  end
  if prepared.wrapper_root then
    add_extra(prepared.wrapper_root)
  end
  if prepared.wrapper_properties then
    add_extra(vim.fs.dirname(prepared.wrapper_properties))
    add_extra(real_owner_for_path(prepared.wrapper_properties))
  end

  local selectors = prepared.selectors
  if type(selectors) == 'table' then
    for _, kind in ipairs({
      'project_dirs',
      'build_files',
      'settings_files',
      'init_scripts',
      'include_builds',
    }) do
      for _, target in ipairs(selectors[kind] or {}) do
        local internal = kind == 'init_scripts'
          and type(prepared.internal_init_scripts) == 'table'
          and prepared.internal_init_scripts[canonical(target) or target]
        if not internal then
          local st = uv.fs_stat(target)
          if st and st.type == 'directory' then
            add_extra(target)
            if kind == 'include_builds' or kind == 'project_dirs' then
              local resolved = canonical(target) or target
              add_scope(resolved)
              add_directory_build_owners(target)
            end
          else
            add_extra(vim.fs.dirname(target) or target)
            add_extra(real_owner_for_path(target))
          end
        end
      end
    end
  end

  local user_home = prepared.gradle_user_home
  if type(user_home) == 'table' and type(user_home.path) == 'string' then
    local home_path = canonical(user_home.path) or user_home.path
    local normal_home = normal_gradle_user_home()
    local is_normal = normal_home ~= nil and home_path == normal_home
    local home_denied = activation.get_decision(home_path, cfg) == false
    local selected_home = user_home.explicit == true and not is_normal
    local require_home_trust = home_denied or selected_home
    local files = require_home_trust and gradle_user_home_files(home_path) or {}
    if require_home_trust then
      -- A user home with no relevant scripts/config is routine and not gated.
      if home_denied or #files > 0 then
        add_extra(home_path)
        add_scope(home_path)
      end
    end
    for _, file in ipairs(files) do
      add_extra(vim.fs.dirname(file))
      add_extra(real_owner_for_path(file))
    end
  end

  return roots
end

local function first_untrusted_root(roots, cfg)
  for _, root in ipairs(roots or {}) do
    if activation.get_decision(root, cfg) ~= true then
      return activation.canonical(root)
    end
  end
  return nil
end

local function notify_untrusted(root)
  notify(
    'project is not trusted: ' .. tostring(root) .. '. Run :NbTrust to allow running Gradle tasks.',
    vim.log.levels.WARN
  )
end

--- Gate Gradle execution on the same trust policy used for activation.
--- Decisions are revalidated after interactive prompts immediately before the
--- trusted continuation runs.
local function gate_trust_roots(roots, cfg, on_trusted, on_denied)
  if type(roots) ~= 'table' or #roots == 0 then
    on_trusted()
    return true
  end
  local synchronous = false
  local allowed = false
  activation.ensure_trusted_roots(roots, cfg, function(trusted)
    local allowed_now = false
    if trusted then
      local denied = first_untrusted_root(roots, cfg)
      if denied then
        notify_untrusted(denied)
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

--- Prepare a Gradle invocation up to executable/selection/trust resolution
--- without resolving or downloading a JDK. This lets callers gate trust before
--- any build configuration or tool provisioning occurs.
--- @param args string|string[]
--- @param opts table|nil { cfg, project, source, path, root, context_root, base_cwd, cwd }
--- @return table|nil prepared
--- @return string|nil err
function M.prepare_invocation(args, opts)
  opts = opts or {}
  local cfg = opts.cfg or active_cfg or {}
  local normalized, arg_err = normalize_args(args)
  if not normalized then
    return nil, arg_err
  end
  if #normalized == 0 then
    return nil, 'no Gradle task or arguments provided'
  end

  local context_project
  if type(opts.project) == 'table' and opts.project.root then
    context_project = opts.project
  elseif type(opts.project) == 'string' and opts.project ~= '' then
    context_project = M.resolve_project(opts.project)
  elseif opts.source ~= nil or opts.path ~= nil then
    context_project = M.resolve_project(opts.source or opts.path)
  elseif type(opts.context_root) == 'string' and opts.context_root ~= '' then
    context_project = M.resolve_project(opts.context_root)
  elseif type(opts.root) == 'string' and opts.root ~= '' then
    context_project = M.resolve_project(opts.root)
  else
    context_project = M.resolve_project(0)
  end
  local context_source
  if context_project then
    context_source = context_project.nearest_build_dir or context_project.root
  end

  local base_cwd = opts.base_cwd or opts.cwd or (context_project and context_project.root) or vim.uv.cwd()
  base_cwd = root_mod.abspath(base_cwd)
  local launch_cwd = root_mod.abspath(opts.cwd or base_cwd)
  -- Relative CLI selectors and relative Gradle user homes are interpreted by
  -- Gradle against the actual child launch cwd, not a separate metadata base.
  local selectors, selector_err = parse_selectors(normalized, launch_cwd)
  if not selectors then
    return nil, selector_err
  end

  local distinct = {}
  local ordered = {}
  local function add_selector_dir(target, label)
    local owner = selector_owner_dir(target)
    local resolved = canonical(owner) or owner
    if not distinct[resolved] then
      distinct[resolved] = label
      ordered[#ordered + 1] = { dir = resolved, label = label }
    end
  end
  for _, target in ipairs(selectors.project_dirs) do
    add_selector_dir(target, '--project-dir ' .. target)
  end
  for _, target in ipairs(selectors.build_files) do
    add_selector_dir(target, '--build-file ' .. target)
  end
  for _, target in ipairs(selectors.settings_files) do
    add_selector_dir(target, '--settings-file ' .. target)
  end
  if #ordered > 1 then
    local labels = {}
    for _, entry in ipairs(ordered) do
      labels[#labels + 1] = entry.label
    end
    return nil,
      'competing Gradle project selectors were provided; refusing to run because the trusted build target is ambiguous: '
        .. table.concat(labels, ', ')
  end

  local selected_dir = ordered[1] and ordered[1].dir or nil
  if selected_dir and not is_directory(selected_dir) then
    return nil, 'Gradle project directory not found: ' .. selected_dir
  end
  local effective_dir
  if selected_dir then
    effective_dir = selected_dir
  elseif opts.cwd ~= nil or opts.base_cwd ~= nil then
    effective_dir = launch_cwd
  end
  local effective_project
  if effective_dir then
    effective_project = resolve_project_for_dir(effective_dir)
  end
  if not effective_project then
    effective_project = context_project
  end
  if not effective_project then
    return nil, 'no Gradle project found for the current buffer/directory'
  end
  if not context_source then
    context_source = effective_project.nearest_build_dir or effective_project.root
  end

  local search_start = (context_project and (context_project.nearest_build_dir or context_project.root))
    or effective_project.nearest_build_dir
    or effective_project.root
  local executable, exec_err = M.resolve_executable(context_project or effective_project, {
    cfg = cfg,
    search_start = search_start,
  })
  if not executable and context_project and effective_project ~= context_project then
    executable, exec_err = M.resolve_executable(effective_project, { cfg = cfg })
  end
  if not executable then
    return nil, exec_err
  end

  local internal_init_scripts = nil
  if type(opts.internal_init_scripts) == 'table' then
    internal_init_scripts = {}
    for _, path in ipairs(opts.internal_init_scripts) do
      if type(path) == 'string' and path ~= '' then
        local resolved = canonical(path) or path
        internal_init_scripts[resolved] = true
      end
    end
  end

  local prepared = {
    args = normalized,
    internal_init_scripts = internal_init_scripts,
    context_project = context_project,
    context_source = context_source,
    context_root = context_project and context_project.root or nil,
    project = effective_project,
    root = effective_project.root,
    nearest_build_dir = effective_project.nearest_build_dir or effective_project.root,
    base_cwd = base_cwd,
    cwd = launch_cwd,
    executable = executable.executable,
    executable_source = executable.source,
    wrapper = executable.wrapper == true,
    wrapper_path = executable.wrapper == true and executable.executable or nil,
    wrapper_root = executable.wrapper_root,
    wrapper_version = executable.wrapper_version
      or effective_project.wrapper_version
      or (context_project and context_project.wrapper_version)
      or nil,
    wrapper_properties = executable.wrapper_properties
      or effective_project.wrapper_properties
      or (context_project and context_project.wrapper_properties)
      or nil,
    dsl = effective_project.dsl or (context_project and context_project.dsl),
    selectors = selectors,
    gradle_user_home = resolve_gradle_user_home(normalized, selectors, launch_cwd),
  }
  prepared.trust_roots = compute_trust_roots(prepared, cfg)
  return prepared
end

--- Attach the shared JDK resolution and process-local environment to a
--- prepared invocation.
--- @param prepared table
--- @param opts table|nil { cfg, jdk_opts, ensure_jdk }
--- @return table|nil invocation
--- @return string|nil err
function M.resolve_prepared(prepared, opts)
  opts = opts or {}
  local cfg = opts.cfg or active_cfg or {}
  local resolution = M.resolve_jdk(cfg, prepared.root, {
    jdk_opts = opts.jdk_opts,
    ensure_jdk = opts.ensure_jdk,
    wrapper_version = prepared.wrapper_version,
    wrapper_file = prepared.wrapper_properties,
    wrapper_override = prepared.wrapper == true,
  })
  if not resolution or resolution.error then
    local detail = resolution and resolution.error or 'could not resolve Gradle JDK'
    if type(detail) == 'string' and detail:find('Gradle JDK:', 1, true) == 1 then
      return nil, detail
    end
    return nil, 'Gradle JDK: ' .. tostring(detail)
  end
  if not resolution.home then
    return nil, 'Gradle JDK: no Java runtime resolved'
  end
  local invocation = vim.tbl_extend('force', {}, prepared)
  invocation.jdk = resolution
  invocation.java_home = resolution.home
  invocation.major = resolution.major or (resolution.info and resolution.info.major)
  invocation.env = launch_env(resolution.home)
  invocation.jdk_opts_snapshot = snapshot_jdk_opts(opts.jdk_opts or prepared.jdk_opts_snapshot)
  invocation.trust_roots = compute_trust_roots(invocation, cfg)
  return invocation
end

--- Resolve a complete Gradle invocation (project, executable, JDK, env, trust
--- roots). Does not gate trust; callers performing execution must validate
--- `invocation.trust_roots` with the activation trust policy.
--- @param args string|string[]
--- @param opts table|nil
--- @return table|nil invocation
--- @return string|nil err
function M.resolve_invocation(args, opts)
  opts = opts or {}
  local prepared, err = M.prepare_invocation(args, opts)
  if not prepared then
    return nil, err
  end
  if opts.skip_jdk then
    return prepared
  end
  return M.resolve_prepared(prepared, opts)
end

--- Parse `gradle tasks --all` output into task definitions.
--- @param output string|nil
--- @return table[] tasks { name, description?, group }
function M.parse_tasks(output)
  local lines = {}
  for line in (tostring(output or '') .. '\n'):gmatch('(.-)\n') do
    line = line:gsub('\r$', '')
    line = line:gsub('\27%[[%d;?]*[A-Za-z]', '')
    lines[#lines + 1] = line
  end
  local tasks = {}
  local seen = {}
  local group = nil
  local previous_nonempty = nil
  for index, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    local next_trimmed = lines[index + 1] and vim.trim(lines[index + 1]) or ''
    if trimmed ~= '' and trimmed:match('^%-+$') then
      group = previous_nonempty
    elseif trimmed == '' then
      -- blank separator
    elseif next_trimmed:match('^%-+$') then
      -- group header, underlined on the next line
    elseif group == 'Rules' or trimmed:match('^To see ') or trimmed:match('^Pattern:') then
      if group == 'Rules' then
        break
      end
    elseif group then
      local name, description = trimmed:match('^([%w_:%.%-]+)%s+%-%s*(.*)$')
      if not name then
        name = trimmed:match('^([%w_:%.%-]+)$')
        description = nil
      end
      if name and not seen[name] then
        seen[name] = true
        tasks[#tasks + 1] = {
          name = name,
          description = description and description ~= '' and description or nil,
          group = group,
        }
      end
    end
    if trimmed ~= '' then
      previous_nonempty = trimmed
    end
    local _ = index
  end
  return tasks
end

local function file_fingerprint(path)
  local st = uv.fs_stat(path)
  if not st then
    return '-'
  end
  local mtime = st.mtime or {}
  return tostring(mtime.sec or 0) .. '.' .. tostring(mtime.nsec or 0) .. ':' .. tostring(st.size or 0)
end

local function project_fingerprint(root)
  local parts = {}
  local files = collect_owner_files_for_root(root)
  table.sort(files)
  for _, path in ipairs(files) do
    local rel = path
    if root and path:sub(1, #root + 1) == root .. '/' then
      rel = path:sub(#root + 2)
    end
    parts[#parts + 1] = rel .. '=' .. file_fingerprint(path) .. '@' .. tostring(uv.fs_realpath(path) or '')
  end
  if #parts == 0 then
    for _, rel in ipairs(GRADLE_FINGERPRINT_FILES) do
      local path = vim.fs.joinpath(root, rel)
      parts[#parts + 1] = rel .. '=' .. file_fingerprint(path)
    end
  end
  return vim.fn.sha256(table.concat(parts, '|'))
end

local function cached_tasks(project, opts)
  if type(project) ~= 'table' or type(project.root) ~= 'string' then
    return nil
  end
  opts = opts or {}
  local cfg = opts.cfg or active_cfg
  if not cfg then
    return nil
  end
  local prepared = M.prepare_invocation({ 'tasks', '--all' }, {
    project = project,
    cfg = cfg,
    base_cwd = opts.base_cwd,
    cwd = opts.cwd,
  })
  if not prepared then
    return nil
  end
  -- Cache lookup must not execute project-supplied JDK binaries before the
  -- project is trusted.
  if first_untrusted_root(prepared.trust_roots, cfg) ~= nil then
    return nil
  end
  local resolution = M.resolve_jdk(cfg, prepared.root, {
    ensure_jdk = false,
    jdk_opts = opts.jdk_opts,
    wrapper_version = prepared.wrapper_version,
    wrapper_file = prepared.wrapper_properties,
    wrapper_override = prepared.wrapper == true,
  })
  local runtime_identity = runtime_identity_from_resolution(resolution)
  local fingerprint = project_fingerprint(project.root)
  local key = full_discovery_key(
    prepared,
    cfg,
    setup_generation,
    runtime_identity,
    fingerprint
  )
  local entry = discovery_cache[key]
  if not entry then
    return nil
  end
  if entry.fingerprint ~= fingerprint then
    discovery_cache[key] = nil
    return nil
  end
  return entry.tasks
end

--- Standard fallback tasks or the latest discovery result for a project.
--- @param project table
--- @param opts table|nil { cfg = table, jdk_opts = table, base_cwd = string, cwd = string }
--- @return table[]
function M.tasks_for(project, opts)
  local cached = cached_tasks(project, opts)
  if cached then
    return vim.deepcopy(cached)
  end
  return M.standard_tasks()
end

--- @return table[]
function M.standard_tasks()
  return vim.deepcopy(M.STANDARD_TASKS)
end

--- Clear cached discovered tasks for a project (or all projects).
--- @param root string|table|nil
function M.clear_task_cache(root)
  if root == nil then
    discovery_cache = {}
    return
  end
  local resolved
  if type(root) == 'table' then
    resolved = root.root
  else
    local project = M.resolve_project(root)
    resolved = project and project.root or canonical(root)
  end
  if resolved then
    resolved = canonical(resolved) or resolved
    for key, entry in pairs(discovery_cache) do
      if entry.root == resolved then
        discovery_cache[key] = nil
      end
    end
  end
end

local function deliver(callback, ...)
  if type(callback) ~= 'function' then
    return
  end
  local ok, err = pcall(callback, ...)
  if not ok then
    notify('Gradle discovery callback failed: ' .. tostring(err), vim.log.levels.WARN)
  end
end

local function deactivate_discovery_job(job)
  if job.active_key and active_discoveries[job.active_key] == job then
    active_discoveries[job.active_key] = nil
  end
end

local function finish_discovery(job, ok, err, tasks, output)
  if job.finished then
    return
  end
  job.finished = true
  deactivate_discovery_job(job)
  if ok and job.cache_key and job.generation == setup_generation then
    discovery_cache_sequence = discovery_cache_sequence + 1
    discovery_cache[job.cache_key] = {
      root = job.root,
      base_key = job.base_context_key,
      runtime_identity = job.runtime_identity,
      config_signature = job.config_signature,
      generation = job.generation,
      fingerprint = job.fingerprint,
      tasks = tasks or {},
      updated_at = os.time(),
      sequence = discovery_cache_sequence,
    }
  end
  local callbacks = job.callbacks
  job.callbacks = {}
  for _, callback in ipairs(callbacks) do
    deliver(callback, ok, err, tasks, output)
  end
end

local function parse_tasks_failure(obj)
  local output = ((obj and obj.stderr) or '') .. '\n' .. ((obj and obj.stdout) or '')
  local detail
  for line in output:gmatch('[^\r\n]+') do
    local trimmed = vim.trim(line)
    if trimmed ~= '' then
      detail = trimmed
      break
    end
  end
  return detail or 'unknown error'
end

--- Discover Gradle tasks on demand by running `tasks --all` with the project's
--- wrapper and shared runtime JDK. Trust is gated before the command starts.
--- Concurrent requests for the same root join one process.
--- @param source table|string|integer|nil project or path
--- @param opts table|function|nil options or callback
--- @param callback fun(ok: boolean, err: string|nil, tasks: table[]|nil, output: string|nil)|nil
--- @return boolean started_or_pending
function M.discover_tasks(source, opts, callback)
  if type(opts) == 'function' then
    callback = opts
    opts = {}
  end
  opts = opts or {}
  local project = type(source) == 'table' and source.root and source or opts.project
  if not project and type(source) == 'string' and source ~= '' then
    project = M.resolve_project(source)
  end
  project = project or M.resolve_project(opts.source or opts.path or 0)
  if not project then
    local err = 'no Gradle project found for the current buffer/directory'
    notify('Gradle: ' .. err, vim.log.levels.WARN)
    deliver(callback, false, err, nil, nil)
    return false
  end
  local cfg = configured_gradle_cfg(opts.cfg)
  if not cfg or not (type(cfg.features) == 'table' and cfg.features.gradle == true) then
    local err = 'Gradle integration is disabled'
    notify(err, vim.log.levels.WARN)
    deliver(callback, false, err, nil, nil)
    return false
  end
  local prepared, prepare_err = M.prepare_invocation({ 'tasks', '--all' }, {
    project = project,
    cfg = cfg,
  })
  if not prepared then
    notify('Gradle: ' .. tostring(prepare_err), vim.log.levels.ERROR)
    deliver(callback, false, prepare_err, nil, nil)
    return false
  end

  local root = prepared.root
  local base_context_key = discovery_context_key(prepared)
  discovery_job_sequence = discovery_job_sequence + 1
  local pending_key = 'pending:' .. tostring(discovery_job_sequence)

  local job = {
    root = root,
    active_key = pending_key,
    cache_key = nil,
    base_context_key = base_context_key,
    runtime_identity = nil,
    config_signature = nil,
    callbacks = type(callback) == 'function' and { callback } or {},
    fingerprint = nil,
    finished = false,
    cancelled = false,
    phase = 'trust',
    generation = setup_generation,
    started_at = vim.uv.now(),
    prepared = prepared,
    project = project,
    cfg = cfg,
  }
  active_discoveries[pending_key] = job

  local finished_sync = false
  local result = false
  local function finish_error(err, level)
    if job.finished then
      return
    end
    notify('Gradle: ' .. tostring(err), level or vim.log.levels.ERROR)
    finish_discovery(job, false, err, nil, nil)
  end

  local function setup_invalid_reason()
    local current_cfg = configured_gradle_cfg(nil)
    if
      not current_cfg
      or not (type(current_cfg.features) == 'table' and current_cfg.features.gradle == true)
    then
      return 'Gradle integration is disabled'
    end
    return 'Gradle integration configuration changed'
  end

  local function merge_job_into(target)
    if not target or target == job or target.finished then
      return false
    end
    for _, cb in ipairs(job.callbacks) do
      target.callbacks[#target.callbacks + 1] = cb
    end
    job.callbacks = {}
    deactivate_discovery_job(job)
    job.finished = true
    job.merged = true
    finished_sync = true
    result = true
    return true
  end

  local function on_trusted()
    if job.finished then
      return
    end
    if setup_generation ~= job.generation then
      finish_error(setup_invalid_reason())
      finished_sync = true
      result = false
      return
    end
    job.phase = 'resolving'
    local fresh_prepared, fresh_err = M.prepare_invocation({ 'tasks', '--all' }, {
      source = prepared.context_source or project.root,
      cfg = cfg,
      base_cwd = prepared.base_cwd,
      cwd = prepared.cwd,
    })
    if not fresh_prepared then
      finish_error(fresh_err)
      finished_sync = true
      result = false
      return
    end
    if job.finished then
      return
    end
    if setup_generation ~= job.generation then
      finish_error(setup_invalid_reason())
      finished_sync = true
      result = false
      return
    end
    local live_cfg = configured_gradle_cfg(nil)
    if
      not live_cfg
      or not (type(live_cfg.features) == 'table' and live_cfg.features.gradle == true)
    then
      finish_error('Gradle integration is disabled')
      finished_sync = true
      result = false
      return
    end
    -- Revalidate trust before resolving JDK metadata (which can probe a
    -- project-supplied bin/java).
    local denied_before_resolve = first_untrusted_root(fresh_prepared.trust_roots, live_cfg)
    if denied_before_resolve then
      notify_untrusted(denied_before_resolve)
      finish_discovery(job, false, 'project is not trusted: ' .. denied_before_resolve, nil, nil)
      finished_sync = true
      result = false
      return
    end
    local invocation, resolve_err = M.resolve_prepared(fresh_prepared, {
      cfg = cfg,
      jdk_opts = opts.jdk_opts,
      ensure_jdk = opts.ensure_jdk,
    })
    if job.finished then
      return
    end
    if not invocation then
      finish_error(resolve_err)
      finished_sync = true
      result = false
      return
    end
    -- Revalidate the active setup, feature gate, and fresh invocation
    -- immediately before spawning the discovery process.
    if setup_generation ~= job.generation then
      finish_error(setup_invalid_reason())
      finished_sync = true
      result = false
      return
    end
    live_cfg = configured_gradle_cfg(nil)
    if
      not live_cfg
      or not (type(live_cfg.features) == 'table' and live_cfg.features.gradle == true)
    then
      finish_error('Gradle integration is disabled')
      finished_sync = true
      result = false
      return
    end
    local denied = first_untrusted_root(invocation.trust_roots, live_cfg)
      or first_untrusted_root(fresh_prepared.trust_roots, live_cfg)
    if denied then
      if job.finished then
        return
      end
      notify_untrusted(denied)
      finish_discovery(job, false, 'project is not trusted: ' .. denied, nil, nil)
      finished_sync = true
      result = false
      return
    end
    if job.finished then
      return
    end
    local actual_runtime = runtime_identity_from_resolution(invocation.jdk)
    local fresh_fingerprint = project_fingerprint(invocation.root)
    local full_key, full_identity = full_discovery_key(
      fresh_prepared,
      cfg,
      job.generation,
      actual_runtime,
      fresh_fingerprint
    )
    local existing_full = active_discoveries[full_key]
    if existing_full and existing_full ~= job then
      if merge_job_into(existing_full) then
        return
      end
      finish_error('Gradle invocation context changed')
      finished_sync = true
      result = false
      return
    end
    if job.active_key ~= full_key then
      if job.active_key and active_discoveries[job.active_key] == job then
        active_discoveries[job.active_key] = nil
      end
      job.active_key = full_key
      active_discoveries[full_key] = job
    end
    job.cache_key = full_key
    job.base_context_key = full_identity.base_key
    job.runtime_identity = actual_runtime
    job.config_signature = full_identity.config_signature
    job.fingerprint = fresh_fingerprint
    job.phase = 'spawning'
    local command = { invocation.executable }
    vim.list_extend(command, invocation.args)
    local ok_spawn, system = pcall(vim.system, command, {
      cwd = invocation.cwd,
      env = invocation.env,
      text = true,
    }, function(obj)
      vim.schedule(function()
        if job.finished then
          return
        end
        if obj.code == 0 then
          local tasks = M.parse_tasks(obj.stdout or '')
          local output = (obj.stdout or '') .. (obj.stderr or '')
          finish_discovery(job, true, nil, tasks, output)
        else
          local detail = parse_tasks_failure(obj)
          local output = (obj.stdout or '') .. (obj.stderr or '')
          local err = ('Gradle tasks discovery failed (exit %s): %s'):format(
            tostring(obj.code),
            detail
          )
          finish_discovery(job, false, err, nil, output)
        end
      end)
    end)
    if not ok_spawn then
      finish_error('could not start Gradle: ' .. tostring(system))
      finished_sync = true
      result = false
      return
    end
    job.system = system
    job.phase = 'running'
    finished_sync = true
    result = true
  end

  local allowed = gate_trust_roots(prepared.trust_roots, cfg, on_trusted, function()
    if job.finished then
      return
    end
    finish_discovery(job, false, 'project is not trusted', nil, nil)
    finished_sync = true
    result = false
  end)
  if finished_sync then
    return result
  end
  return allowed
end

--- Cancel an in-flight task discovery for a project/root.
--- @param target table|string|integer|nil
--- @return boolean cancelled
local function cancel_discovery_job(job)
  if not job or job.finished then
    return false
  end
  job.cancelled = true
  if job.system then
    pcall(function()
      job.system:kill(15)
    end)
  end
  finish_discovery(job, false, 'cancelled', nil, nil)
  return true
end

function M.cancel_discovery(target)
  local project
  if type(target) == 'table' and target.root then
    project = target
  elseif target == nil then
    project = M.resolve_project(0)
  else
    project = M.resolve_project(target)
  end
  if not project then
    return false
  end
  local project_context = canonical(project.nearest_build_dir or project.root) or project.root
  local jobs = {}
  for _, candidate in pairs(active_discoveries) do
    if
      candidate.project
      and candidate.root == project.root
      and candidate.generation == setup_generation
    then
      local candidate_context = canonical(candidate.project.nearest_build_dir or candidate.project.root)
        or candidate.project.root
      if candidate_context == project_context then
        jobs[#jobs + 1] = candidate
      end
    end
  end
  if #jobs == 0 then
    return false
  end
  table.sort(jobs, function(a, b)
    return (a.started_at or 0) < (b.started_at or 0)
  end)
  local cancelled = false
  for _, job in ipairs(jobs) do
    if cancel_discovery_job(job) then
      cancelled = true
    end
  end
  return cancelled
end

--- Cancel every in-flight Gradle task discovery.
--- @return integer count
function M.cancel_all_discoveries()
  local jobs = {}
  for _, job in pairs(active_discoveries) do
    jobs[#jobs + 1] = job
  end
  local count = 0
  for _, job in ipairs(jobs) do
    if cancel_discovery_job(job) then
      count = count + 1
    end
  end
  return count
end

local function task_tags(task)
  local base = tostring(task.name or ''):match('([^:]+)$') or tostring(task.name or '')
  if base == 'build' or base == 'assemble' then
    return { 'BUILD' }
  elseif base == 'test' or base == 'check' then
    return { 'TEST' }
  elseif base == 'run' then
    return { 'RUN' }
  elseif base == 'clean' then
    return { 'CLEAN' }
  end
  return {}
end

local function display_name_for_args(args)
  return 'Gradle ' .. table.concat(args or {}, ' ')
end

--- Build an Overseer TaskDefinition for a resolved invocation.
--- @param invocation table
--- @param opts table|nil { name = string }
--- @return table task_definition
function M.task_definition(invocation, opts)
  opts = opts or {}
  local metadata = {
    args = vim.deepcopy(invocation.args),
    root = invocation.root,
    context_root = invocation.context_root,
    context_source = invocation.context_source,
    base_cwd = invocation.base_cwd,
    cwd = invocation.cwd,
    jdk_opts = invocation.jdk_opts_snapshot,
  }
  return {
    name = opts.name or display_name_for_args(invocation.args),
    cmd = { invocation.executable },
    args = vim.deepcopy(invocation.args),
    cwd = invocation.cwd,
    env = invocation.env,
    metadata = { netbeans_lsp_gradle = metadata },
    components = { 'default', 'netbeans_lsp_gradle_guard' },
  }
end

local function blocked_task_definition(project, args, err, jdk_opts)
  local root = type(project) == 'table' and project.root or type(project) == 'string' and project or nil
  local context_source = type(project) == 'table'
      and (project.nearest_build_dir or project.root)
    or root
  local base_cwd = root or vim.uv.cwd()
  local metadata = {
    args = vim.deepcopy(args or {}),
    root = root,
    context_root = root,
    context_source = context_source,
    base_cwd = base_cwd,
    cwd = base_cwd,
    jdk_opts = snapshot_jdk_opts(jdk_opts),
    blocked_error = err,
  }
  return {
    name = display_name_for_args(args),
    cmd = { 'true' },
    cwd = base_cwd,
    metadata = { netbeans_lsp_gradle = metadata },
    components = { 'default', 'netbeans_lsp_gradle_guard' },
  }
end

local function project_condition_dirs(project)
  local dirs = {}
  local seen = {}
  local function add(path)
    if type(path) ~= 'string' or path == '' then
      return
    end
    local resolved = canonical(path) or root_mod.abspath(path)
    if not seen[resolved] then
      seen[resolved] = true
      dirs[#dirs + 1] = resolved
    end
  end
  if type(project) == 'table' then
    add(project.root)
    add(project.raw_root)
  end
  return #dirs > 0 and dirs or { vim.uv.cwd() }
end

--- Build Overseer template definitions for a project's current task set.
--- @param project table
--- @param cfg table|nil
--- @return table[] templates
function M.template_definitions(project, cfg)
  cfg = cfg or active_cfg or {}
  local templates = {}
  for _, task in ipairs(M.tasks_for(project, { cfg = cfg })) do
    local function builder()
      local use_cfg = active_cfg
      if not use_cfg then
        local ok_plugin, plugin_mod = pcall(require, 'netbeans_lsp')
        if
          ok_plugin
          and type(plugin_mod) == 'table'
          and type(plugin_mod.config) == 'table'
        then
          use_cfg = configured_gradle_cfg(nil)
        else
          use_cfg = cfg
        end
      end
      if not use_cfg
        or not (type(use_cfg.features) == 'table' and use_cfg.features.gradle == true)
      then
        return blocked_task_definition(project, { task.name }, 'Gradle integration is disabled')
      end
      local decision = activation.get_decision(project.root, use_cfg)
      if decision ~= true then
        return blocked_task_definition(
          project,
          { task.name },
          'project is not trusted: ' .. tostring(project.root) .. '. Run :NbTrust to allow running Gradle tasks.'
        )
      end
      local prepared, perr = M.prepare_invocation({ task.name }, {
        project = project,
        cfg = use_cfg,
      })
      if not prepared then
        return blocked_task_definition(project, { task.name }, perr)
      end
      local denied = first_untrusted_root(prepared.trust_roots, use_cfg)
      if denied then
        return blocked_task_definition(
          project,
          { task.name },
          'project is not trusted: ' .. denied .. '. Run :NbTrust to allow running Gradle tasks.'
        )
      end
      local invocation, ierr = M.resolve_prepared(prepared, {
        cfg = use_cfg,
        ensure_jdk = true,
      })
      if not invocation then
        return blocked_task_definition(project, { task.name }, ierr)
      end
      local denied_after = first_untrusted_root(invocation.trust_roots, use_cfg)
      if denied_after then
        return blocked_task_definition(
          project,
          { task.name },
          'project is not trusted: ' .. denied_after .. '. Run :NbTrust to allow running Gradle tasks.'
        )
      end
      return M.task_definition(invocation, { name = 'Gradle ' .. task.name })
    end
    templates[#templates + 1] = {
      name = 'Gradle ' .. task.name,
      aliases = { 'gradle ' .. task.name, 'gradle:' .. task.name },
      desc = task.description or ('Run Gradle task ' .. task.name),
      tags = task_tags(task),
      condition = { dir = project_condition_dirs(project) },
      builder = builder,
    }
  end
  return templates
end

--- Overseer template provider for Gradle tasks.
--- @return table provider
function M.overseer_provider()
  return {
    name = 'gradle',
    module = 'netbeans_lsp.integrations.gradle',
    generator = function(opts)
      local cfg = active_cfg
      if not cfg or not (type(cfg.features) == 'table' and cfg.features.gradle == true) then
        return 'Gradle integration is disabled'
      end
      local dir = type(opts) == 'table' and opts.dir or vim.uv.cwd()
      local project = M.resolve_project(dir)
      if not project then
        return 'No Gradle project found'
      end
      if activation.get_decision(project.root, cfg) ~= true then
        return ('Gradle project is not trusted: %s. Run :NbTrust to allow running Gradle tasks.'):format(
          project.root
        )
      end
      return M.template_definitions(project, cfg)
    end,
  }
end

--- Ensure Overseer is initialized without replacing user configuration, and
--- register the Gradle template provider once.
--- @return boolean available
function M.register_overseer()
  local ok, overseer = pcall(require, 'overseer')
  if not ok or type(overseer) ~= 'table' then
    return false
  end
  if type(overseer.private_setup) == 'function' then
    pcall(overseer.private_setup)
  end
  if not overseer_registered then
    local ok_template, template = pcall(require, 'overseer.template')
    if ok_template and type(template) == 'table' and type(template.register) == 'function' then
      local ok_register = pcall(template.register, M.overseer_provider())
      if ok_register then
        overseer_registered = true
      end
    end
  end
  return overseer_registered
end

local function ensure_overseer()
  if not M.register_overseer() then
    notify(
      'overseer.nvim is not installed; install the full profile or add stevearc/overseer.nvim',
      vim.log.levels.WARN
    )
    return nil
  end
  local ok, overseer = pcall(require, 'overseer')
  if not ok or type(overseer) ~= 'table' then
    return nil
  end
  return overseer
end

--- Validate/resolve a task's saved invocation immediately before Overseer
--- starts it (re-resolving wrapper/symlink trust owners and JDK availability).
--- @param metadata table task.metadata.netbeans_lsp_gradle
--- @param cfg table|nil
--- @return boolean allowed
--- @return string|nil err
--- @return table|nil invocation
function M._prepare_task_start(metadata, cfg)
  cfg = configured_gradle_cfg(cfg)
  if not cfg or not (type(cfg.features) == 'table' and cfg.features.gradle == true) then
    return false, 'Gradle integration is disabled'
  end
  if type(metadata) ~= 'table' or type(metadata.args) ~= 'table' or #metadata.args == 0 then
    return false, 'missing Gradle task arguments'
  end
  local prepared, prep_err = M.prepare_invocation(metadata.args, {
    cfg = cfg,
    source = metadata.context_source or metadata.source,
    root = metadata.root,
    context_root = metadata.context_root,
    base_cwd = metadata.base_cwd,
    cwd = metadata.cwd,
    jdk_opts = metadata.jdk_opts,
    ensure_jdk = false,
  })
  if not prepared then
    return false, prep_err
  end
  local denied_before_resolve = first_untrusted_root(prepared.trust_roots, cfg)
  if denied_before_resolve then
    return false,
      'project is not trusted: ' .. denied_before_resolve .. '. Run :NbTrust to allow running Gradle tasks.'
  end
  local invocation, err = M.resolve_prepared(prepared, {
    cfg = cfg,
    jdk_opts = metadata.jdk_opts,
    ensure_jdk = false,
  })
  if not invocation then
    return false, err
  end
  local denied = first_untrusted_root(invocation.trust_roots, cfg)
  if denied then
    return false,
      'project is not trusted: ' .. denied .. '. Run :NbTrust to allow running Gradle tasks.'
  end
  return true, nil, invocation
end

local function start_overseer_task(defn)
  local overseer = ensure_overseer()
  if not overseer then
    return nil, 'overseer.nvim is not installed'
  end
  local task
  if type(overseer.new_task) == 'function' then
    local ok, created = pcall(overseer.new_task, defn)
    if not ok then
      local err = 'could not create Gradle task: ' .. tostring(created)
      notify('Gradle: ' .. err, vim.log.levels.ERROR)
      return nil, err
    end
    task = created
  else
    local ok_task, task_mod = pcall(require, 'overseer.task')
    if not ok_task or type(task_mod) ~= 'table' or type(task_mod.new) ~= 'function' then
      local err = 'could not create Gradle task: Overseer task API unavailable'
      notify('Gradle: ' .. err, vim.log.levels.ERROR)
      return nil, err
    end
    local ok, created = pcall(task_mod.new, defn)
    if not ok then
      local err = 'could not create Gradle task: ' .. tostring(created)
      notify('Gradle: ' .. err, vim.log.levels.ERROR)
      return nil, err
    end
    task = created
  end
  if type(task) ~= 'table' then
    local err = 'could not create Gradle task'
    notify('Gradle: ' .. err, vim.log.levels.ERROR)
    return nil, err
  end
  local ok_start, started = pcall(task.start, task)
  if not ok_start then
    pcall(task.dispose, task, true)
    local err = 'could not start Gradle task: ' .. tostring(started)
    notify('Gradle: ' .. err, vim.log.levels.ERROR)
    return nil, err
  end
  if started == false then
    local meta = type(task.metadata) == 'table' and task.metadata.netbeans_lsp_gradle or nil
    local blocked_err = type(meta) == 'table' and meta.blocked_error or nil
    pcall(task.dispose, task, true)
    if blocked_err then
      return nil, blocked_err
    end
    local err = 'Gradle task was blocked'
    notify('Gradle: ' .. err, vim.log.levels.WARN)
    return nil, err
  end
  return task
end

--- Execute Gradle tasks/arguments through Overseer for the current/nested
--- Gradle project. Prompts/revalidates trust before resolving a JDK or
--- starting the task, and never mutates global JAVA_HOME or project files.
--- @param args string|string[]
--- @param opts table|nil { project, source, path, cfg, jdk_opts, ensure_jdk, callback }
--- @return table|boolean|nil task_or_pending
--- @return string|nil err
function M.run_task(args, opts)
  opts = opts or {}
  local cfg = configured_gradle_cfg(opts.cfg)
  if not cfg or not (type(cfg.features) == 'table' and cfg.features.gradle == true) then
    local err = 'Gradle integration is disabled'
    notify(err, vim.log.levels.WARN)
    if type(opts.callback) == 'function' then
      deliver(opts.callback, 'FAILED', err)
    end
    return nil, err
  end
  if opts.cfg and active_cfg == nil then
    active_cfg = cfg
  end

  local normalized, norm_err = normalize_args(args)
  if not normalized then
    notify('Gradle: ' .. tostring(norm_err), vim.log.levels.ERROR)
    if type(opts.callback) == 'function' then
      deliver(opts.callback, 'FAILED', norm_err)
    end
    return nil, norm_err
  end

  local prepared, prepared_err = M.prepare_invocation(normalized, {
    cfg = cfg,
    project = opts.project,
    source = opts.source or opts.path,
    root = opts.root,
    context_root = opts.context_root,
    base_cwd = opts.base_cwd,
    cwd = opts.cwd,
  })
  if not prepared then
    local err = tostring(prepared_err)
    notify('Gradle: ' .. err, vim.log.levels.ERROR)
    if type(opts.callback) == 'function' then
      deliver(opts.callback, 'FAILED', err)
    end
    return nil, err
  end

  local result_task
  local result_err
  local finished_sync = false
  local function finish_error(err)
    result_err = err
    finished_sync = true
    notify('Gradle: ' .. tostring(err), vim.log.levels.ERROR)
    if type(opts.callback) == 'function' then
      deliver(opts.callback, 'FAILED', err)
    end
  end
  local function on_trusted()
    local invocation, resolve_err = M.resolve_prepared(prepared, {
      cfg = cfg,
      jdk_opts = opts.jdk_opts,
      ensure_jdk = opts.ensure_jdk,
    })
    if not invocation then
      finish_error(resolve_err)
      return
    end
    local denied = first_untrusted_root(invocation.trust_roots, cfg)
    if denied then
      notify_untrusted(denied)
      result_err = 'project is not trusted: ' .. denied
      finished_sync = true
      if type(opts.callback) == 'function' then
        deliver(opts.callback, 'FAILED', result_err)
      end
      return
    end
    local task, start_err = start_overseer_task(M.task_definition(invocation, opts))
    if not task then
      result_err = start_err
      finished_sync = true
      if type(opts.callback) == 'function' then
        deliver(opts.callback, 'FAILED', start_err)
      end
      return
    end
    result_task = task
    finished_sync = true
    if type(opts.callback) == 'function' then
      deliver(opts.callback, 'STARTED', task)
    end
  end

  local allowed = gate_trust_roots(prepared.trust_roots, cfg, on_trusted, function()
    local err = 'project is not trusted'
    finished_sync = true
    result_err = err
    if type(opts.callback) == 'function' then
      deliver(opts.callback, 'FAILED', err)
    end
  end)
  if finished_sync then
    return result_task, result_err
  end
  -- Interactive trust prompt is pending; the callback will report completion.
  if allowed and type(opts.callback) ~= 'function' then
    -- Keep the same boolean convention as other integration runners.
    return true
  end
  return true
end

--- Show the Gradle task picker. Runs `tasks --all` on demand for the current
--- project after trust approval, then executes the selected task.
--- @param opts table|nil
--- @return boolean started_or_pending
function M.open_task_picker(opts)
  opts = opts or {}
  local cfg = configured_gradle_cfg(opts.cfg)
  if not cfg or not (type(cfg.features) == 'table' and cfg.features.gradle == true) then
    notify('Gradle integration is disabled', vim.log.levels.WARN)
    return false
  end
  local project = opts.project or M.resolve_project(opts.source or opts.path or 0)
  if not project then
    notify('no Gradle project found for the current buffer/directory', vim.log.levels.WARN)
    return false
  end
  return M.discover_tasks(project, {
    cfg = cfg,
    jdk_opts = opts.jdk_opts,
    ensure_jdk = opts.ensure_jdk,
  }, function(ok, discover_err, tasks)
    if not ok then
      notify('could not discover Gradle tasks: ' .. tostring(discover_err), vim.log.levels.ERROR)
      return
    end
    local list = (tasks and #tasks > 0) and tasks or M.standard_tasks()
    vim.ui.select(list, {
      prompt = 'Gradle task',
      format_item = function(task)
        local label = task.name
        if task.group and task.group ~= '' then
          label = task.group .. ': ' .. label
        end
        if task.description and task.description ~= '' then
          label = label .. ' - ' .. task.description
        end
        return label
      end,
    }, function(choice)
      if not choice then
        return
      end
      M.run_task(choice.name, {
        project = project,
        cfg = cfg,
        jdk_opts = opts.jdk_opts,
        ensure_jdk = opts.ensure_jdk,
      })
    end)
  end)
end

--- Prompt for a Gradle command line and run it through Overseer.
--- @param opts table|nil
--- @return boolean
function M.execute_command(opts)
  opts = opts or {}
  vim.ui.input({ prompt = 'Gradle task/arguments: ' }, function(input)
    if type(input) ~= 'string' or vim.trim(input) == '' then
      return
    end
    local args, err = M.split_args(input)
    if not args then
      notify('Gradle: ' .. tostring(err), vim.log.levels.ERROR)
      return
    end
    if #args == 0 then
      return
    end
    local first = args[1]
    if
      #args > 1
      and (
        first == 'gradle'
        or first == 'gradlew'
        or first == 'gradlew.bat'
        or first:match('^%.?/?gradlew%.?b?a?t?$')
        or first:match('/gradlew%.?b?a?t?$')
      )
    then
      table.remove(args, 1)
    end
    M.run_task(args, opts)
  end)
  return true
end

--- Open Overseer's task list to inspect running/completed Gradle tasks, cancel
--- them, and view their output.
--- @return boolean
function M.show_tasks()
  local overseer = ensure_overseer()
  if not overseer then
    return false
  end
  if type(overseer.toggle) == 'function' then
    local ok = pcall(overseer.toggle)
    if ok then
      return true
    end
  end
  if type(overseer.open) == 'function' then
    local ok = pcall(overseer.open)
    if ok then
      return true
    end
  end
  notify('Overseer task list is unavailable', vim.log.levels.WARN)
  return false
end

--- Cancel an Overseer Gradle task.
--- @param task table|nil
--- @return boolean cancelled
function M.cancel_task(task)
  if type(task) ~= 'table' or type(task.stop) ~= 'function' then
    return false
  end
  local ok, stopped = pcall(task.stop, task)
  return ok and stopped == true
end

--- Open an Overseer task's output buffer.
--- @param task table|nil
--- @param direction string|nil "float"|"tab"|"vertical"|"horizontal"|nil
--- @return boolean opened
function M.open_output(task, direction)
  if type(task) ~= 'table' or type(task.open_output) ~= 'function' then
    return false
  end
  local ok = pcall(task.open_output, task, direction or 'float')
  return ok
end

local KEYMAP_DEFS = {
  { key = 'picker', label = 'Gradle task picker' },
  { key = 'execute', label = 'Execute Gradle command' },
  { key = 'build', label = 'Gradle build' },
  { key = 'test', label = 'Gradle test' },
  { key = 'run', label = 'Gradle run' },
  { key = 'clean', label = 'Gradle clean' },
  { key = 'tasks', label = 'View running tasks' },
}

local function action_for(key)
  if key == 'picker' then
    return function()
      M.open_task_picker()
    end
  elseif key == 'execute' then
    return function()
      M.execute_command()
    end
  elseif key == 'tasks' then
    return function()
      M.show_tasks()
    end
  end
  return function()
    M.run_task(key)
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

--- Register configured Gradle shortcuts only when Gradle and shortcuts are
--- enabled, preserving existing user mappings. Only global normal-mode
--- mappings are inspected/removed so buffer-local shadows survive cleanup.
--- @param cfg table|nil
function M.setup_keymaps(cfg)
  local enabled = cfg ~= nil
    and type(cfg.features) == 'table'
    and cfg.features.gradle == true
    and cfg.features.shortcuts == true
  local configured = {}
  if enabled then
    local keymaps = type(cfg.gradle) == 'table' and cfg.gradle.keymaps or nil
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

--- Configure Gradle integration and register shortcuts without replacing user
--- mappings or Overseer configuration.
--- @param cfg table|nil resolved setup config
function M.setup(cfg)
  setup_generation = setup_generation + 1
  active_cfg = (cfg and type(cfg.features) == 'table' and cfg.features.gradle == true) and cfg or nil
  if active_cfg then
    M.register_overseer()
  end
  M.setup_keymaps(cfg)
end

--- Expose the active resolved config for the guard component/tests.
--- @return table|nil
function M.active_config()
  return active_cfg
end

return M
