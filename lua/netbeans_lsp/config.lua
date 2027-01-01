--- Central configuration and installation profiles.
---
--- The plugin keeps its Milestone 1 `setup(opts)` entry point while adding
--- two installation profiles:
---
---  * `full` (default, recommended): the complete Java environment including
---    Maven and Gradle integration, default build shortcuts and which-key
---    groups when those optional plugins are available.
---  * `core`: the NetBeans language server, installers, JDK management, project
---    activation and health checks only. Optional integrations can still be
---    enabled individually.

local M = {}

M.NETBEANS_VERSION = '32.0.1'
M.NETBEANS_VSIX_URL = 'https://downloads.apache.org/netbeans/netbeans-vscode-ext/32.0.1/apache-netbeans-java-32.0.1.vsix'
M.NETBEANS_VSIX_SHA512 = '0a6afe567456f6b559ccadc5ce2ddfd29f387b9f782a83d7deb13aef8493a3ca4475f3a1def5bd04292ac47324198ade036f781ef539dd3d5f02439bf162d1eb'

M.PROFILES = {
  core = {
    maven = false,
    gradle = false,
    dap = false,
    shortcuts = false,
    which_key = false,
  },
  full = {
    maven = true,
    gradle = true,
    dap = true,
    shortcuts = true,
    which_key = true,
  },
}

--- Activation markers. `.git`, wrapper scripts and Bazel files are
--- deliberately absent: they do not by themselves justify starting a Java
--- language server.
M.ACTIVATION_MARKERS = {
  'pom.xml',
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
}

M.GRADLE_ACTIVATION_MARKERS = {
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
}

M.RELOAD_MARKERS = {
  'pom.xml',
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
  'gradle.properties',
  'gradle-wrapper.properties',
  'libs.versions.toml',
  '.mvn/maven.config',
  '.mvn/jvm.config',
}

M.DEFAULTS = {
  profile = 'full',
  launcher = nil,
  jdk_home = nil,
  gradle_jdk = nil,
  maven_jdk = nil,
  progress = true,
  lsp = {},
  auto_install = true,
  netbeans = {
    version = M.NETBEANS_VERSION,
    auto_install = true,
    url = nil,
    sha512 = nil,
  },
  jdk = {
    server_major = 21,
    auto_install = true,
    vendor = 'eclipse',
    image_type = 'jdk',
    scan_system = true,
  },
  activation = {
    enabled = true,
    markers = vim.deepcopy(M.ACTIVATION_MARKERS),
    gradle_projects = true,
    nested = true,
    nested_depth = 1,
    trust = true,
  },
  index = {
    enabled = true,
  },
  maven = {
    enabled = nil,
    executable = nil,
    jdk_home = nil,
    auto_install = nil,
    keymaps = {
      projects = '<leader>mm',
      execute = '<leader>me',
      clean = '<leader>mc',
      test = '<leader>mt',
      package = '<leader>mp',
      install = '<leader>mi',
      verify = '<leader>mv',
    },
  },
  gradle = {
    enabled = nil,
    keymaps = {
      picker = '<leader>Gg',
      execute = '<leader>Ge',
      build = '<leader>Gb',
      test = '<leader>Gt',
      run = '<leader>Gr',
      clean = '<leader>Gc',
      tasks = '<leader>Gw',
    },
  },
  shortcuts = {
    enabled = nil,
  },
  which_key = {
    enabled = nil,
  },
  conflict_warning = true,
  reload = {
    enabled = true,
    prompt = true,
  },
  archive = {
    enabled = true,
    jdk_homes = nil,
  },
  dap = {
    enabled = nil,
    preset = false,
    ui = false,
    stop_on_entry = false,
    java_path = nil,
  },
}

--- @param value any
--- @return boolean
local function list(value)
  return type(value) == 'table' and vim.islist(value)
end

local TABLE_SECTIONS = {
  lsp = true,
  netbeans = true,
  jdk = true,
  activation = true,
  index = true,
  maven = true,
  gradle = true,
  which_key = true,
  reload = true,
  archive = true,
  dap = true,
}

