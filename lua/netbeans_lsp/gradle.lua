--- Project-specific Gradle JDK setup for the bundled NetBeans server.
---
--- Verified against the NetBeans 32.0.1 bundle:
---   * `org.netbeans.modules.gradle` reads the project runtime id from the
---     root `gradle.properties` key `netbeans.hint.jdkPlatform` first, then
---     falls back to the module preference `javaRuntimeId`
---     (`config/Preferences/org/netbeans/modules/gradle.properties`).
---   * `org.netbeans.modules.gradle.java` exposes NetBeans Java platforms
---     registered as XML files under
---     `config/Services/Platforms/org-netbeans-api-java-Platform/*.xml`.
---   * `GradleProjectConnection` passes the resolved `javaHome` to the Gradle
---     Tooling API (`setJavaHome`), which selects the Gradle daemon JDK.
---
--- The plugin seeds both files into the client's session userdir before the
--- server starts, so neither the project tree nor the user's global NetBeans
--- configuration is modified.

local jdk = require('netbeans_lsp.jdk')

local M = {}

local PLATFORM_DIR = 'config/Services/Platforms/org-netbeans-api-java-Platform'
local PREFERENCES_FILE = 'config/Preferences/org/netbeans/modules/gradle.properties'
local HINT_KEY = 'netbeans.hint.jdkPlatform'