--- @param opts table
--- @return string|nil error
local function validate_options(opts)
  for key, value in pairs(opts) do
    if TABLE_SECTIONS[key] then
      if type(value) ~= 'table' or (next(value) ~= nil and list(value)) then
        return ('option %q must be a table'):format(key)
      end
    elseif key == 'shortcuts' then
      if type(value) ~= 'boolean' and (type(value) ~= 'table' or (next(value) ~= nil and list(value))) then
        return 'option "shortcuts" must be a boolean or a table (for example { enabled = false })'
      end
    elseif key == 'profile' then
      if type(value) ~= 'string' then
        return 'option "profile" must be a string ("core" or "full")'
      end
    elseif key == 'launcher' or key == 'jdk_home' then
      if value ~= nil and type(value) ~= 'string' then
        return ('option %q must be a string or nil'):format(key)
      end
    elseif key == 'gradle_jdk' or key == 'maven_jdk' then
      if value ~= nil and type(value) ~= 'string' and type(value) ~= 'function' then
        return ('option %q must be a string, function, or nil'):format(key)
      end
    elseif key == 'wizard' or key == 'progress' or key == 'auto_install' or key == 'conflict_warning' then
      if type(value) ~= 'boolean' then
        return ('option %q must be a boolean'):format(key)
      end
    end
  end
  for _, field in ipairs(M.wizard_fields) do
    local value = vim.tbl_get(opts, field[1], field[2])
    if value ~= nil and type(value) ~= 'boolean' then
      return ('option "%s.%s" must be a boolean'):format(field[1], field[2])
    end
  end
  if type(opts.activation) == 'table' and opts.activation.markers ~= nil then
    local markers = opts.activation.markers
    if type(markers) ~= 'table' or not vim.islist(markers) then
      return 'option "activation.markers" must be a list of file names'
    end
  end
  if type(opts.maven) == 'table' then
    if opts.maven.keymaps ~= nil and type(opts.maven.keymaps) ~= 'table' then
      return 'option "maven.keymaps" must be a table'
    elseif type(opts.maven.keymaps) == 'table' then
      for name, lhs in pairs(opts.maven.keymaps) do
        if lhs ~= nil and lhs ~= false and type(lhs) ~= 'string' then
          return ('option "maven.keymaps.%s" must be a string or false'):format(tostring(name))
        end
      end
    end
    if opts.maven.executable ~= nil and type(opts.maven.executable) ~= 'string' then
      return 'option "maven.executable" must be a string or nil'
    end
    if opts.maven.jdk_home ~= nil and type(opts.maven.jdk_home) ~= 'string' then
      return 'option "maven.jdk_home" must be a string or nil'
    end
    if opts.maven.auto_install ~= nil and type(opts.maven.auto_install) ~= 'boolean' then
      return 'option "maven.auto_install" must be a boolean or nil'
    end
  end
  if type(opts.gradle) == 'table' then
    if opts.gradle.keymaps ~= nil and type(opts.gradle.keymaps) ~= 'table' then
      return 'option "gradle.keymaps" must be a table'
    elseif type(opts.gradle.keymaps) == 'table' then
      for name, lhs in pairs(opts.gradle.keymaps) do
        if lhs ~= nil and lhs ~= false and type(lhs) ~= 'string' then
          return ('option "gradle.keymaps.%s" must be a string or false'):format(tostring(name))
        end
      end
    end
    if opts.gradle.enabled ~= nil and type(opts.gradle.enabled) ~= 'boolean' then
      return 'option "gradle.enabled" must be a boolean or nil'
    end
  end
  if type(opts.dap) == 'table' then
    if opts.dap.enabled ~= nil and type(opts.dap.enabled) ~= 'boolean' then
      return 'option "dap.enabled" must be a boolean or nil'
    end
    if opts.dap.stop_on_entry ~= nil and type(opts.dap.stop_on_entry) ~= 'boolean' then
      return 'option "dap.stop_on_entry" must be a boolean or nil'
    end
    if opts.dap.java_path ~= nil and type(opts.dap.java_path) ~= 'string' then
      return 'option "dap.java_path" must be a string or nil'
    end
  end
  if type(opts.archive) == 'table' then
    if opts.archive.enabled ~= nil and type(opts.archive.enabled) ~= 'boolean' then
      return 'option "archive.enabled" must be a boolean or nil'
    end
    if opts.archive.jdk_homes ~= nil then
      local homes = opts.archive.jdk_homes
      if type(homes) ~= 'table' or (next(homes) ~= nil and not vim.islist(homes)) then
        return 'option "archive.jdk_homes" must be a list of JDK home paths'
      end
      for _, home in ipairs(homes) do
        if type(home) ~= 'string' or home == '' then
          return 'option "archive.jdk_homes" must contain non-empty strings'
        end
      end
    end
  end
  if type(opts.reload) == 'table' then
    if opts.reload.enabled ~= nil and type(opts.reload.enabled) ~= 'boolean' then
      return 'option "reload.enabled" must be a boolean'
    end
    if opts.reload.prompt ~= nil and type(opts.reload.prompt) ~= 'boolean' then
      return 'option "reload.prompt" must be a boolean'
    end
    if opts.reload.markers ~= nil then
      local markers = opts.reload.markers
      if type(markers) ~= 'table' or not vim.islist(markers) then
        return 'option "reload.markers" must be a list of file names'
      end
      for _, marker in ipairs(markers) do
        if type(marker) ~= 'string' or marker == '' then
          return 'option "reload.markers" must contain non-empty strings'
        end
      end
    end
  end
  return nil