local function read_text(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return text
end

local function write_text(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local fd, err = io.open(path, 'w')
  if not fd then
    return nil, err
  end
  fd:write(text)
  fd:close()
  return true
end

--- Read the simple `key=value` subset of Java properties.
--- @param path string
--- @return table<string, string>
function M.read_properties(path)
  local text = read_text(path)
  local props = {}
  if not text then
    return props
  end
  for line in (text .. '\n'):gmatch('(.-)\n') do
    line = line:gsub('\r$', '')
    local trimmed = vim.trim(line)
    if trimmed ~= '' and not trimmed:match('^[#!]') then
      local key, value = trimmed:match('^([^=:]+)[=:]%s*(.-)$')
      if key then
        props[vim.trim(key)] = vim.trim(value)
      end
    end
  end
  return props
end

--- @param path string
--- @param updates table<string, string>
--- @return boolean|nil ok
--- @return string|nil err
local function update_properties(path, updates)
  local text = read_text(path) or ''
  local lines = {}
  local remaining = vim.deepcopy(updates)
  for line in (text .. '\n'):gmatch('(.-)\n') do
    line = line:gsub('\r$', '')
    if line ~= '' or text ~= '' then
      local key = vim.trim(line):match('^([^=:]+)[=:]')
      if key and remaining[vim.trim(key)] ~= nil then
        lines[#lines + 1] = vim.trim(key) .. '=' .. remaining[vim.trim(key)]
        remaining[vim.trim(key)] = nil
      elseif line ~= '' then
        lines[#lines + 1] = line
      end
    end
  end
  for key, value in pairs(remaining) do
    lines[#lines + 1] = key .. '=' .. value
  end
  return write_text(path, table.concat(lines, '\n') .. '\n')
end

--- The Gradle runtime id requested by the project's root gradle.properties,
--- if any. This is the value NetBeans' project customizer writes.
--- @param root string|nil
--- @return string|nil id
--- @return string|nil file
function M.project_hint(root)
  if not root or root == '' then
    return nil
  end
  local path = vim.fs.joinpath(root, 'gradle.properties')
  local value = M.read_properties(path)[HINT_KEY]
  if value and value ~= '' then
    return value, path
  end
  return nil, path
end

--- @param info table result of jdk.info()
--- @param ant_name string
--- @param display_name string
--- @return string
local function platform_xml(info, ant_name, display_name)
  local uri = vim.uri_from_fname(info.home)
  if uri:sub(-1) ~= '/' then
    uri = uri .. '/'
  end
  local function prop(key, value)
    return string.format(
      '    <property name="%s" value="%s"/>\n',
      jdk.xml_escape(key),
      jdk.xml_escape(value)
    )
  end
  return table.concat({
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE platform PUBLIC "-//NetBeans//DTD Java PlatformDefinition 1.0//EN" "http://www.netbeans.org/dtds/java-platformdefinition-1_0.dtd">',
    string.format('<platform name="%s" default="no">', jdk.xml_escape(display_name)),
    '  <jdkhome><resource>' .. jdk.xml_escape(uri) .. '</resource></jdkhome>',
    '  <properties>',
    prop('platform.ant.name', ant_name),
    '  </properties>',
    '  <sysproperties>',
    prop('java.specification.version', tostring(info.spec_version or info.major)),
    prop('java.version', tostring(info.version or info.spec_version or info.major)),
    string.format('    <property name="java.home" value="%s"/>', jdk.xml_escape(info.home)),
    prop('java.vendor', info.vendor or 'Unknown'),
    '  </sysproperties>',
    '</platform>',
    '',
  }, '\n')
end

--- @param session table
--- @param info table
--- @param id string
--- @param display_name string
--- @return boolean|nil ok
--- @return string|nil err
local function write_platform(session, info, id, display_name)
  local file_name = jdk.safe_id(id) .. '.xml'
  local path = vim.fs.joinpath(session.userdir, PLATFORM_DIR, file_name)
  return write_text(path, platform_xml(info, id, display_name))
end

--- @param session table
--- @param id string
--- @return boolean|nil ok
--- @return string|nil err
local function write_preference(session, id)
  local path = vim.fs.joinpath(session.userdir, PREFERENCES_FILE)
  return update_properties(path, { javaRuntimeId = id })
end

local function ancestor_wrapper_version(root)
  if type(root) ~= 'string' or root == '' then
    return nil
  end
  local current = vim.fs.normalize(vim.fn.fnamemodify(root, ':p'))
  if #current > 1 and current:sub(-1) == '/' then
    current = current:sub(1, -2)
  end
  while current and current ~= '' do
    local wrapper = jdk.gradle_wrapper(current)
    if wrapper then
      return wrapper
    end
    if (vim.uv or vim.loop).fs_stat(vim.fs.joinpath(current, '.git')) then
      break
    end
    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      break
    end
    current = parent
  end
  return nil
end

local RESOLUTION_FIELDS = {
  'home',
  'jdk_home',
  'info',
  'major',
  'version',
  'spec_version',
  'vendor',
  'source',
  'effective',
  'requested_major',
  'requested_source',
  'target_major',
  'target_source',
  'toolchain_major',
  'compile_major',
  'gradle_version',
  'wrapper_min',
  'wrapper_max',
  'requirements',
  'notes',
  'note',
  'installed',
  'project_default',
  'platform_id',
  'display_name',
  'error',
}

local function copy_resolution_fields(target, source)
  if type(source) ~= 'table' then
    return target
  end
  for _, key in ipairs(RESOLUTION_FIELDS) do
    if source[key] ~= nil then
      target[key] = source[key]
    end
  end
  return target
end

local function attach_gradle_metadata(resolution, root)
  if type(root) ~= 'string' or root == '' then
    return resolution
  end
  local req = jdk.project_requirements(root)
  if resolution.gradle_version == nil and req.gradle_version then
    resolution.gradle_version = req.gradle_version
  end
  if resolution.wrapper_min == nil and req.gradle_compat then
    resolution.wrapper_min = req.gradle_compat.min_java
    resolution.wrapper_max = req.gradle_compat.max_java
  end
  if resolution.target_major == nil and req.target_major then
    resolution.target_major = req.target_major
  end
  if resolution.target_source == nil and req.target_source then
    resolution.target_source = req.target_source
  end
  if resolution.requirements == nil then
    resolution.requirements = req
  end
  return resolution
end

--- Resolve the Gradle runtime JDK shared by the NetBeans importer and the
--- Gradle task runner. Returns a resolution table without writing NetBeans
--- platform/preferences files.
---
--- When no explicit `gradle_jdk` override is present this delegates project
--- target/toolchain/wrapper selection to `jdk.resolve_gradle`. `opts.jdk_opts`
--- is forwarded to it (including `ensure = true` for on-demand provisioning).
--- @param cfg table|nil
--- @param root string|nil
--- @param opts table|nil { explicit, explicit_set, resolve_from_cfg, resolve_default, jdk_opts, ensure, wrapper_version, wrapper_file, wrapper_override }
--- @return table resolution
function M.resolve_runtime(cfg, root, opts)
  cfg = cfg or {}
  opts = opts or {}
  local hint_id, hint_file = M.project_hint(root)
  local resolution = { root = root, hint_id = hint_id }
  if hint_id and hint_file then
    resolution.hint_file = hint_file
  end

  local explicit_mode = false
  local explicit
  if opts.explicit_set == true then
    explicit_mode = true
    explicit = opts.explicit
  elseif opts.resolve_from_cfg ~= false and cfg.gradle_jdk ~= nil then
    explicit_mode = true
    explicit = cfg.gradle_jdk
  end

  local resolved_info
  if explicit_mode and type(explicit) == 'function' then
    local ok, value = pcall(explicit, root)
    if not ok then
      resolution.error = 'gradle_jdk function failed: ' .. tostring(value)
      return resolution
    end
    if type(value) == 'table' then
      resolved_info = value
      copy_resolution_fields(resolution, value)
      if value.error then
        return resolution
      end
      if value.effective == 'server' then
        explicit = nil
      else
        explicit = value.home or value.jdk_home
      end
    else
      explicit = value
    end
  end

  if hint_id == 'default_platform' then
    resolution.effective = 'server'
    resolution.project_default = true
    if explicit ~= nil and explicit ~= '' then
      resolution.note = 'project gradle.properties selects default_platform (server JDK); gradle_jdk was ignored'
    end
    return attach_gradle_metadata(resolution, root)
  end

  if not explicit_mode and opts.resolve_default ~= false and jdk.is_gradle_root(root) then
    local jdk_opts = type(opts.jdk_opts) == 'table' and vim.deepcopy(opts.jdk_opts) or {}
    if opts.ensure ~= nil then
      jdk_opts.ensure = opts.ensure == true
    elseif jdk_opts.ensure == nil then
      jdk_opts.ensure = false
    end
    if jdk_opts.dirs == nil and type(opts.dirs) == 'table' then
      jdk_opts.dirs = opts.dirs
    end
    if jdk_opts.scan_system == nil and type(opts.scan_system) == 'boolean' then
      jdk_opts.scan_system = opts.scan_system
    end
    if jdk_opts.toolchains == nil and type(opts.toolchains) == 'boolean' then
      jdk_opts.toolchains = opts.toolchains
    end
    if jdk_opts.include_env == nil and type(opts.include_env) == 'boolean' then
      jdk_opts.include_env = opts.include_env
    end
    if type(opts.wrapper_version) == 'string' and opts.wrapper_version ~= '' then
      jdk_opts.wrapper_version = opts.wrapper_version
      jdk_opts.wrapper_file = opts.wrapper_file
      jdk_opts.wrapper_override = opts.wrapper_override == true
    elseif jdk_opts.wrapper_version == nil then
      local wrapper = ancestor_wrapper_version(root)
      if wrapper and wrapper.version then
        jdk_opts.wrapper_version = wrapper.version
        jdk_opts.wrapper_file = wrapper.file
      end
    end
    local default = jdk.resolve_gradle(cfg, root, jdk_opts)
    if default then
      copy_resolution_fields(resolution, default)
      resolution.hint_id = hint_id
      if hint_id and hint_file then
        resolution.hint_file = hint_file
      end
      if resolution.home and not resolution.jdk_home then
        resolution.jdk_home = resolution.home
      end
      return attach_gradle_metadata(resolution, root)
    end
  end

  if explicit == nil or explicit == '' then
    if resolved_info then
      copy_resolution_fields(resolution, resolved_info)
    end
    if hint_id then
      resolution.error = ('Project requests Gradle JDK platform %q, but no gradle_jdk path is configured to register it. Set setup({ gradle_jdk = "/path/to/jdk" }).'):format(
        hint_id
      )
      return attach_gradle_metadata(resolution, root)
    end
    resolution.effective = 'server'
    return attach_gradle_metadata(resolution, root)
  end

  if type(explicit) ~= 'string' then
    resolution.error = 'invalid gradle_jdk value: ' .. tostring(explicit)
    return attach_gradle_metadata(resolution, root)
  end
  local home, err = jdk.resolve_home(explicit)
  if not home then
    resolution.error = err
    return attach_gradle_metadata(resolution, root)
  end
  local info = resolved_info and resolved_info.info or jdk.info(home)
  if not info.version or not info.major then
    resolution.error = 'could not determine Java version for Gradle JDK at ' .. home
    return attach_gradle_metadata(resolution, root)
  end
  local id = hint_id or ('netbeans_lsp_jdk_' .. (tostring(info.spec_version or info.major):gsub('[^%w]', '_')))
  resolution.home = home
  resolution.jdk_home = home
  resolution.info = info
  resolution.major = info.major
  resolution.version = info.version
  resolution.spec_version = info.spec_version
  resolution.vendor = info.vendor
  resolution.platform_id = id
  resolution.display_name = ('Gradle JDK %s (%s)'):format(
    tostring(info.spec_version or info.major),
    info.vendor or 'JDK'
  )
  resolution.effective = 'gradle_jdk'
  resolution.source = 'gradle_jdk'
  resolution.requested_major = info.major
  if resolved_info then
    copy_resolution_fields(resolution, resolved_info)
    if resolved_info.major ~= nil then
      resolution.major = resolved_info.major
    end
    if resolved_info.info == nil then
      resolution.info = info
    end
  end
  return attach_gradle_metadata(resolution, root)
end

--- Resolver factory matching the NetBeans importer's project resolver. It is
--- filesystem-only (never downloads) and skips non-Gradle roots and projects
--- that explicitly select NetBeans' default_platform hint.
--- @param cfg table|nil
--- @param opts table|nil
--- @return fun(root: string|nil): table|nil
function M.runtime_resolver(cfg, opts)
  opts = opts or {}
  return function(root)
    if not jdk.is_gradle_root(root) then
      return nil
    end
    if M.project_hint(root) == 'default_platform' then
      return nil
    end
    local resolve_opts = vim.deepcopy(opts)
    resolve_opts.ensure = resolve_opts.ensure == true
    return M.resolve_runtime(cfg, root, resolve_opts)
  end
end

--- Prepare the session userdir for a project.
---
--- @param session table from state.new_launch()
--- @param root string|nil project build root
--- @param gradle_jdk string|fun(root: string|nil): string|nil|table|nil|nil
--- @return table resolution
function M.prepare(session, root, gradle_jdk)
  local resolution = M.resolve_runtime({}, root, {
    explicit_set = true,
    explicit = gradle_jdk,
    resolve_default = false,
  })
  if resolution.error or resolution.effective ~= 'gradle_jdk' then
    return resolution
  end
  local home = resolution.home or resolution.jdk_home
  local info = resolution.info or jdk.info(home)
  if not home or not info or not info.version or not info.major then
    resolution.error = 'could not determine Java version for Gradle JDK at ' .. tostring(home)
    return resolution
  end
  local id = resolution.platform_id
    or resolution.hint_id
    or ('netbeans_lsp_jdk_' .. (tostring(info.spec_version or info.major):gsub('[^%w]', '_')))
  local display_name = resolution.display_name
    or ('Gradle JDK %s (%s)'):format(tostring(info.spec_version or info.major), info.vendor or 'JDK')
  resolution.platform_id = id
  resolution.display_name = display_name
  resolution.jdk_home = home
  resolution.home = home
  resolution.info = info
  if not resolution.version then
    resolution.version = info.version
  end
  if not resolution.spec_version then
    resolution.spec_version = info.spec_version
  end
  if not resolution.vendor then
    resolution.vendor = info.vendor
  end

  local ok_platform, platform_err = write_platform(session, info, id, display_name)
  if not ok_platform then
    resolution.error = 'could not write NetBeans platform definition: ' .. tostring(platform_err)
    return resolution
  end
  local ok_pref, pref_err = write_preference(session, id)
  if not ok_pref then
    resolution.error = 'could not write NetBeans Gradle preference: ' .. tostring(pref_err)
    return resolution
  end
  return resolution
end

return M