end

--- Resolve setup options into a complete configuration table without mutating
--- the caller's table.
--- @param opts table|nil
--- @return table|nil config
--- @return string|nil err
function M.resolve(opts)
  if opts ~= nil and (type(opts) ~= 'table' or (next(opts) ~= nil and list(opts))) then
    return nil, 'setup() expects a table of options'
  end
  opts = opts or {}
  local validation_err = validate_options(opts)
  if validation_err then
    return nil, validation_err
  end
  local profile = opts.profile or M.DEFAULTS.profile
  local profile_features = M.PROFILES[profile]
  if not profile_features then
    local names = vim.tbl_keys(M.PROFILES)
    table.sort(names)
    return nil, ('unknown profile %q (expected one of: %s)'):format(tostring(profile), table.concat(names, ', '))
  end

  -- A boolean `shortcuts = true|false` is normalized before merging because
  -- the default value of that section is a table.
  local shortcut_toggle
  if type(opts.shortcuts) == 'boolean' then
    shortcut_toggle = opts.shortcuts
  end
  local overrides = {}
  for key, value in pairs(opts) do
    if key ~= 'shortcuts' or shortcut_toggle == nil then
      overrides[key] = value
    end
  end

  -- Merge nested option tables while letting explicit list options (such as
  -- activation markers) replace defaults instead of being merged by index.
  local cfg = vim.deepcopy(M.DEFAULTS)
  local function merge(base, source)
    for key, value in pairs(source) do
      if type(value) == 'table' and type(base[key]) == 'table' and not list(value) then
        merge(base[key], value)
      else
        base[key] = vim.deepcopy(value)
      end
    end
  end
  merge(cfg, overrides)
  cfg.profile = profile
  if shortcut_toggle ~= nil then
    cfg.shortcuts.enabled = shortcut_toggle
  end

  local function enabled(value, fallback)
    if value == nil then
      return fallback
    end
    return value == true
  end

  local gradle_projects = cfg.activation.gradle_projects ~= false
  cfg.activation.markers = vim.deepcopy(
    type(opts.activation) == 'table' and opts.activation.markers or M.ACTIVATION_MARKERS
  )
  if not gradle_projects then
    local filtered = {}
    for _, marker in ipairs(cfg.activation.markers) do
      local is_gradle = false
      for _, gradle_marker in ipairs(M.GRADLE_ACTIVATION_MARKERS) do
        if marker == gradle_marker then
          is_gradle = true
          break
        end
      end
      if not is_gradle then
        filtered[#filtered + 1] = marker
      end
    end
    cfg.activation.markers = filtered
  end

  cfg.features = {
    maven = enabled(cfg.maven.enabled, profile_features.maven),
    gradle = enabled(cfg.gradle.enabled, profile_features.gradle),
    dap = enabled(cfg.dap.enabled, profile_features.dap),
    shortcuts = enabled(cfg.shortcuts.enabled, profile_features.shortcuts),
    which_key = enabled(cfg.which_key.enabled, profile_features.which_key),
  }

  -- `maven.enabled` / `gradle.enabled` remain readable even when not set.
  cfg.maven.enabled = cfg.features.maven
  cfg.gradle.enabled = cfg.features.gradle
  cfg.dap.enabled = cfg.features.dap

  return cfg
end

--- Whether an optional feature is active in a resolved configuration.
--- @param cfg table|nil
--- @param name 'maven'|'gradle'|'shortcuts'|'which_key'
--- @return boolean
function M.feature(cfg, name)
  if type(cfg) ~= 'table' or type(cfg.features) ~= 'table' then
    return false
  end
  return cfg.features[name] == true
end

--- Resolve a user-provided path for a JDK/launcher option.
--- @param path string|nil
--- @return string|nil
function M.expand_path(path)
  if type(path) ~= 'string' or vim.trim(path) == '' then
    return nil
  end
  return vim.fn.expand(path)
end

--- Marker list for activation in a resolved configuration.
--- @param cfg table|nil
--- @return string[]
function M.activation_markers(cfg)
  local activation = type(cfg) == 'table' and cfg.activation or M.DEFAULTS.activation
  if type(activation.markers) == 'table' then
    return activation.markers
  end
  return M.ACTIVATION_MARKERS
end

--- Marker list for build-file reload detection.
--- @param cfg table|nil
--- @return string[]
function M.reload_markers(cfg)
  if
    type(cfg) == 'table'
    and type(cfg.reload) == 'table'
    and type(cfg.reload.markers) == 'table'
    and vim.islist(cfg.reload.markers)
  then
    return cfg.reload.markers
  end
  return M.RELOAD_MARKERS
end

-- Shared with the Lazy spec builder, which runs before the plugin is on rtp.
M.wizard_fields = {
  { 'maven', 'enabled', 'Maven integration' },
  { 'gradle', 'enabled', 'Gradle integration' },
  { 'netbeans', 'auto_install', 'Download missing NetBeans' },
  { 'jdk', 'auto_install', 'Download missing JDKs' },
  { 'dap', 'enabled', 'Java debugger (nvim-dap)' },
  { 'dap', 'preset', 'Preset debug shortcuts' },
  { 'dap', 'ui', 'Debug UI (nvim-dap-ui)' },
}

local legacy_module
local function load_legacy()
  if legacy_module then
    return legacy_module
  end
  local ok, mod = pcall(require, 'netbeans_lsp.legacy')
  if not ok then
    local source = debug.getinfo(1, 'S').source:sub(2)
    local dir = vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(source, ':p')))
    mod = dofile(vim.fs.joinpath(dir, 'legacy.lua'))
  end
  legacy_module = mod
  return mod
end

function M.preferences_path(profile)
  local legacy = load_legacy()
  legacy.migrate_data()
  return vim.fs.joinpath(vim.fn.stdpath('data'), legacy.DATA_DIR_NAME, 'setup-' .. profile .. '.json')
end

function M.locked(opts, field)
  return vim.tbl_get(opts, field[1], field[2]) ~= nil
    or (field[2] == 'auto_install' and opts.auto_install == false)
end

function M.resolve_setup(opts)
  local cfg, err = M.resolve(opts)
  if not cfg or cfg.wizard == false then
    return cfg, err
  end
  local path = M.preferences_path(cfg.profile)
  if vim.fn.filereadable(path) == 0 then
    return cfg
  end
  local ok, saved = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
  end)
  if not ok or type(saved) ~= 'table' or (next(saved) and vim.islist(saved)) then
    return cfg, 'Invalid preferences in ' .. path .. '. Run :NbSetup to replace them.'
  end
  local merged = vim.deepcopy(opts or {})
  for _, field in ipairs(M.wizard_fields) do
    local section, key = field[1], field[2]
    local value = saved[section .. '.' .. key]
    if type(value) == 'boolean' and not M.locked(merged, field) then
      merged[section] = merged[section] or {}
      merged[section][key] = value
    end
  end
  local resolved, resolve_err = M.resolve(merged)
  return resolved, resolve_err, saved
end

return M
