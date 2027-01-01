--- `:checkhealth netbeans-lsp.nvim`
---
--- Reports the resolved launcher and bundle, server JDK, effective Gradle
--- runtime (when a Gradle project or gradle_jdk is available), project root,
--- session log locations, and the state of running NetBeans clients.

local M = {}

local jdk = require('netbeans_lsp.jdk')
local gradle = require('netbeans_lsp.gradle')
local progress = require('netbeans_lsp.progress')
local root_mod = require('netbeans_lsp.root')
local state = require('netbeans_lsp.state')
local installer = require('netbeans_lsp.installer')
local index = require('netbeans_lsp.index')

local function read_lines(path, max)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local lines = {}
  local count = 0
  for line in fd:lines() do
    count = count + 1
    lines[#lines + 1] = line
    if max and count >= max then
      break
    end
  end
  fd:close()
  return lines
end

local function file_size(path)
  local st = vim.uv.fs_stat(path)
  return st and st.size or nil
end

--- Unfold a JAR manifest into key/value pairs.
--- @param lines string[]
--- @return table<string, string>
local function parse_manifest(lines)
  local unfolded = {}
  for _, line in ipairs(lines) do
    if line:match('^ ') and #unfolded > 0 then
      unfolded[#unfolded] = unfolded[#unfolded] .. line:sub(2)
    else
      unfolded[#unfolded + 1] = line:gsub('\r$', '')
    end
  end
  local props = {}
  for _, line in ipairs(unfolded) do
    local key, value = line:match('^([%w-]+):%s*(.*)$')
    if key then
      props[key] = value
    end
  end
  return props
end

--- Detect the NetBeans product version from manifest metadata in the bundle.
--- @param bundle_root string
--- @return string|nil version
local function netbeans_version(bundle_root)
  if vim.fn.executable('unzip') ~= 1 then
    return nil
  end
  local jars = {
    vim.fs.joinpath(bundle_root, 'platform', 'modules', 'org-netbeans-modules-masterfs.jar'),
    vim.fs.joinpath(bundle_root, 'java', 'modules', 'org-netbeans-modules-java-lsp-server.jar'),
  }
  for _, jar in ipairs(jars) do
    if vim.fn.filereadable(jar) == 1 then
      local out = vim.fn.systemlist({ 'unzip', '-p', jar, 'META-INF/MANIFEST.MF' })
      if vim.v.shell_error == 0 then
        local props = parse_manifest(out)
        local build = props['OpenIDE-Module-Build-Version']
        if build then
          local version = build:match('^(%d+%.%d+%.%d+)')
          if version then
            return version
          end
        end
      end
    end
  end
  return nil
end

--- Read the server JDK actually used by a running client from NetBeans' log header.
--- @param messages_log string
--- @return table|nil { java_home, runtime, product }
local function log_header(messages_log)
  local lines = read_lines(messages_log, 40)
  if not lines then
    return nil
  end
  local info = {}
  for _, line in ipairs(lines) do
    local raw_key, value = line:match('^%s*([^=]-)%s*=%s*(.-)%s*$')
    local k = raw_key and vim.trim(raw_key) or nil
    local v = value and vim.trim(value) or nil
    if k == 'Product Version' then
      info.product = v
    elseif k == 'Java; VM; Vendor' then
      info.runtime = v
    elseif k == 'Java Home' then
      info.java_home = v
    end
  end
  if info.java_home or info.runtime or info.product then
    return info
  end
  return nil
end
M._log_header = log_header

--- @return integer|nil bufnr
--- @return string|nil path
local function find_java_buffer()
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= '' and vim.bo[bufnr].filetype == 'java' then
        return bufnr, name
      end
    end
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name ~= '' and name:match('%.java$') then
      return bufnr, name
    end
  end
  return nil, nil
end

--- @param resolution table
--- @param advice_gradle string
local function report_running_gradle(resolution, advice_gradle)
  if resolution.error then
    vim.health.error('Gradle runtime: ' .. resolution.error, { advice_gradle })
  elseif resolution.effective == 'gradle_jdk' then
    local detail = ('%s %s at %s (NetBeans platform id %q)'):format(
      resolution.vendor or 'JDK',
      resolution.version or resolution.spec_version or '?',
      resolution.jdk_home,
      resolution.platform_id
    )
    if resolution.hint_id then
      detail = detail .. '; matches gradle.properties netbeans.hint.jdkPlatform'
    end
    vim.health.ok('Gradle runtime: ' .. detail)
  elseif resolution.effective == 'server' then
    if resolution.note then
      vim.health.warn('Gradle runtime: ' .. resolution.note, { advice_gradle })
    elseif resolution.project_default then
      vim.health.info('Gradle runtime: server JDK (project gradle.properties selects default_platform)')
    else
      vim.health.info(
        'Gradle runtime: server JDK (NetBeans default_platform); set gradle_jdk to choose a project-specific Gradle JDK'
      )
    end
  else
    vim.health.info('Gradle runtime: not configured')
  end
end

--- Resolve the project root the plugin will actually use for a buffer,
--- respecting `setup({ lsp = { root_dir = ... } })` and
--- `setup({ lsp = { root_markers = ... } })` overrides.
--- @param bufnr integer
--- @param config table
--- @return string|nil root
--- @return string source
--- @return table|nil default_info
--- @return boolean pending true when an async root_dir callback has not fired yet
local function resolve_project_root(bufnr, config)
  local function resolve_dir(root_dir, source)
    if type(root_dir) == 'string' then
      return root_mod.abspath(vim.fn.expand(root_dir)), source, nil, false
    elseif type(root_dir) == 'function' then
      local called = false
      local found
      pcall(root_dir, bufnr, function(dir)
        called = true
        found = dir
      end)
      if not called then
        -- Neovim supports root_dir callbacks that resolve later (for example
        -- via vim.schedule); a synchronous health check cannot call that a
        -- missing root.
        return nil, source, nil, true
      end
      if type(found) == 'string' and found ~= '' then
        return root_mod.abspath(found), source, nil, false
      end
      return nil, source, nil, false
    end
    return nil, source, nil, false
  end

  local function resolve_markers(markers, source)
    local ok, found = pcall(vim.fs.root, bufnr, markers)
    if ok and type(found) == 'string' and found ~= '' then
      return root_mod.abspath(found), source, nil, false
    end
    return nil, source, nil, false
  end

  local policy = config.root_policy
  if policy then
    if policy.mode == 'root_dir' then
      return resolve_dir(policy.root_dir, policy.source or 'lsp.root_dir')
    elseif policy.mode == 'root_markers' then
      return resolve_markers(policy.root_markers, policy.source or 'lsp.root_markers')
    end
  else
    local lsp = config.lsp or {}
    if lsp.root_dir ~= nil then
      return resolve_dir(lsp.root_dir, 'lsp.root_dir')
    elseif lsp.root_markers ~= nil then
      return resolve_markers(lsp.root_markers, 'lsp.root_markers')
    end
  end
  local info = root_mod.resolve(bufnr)
  return info.root, 'build markers', info, false
end
M._resolve_project_root = resolve_project_root

--- Preview the effective Gradle runtime without launching a server.
--- @param root string|nil
--- @param config table
local function preview_gradle(root, config)
  local advice = 'Set setup({ gradle_jdk = "/path/to/jdk-17" }) (or a function(root) returning a path).'
  local hint_id = gradle.project_hint(root)
  local requested = config.gradle_jdk
  if type(requested) == 'function' then
    local ok, value = pcall(requested, root)
    if not ok then
      vim.health.error('Gradle JDK: gradle_jdk function failed: ' .. tostring(value))
      return
    end
    requested = value
  end
  if requested == nil or requested == '' then
    if hint_id == 'default_platform' then
      vim.health.info('Gradle runtime: server JDK (project gradle.properties selects default_platform)')
    elseif hint_id then
      vim.health.warn(
        ('Gradle runtime: %s requests platform %q in gradle.properties, but gradle_jdk is not configured to register it'):format(
          root or 'project',
          hint_id
        ),
        { advice }
      )
    else
      vim.health.info(
        'Gradle runtime: server JDK by default (NetBeans default_platform); set gradle_jdk for a project-specific Gradle JDK'
      )
    end
    return
  end
  if hint_id == 'default_platform' then
    vim.health.warn(
      'Gradle runtime: project gradle.properties selects default_platform (server JDK); gradle_jdk is ignored',
      { advice }
    )
    return
  end
  local home, err = jdk.resolve_home(requested)
  if not home then
    vim.health.error('Gradle JDK: ' .. (err or 'invalid path') .. ' (' .. tostring(requested) .. ')', { advice })
    return
  end
  local info = jdk.info(home)
  if not info.version or not info.major then
    vim.health.error('Gradle JDK: could not determine Java version at ' .. home, { advice })
    return
  end
  local id = hint_id or ('netbeans_lsp_jdk_' .. (tostring(info.spec_version or info.major):gsub('[^%w]', '_')))
  vim.health.ok(
    ('Gradle runtime: %s %s at %s (platform id %q%s)'):format(
      info.vendor or 'JDK',
      info.version or info.spec_version or '?',
      home,
      id,
      hint_id and ', from gradle.properties netbeans.hint.jdkPlatform' or ', from gradle_jdk'
    )
  )
end

--- @param client table
--- @param config table
local function report_client(client, config)
  local root_dir = client.config.root_dir
  vim.health.ok(('running client #%d root: %s'):format(client.id, root_dir or '<none>'))
  local session = state.for_client(client.id)
  local client_state = progress.client_state(client.id)
  local project_info = root_dir and root_mod.resolve(root_dir) or nil

  if session then
    local resolution = session.gradle or { effective = 'server' }
    if project_info and project_info.kind == 'maven' and resolution.effective ~= 'gradle_jdk' and not resolution.error then
      vim.health.info('  build system: Maven (Gradle runtime not used)')
    else
      report_running_gradle(resolution, 'Check gradle_jdk in setup().')
    end
  end

  if client_state then
    if client_state.indexed then
      vim.health.ok('  indexing complete')
    elseif client_state.phase then
      local phase = client_state.phase
      local text = phase.title or ''
      if phase.message and phase.message ~= '' then
        text = text .. ': ' .. phase.message
      end
      vim.health.info('  importing/indexing: ' .. text)
    else
      vim.health.info('  importing/indexing (no progress reported yet)')
    end
    if client_state.project_jdk then
      vim.health.info('  project runtime JDK (client config): ' .. client_state.project_jdk)
    end
    if client_state.failures then
      for _, failure in ipairs(client_state.failures) do
        vim.health.error('  import failed: ' .. tostring(failure.name), {
          'Log: ' .. tostring(failure.log),
        })
        for _, line in ipairs(failure.lines or {}) do
          vim.health.info('    ' .. line)
        end
      end
    end
    if client_state.messages and #client_state.messages > 0 then
      local last = client_state.messages[#client_state.messages]
      if last.level == 1 or last.level == 2 then
        local lines = vim.split(progress.wrap(last.message or '', 100), '\n')
        local advice = session and { 'Server log: ' .. session.messages_log } or nil
        if last.level == 1 then
          vim.health.error('  last server warning: ' .. (lines[1] or ''), advice)
        else
          vim.health.warn('  last server warning: ' .. (lines[1] or ''), advice)
        end
        for index = 2, #lines do
          if lines[index] ~= '' then
            vim.health.info('    ' .. lines[index])
          end
        end
      end
    end
  end

  if session then
    if session.index_mode == 'persistent' then
      local state_text = session.cache_hit and 'reused'
        or ('rebuilt: ' .. tostring(session.index_reason or 'new cache'))
      vim.health.info('  persistent index: ' .. tostring(session.cache_dir) .. ' (' .. state_text .. ')')
    elseif session.index_mode == 'isolated' then
      vim.health.info('  isolated index cache: ' .. tostring(session.index_reason or 'unavailable'))
    end
    vim.health.info('  userdir: ' .. session.userdir)
    if vim.fn.filereadable(session.messages_log) == 1 then
      vim.health.info('  NetBeans log: ' .. session.messages_log)
      local header = log_header(session.messages_log)
      if header then
        if header.java_home then
          vim.health.info('  running server JDK: ' .. (header.runtime or header.java_home))
          vim.health.info('  running server Java home: ' .. header.java_home)
        end
        if header.product then
          vim.health.info('  bundle product version: ' .. header.product)
        end
      end
    end
    local stderr_size = file_size(session.stderr_log)
    if stderr_size and stderr_size > 0 then
      vim.health.warn('  server wrote to stderr: ' .. session.stderr_log)
    else
      vim.health.info('  server stderr log: ' .. session.stderr_log)
    end
    if vim.fn.filereadable(session.output_log) == 1 then
      vim.health.info('  captured import output: ' .. session.output_log)
    else
      vim.health.info('  captured import output: ' .. session.output_log .. ' (not written yet)')
    end
  end
end

function M.check()
  vim.health.start('netbeans-lsp.nvim')

  local init = require('netbeans_lsp')
  local config = init.config
  if not config then
    vim.health.error('plugin is not set up', {
      "Call require('netbeans_lsp').setup({ ... }) from your Neovim config.",
    })
    return
  end

  if vim.fn.has('nvim-0.12') == 1 then
    vim.health.ok('Neovim ' .. vim.version().major .. '.' .. vim.version().minor .. '.' .. vim.version().patch)
  else
    vim.health.warn('Neovim 0.12 or newer is recommended', {
      'Update Neovim: https://neovim.io/',
    })
  end

  if config.profile then
    local features = config.features or {}
    vim.health.info(
      ('profile: %s (maven=%s, gradle=%s, shortcuts=%s)'):format(
        tostring(config.profile),
        tostring(features.maven == true),
        tostring(features.gradle == true),
        tostring(features.shortcuts == true)
      )
    )
  end

  local install_status = installer.status(config.options or {})
  vim.health.info('installation data: ' .. install_status.data_dir)
  if install_status.manifest_error then
    vim.health.warn(install_status.manifest_error, {
      'Run :NbRepair to rebuild the managed installation manifest.',
    })
  end
  if install_status.current then
    if install_status.current_valid then
      vim.health.ok(
        ('managed NetBeans: %s (%s)'):format(
          install_status.current,
          install_status.launcher or install_status.bundle_root or '?'
        )
      )
    else
      vim.health.error(
        ('managed NetBeans %s is broken: %s'):format(
          install_status.current,
          tostring(install_status.launcher or '?')
        ),
        { 'Run :NbRepair to reinstall it from the verified archive.' }
      )
    end
    if install_status.previous then
      vim.health.info('previous managed NetBeans: ' .. install_status.previous)
    end
  else
    vim.health.info('managed NetBeans: not installed (configured ' .. tostring(install_status.configured_version) .. ')')
  end
  for _, managed_jdk in ipairs(install_status.jdks or {}) do
    if managed_jdk.valid then
      vim.health.ok(
        ('managed JDK %s: %s at %s'):format(
          tostring(managed_jdk.major or '?'),
          tostring(managed_jdk.version or '?'),
          tostring(managed_jdk.home or '?')
        )
      )
    else
      vim.health.warn(
        ('managed JDK %s is invalid: %s'):format(
          tostring(managed_jdk.major or '?'),
          tostring(managed_jdk.home or '?')
        ),
        { 'Run :NbInstall to reinstall the managed JDK.' }
      )
    end
  end

  if config.setup_error then
    vim.health.error(config.setup_error, {
      'Set launcher to the executable from the Apache NetBeans server bundle, or put nbcode on PATH.',
    })
    return
  end

  -- Launcher and bundle
  local launcher = config.launcher
  if vim.fn.executable(launcher) ~= 1 then
    vim.health.error('launcher is not executable: ' .. launcher, {
      'Set launcher = "/path/to/nbcode/bin/nbcode" in setup().',
    })
  else
    vim.health.ok(('launcher: %s (%s)'):format(launcher, config.launcher_source))
    local real = vim.uv.fs_realpath(launcher) or launcher
    local bin_dir = vim.fs.dirname(real)
    local bundle_root = vim.fs.dirname(bin_dir)
    if vim.fs.basename(bin_dir) == 'bin' and vim.fn.isdirectory(vim.fs.joinpath(bundle_root, 'platform')) == 1 then
      local version = netbeans_version(bundle_root)
      local lsp_jar = vim.fs.joinpath(bundle_root, 'java', 'modules', 'org-netbeans-modules-java-lsp-server.jar')
      if vim.fn.filereadable(lsp_jar) == 0 then
        vim.health.error('bundle is missing java/modules/org-netbeans-modules-java-lsp-server.jar; re-extract the full nbcode directory', {
          'Bundle root: ' .. bundle_root,
        })
      elseif version then
        vim.health.ok(('Apache NetBeans bundle: %s (%s)'):format(version, bundle_root))
      else
        vim.health.warn('Apache NetBeans bundle found, but its version could not be read from jar manifests', {
          'Bundle root: ' .. bundle_root,
          'Expected platform/modules/org-netbeans-modules-masterfs.jar with OpenIDE-Module-Build-Version.',
        })
      end
    else
      vim.health.warn('launcher does not look like an Apache NetBeans server bundle bin/nbcode script', {
        'Launcher: ' .. real,
        'Extract extension/nbcode from the Apache NetBeans VSIX and keep the nbcode directory together.',
      })
    end
  end

  -- Server JDK
  if config.jdk_notes then
    for _, note in ipairs(config.jdk_notes) do
      vim.health.info('server JDK detection: ' .. tostring(note))
    end
  end
  if config.jdk_home then
    local home = jdk.resolve_home(config.jdk_home)
    if not home then
      vim.health.error('server JDK (from ' .. config.jdk_source .. '): not a JDK home: ' .. tostring(config.jdk_home), {
        'Set jdk_home or JAVA_HOME to a directory containing bin/java.',
      })
    else
      local info = jdk.info(home)
      vim.health.ok(
        ('server JDK: %s %s at %s (from %s)'):format(
          info.vendor or 'JDK',
          info.version or '?',
          home,
          config.jdk_source
        )
      )
    end
  elseif config.jdk_missing then
    vim.health.warn(
      ('server JDK: missing (Java %s or newer required; no compatible JDK found)'):format(
        tostring(config.jdk_missing_major or (config.options and config.options.jdk and config.options.jdk.server_major) or 21)
      ),
      { 'Run :NbInstall to download a managed Temurin JDK, or set jdk_home.' }
    )
  else
    vim.health.info('server JDK: launcher default (set jdk_home or JAVA_HOME to pin it)')
  end

  -- Configured Gradle JDK is validated even when no buffer is open.
  local clients = vim.lsp.get_clients({ name = 'netbeans' })

  -- Project root and Gradle runtime when no client is running.
  local bufnr, buf_path = find_java_buffer()
  if bufnr then
    local attached = vim.lsp.get_clients({ name = 'netbeans', bufnr = bufnr })
    local attached_client = attached[1]
    local project_root, root_source, default_info, root_pending
    if attached_client and type(attached_client.config.root_dir) == 'string' and attached_client.config.root_dir ~= '' then
      project_root, root_source = attached_client.config.root_dir, 'attached client'
    else
      project_root, root_source, default_info, root_pending = resolve_project_root(bufnr, config)
    end
    if project_root then
      if root_source == 'build markers' and default_info then
        local markers = #default_info.markers > 0 and table.concat(default_info.markers, ', ') or 'none'
        vim.health.ok(
          ('project root: %s (%s; markers: %s)'):format(
            project_root,
            default_info.kind or '?',
            markers
          )
        )
        if default_info.nearest_build_dir and default_info.nearest_build_dir ~= project_root then
          vim.health.info('  nearest module build file: ' .. default_info.nearest_build_dir)
        end
        if default_info.git_root and default_info.git_root ~= project_root then
          vim.health.info('  enclosing Git root: ' .. default_info.git_root)
        end
      else
        vim.health.ok(('project root: %s (from %s)'):format(project_root, root_source))
      end
      if buf_path then
        vim.health.info('  from Java buffer: ' .. buf_path)
      end
      if #clients == 0 then
        local kind
        if root_source == 'build markers' and default_info then
          kind = default_info.kind
        else
          local at_root = root_mod.resolve(vim.fs.joinpath(project_root, 'placeholder.java'))
          if at_root.root == project_root then
            kind = at_root.kind
          end
        end
        if kind == 'gradle' then
          preview_gradle(project_root, config)
        elseif kind == 'maven' then
          vim.health.info('build system: Maven (Gradle runtime not used by this project)')
        end
      end
    elseif root_pending then
      vim.health.info(
        ('project root pending for %s (%s callback has not resolved yet)'):format(
          buf_path or '<buffer>',
          root_source
        )
      )
    else
      vim.health.info(('no project root found for %s using %s'):format(buf_path or '<buffer>', root_source))
    end
  else
    vim.health.info('no Java buffer open; open one for project diagnostics')
    if #clients == 0 and config.gradle_jdk ~= nil then
      preview_gradle(nil, config)
    end
  end

  -- Running clients and logs
  if #clients == 0 then
    vim.health.info('no running netbeans LSP client')
    local recent = state.recent_sessions(1)
    vim.health.info('state directory: ' .. state.base())
    if recent[1] then
      local paths = state.paths_from_dir(recent[1])
      vim.health.info('latest session logs: ' .. paths.logs_dir)
      if vim.fn.filereadable(paths.messages_log) == 1 then
        vim.health.info('  NetBeans log: ' .. paths.messages_log)
      end
      vim.health.info('  server stderr log: ' .. paths.stderr_log)
      vim.health.info('  captured import output: ' .. paths.output_log)
    else
      vim.health.info('log directory: ' .. vim.fs.joinpath(state.base(), 'sessions'))
    end
  else
    for _, client in ipairs(clients) do
      report_client(client, config)
    end
    vim.health.info('state directory: ' .. state.base())
  end

  vim.health.info('persistent index cache directory: ' .. index.base())
  local lsp_log = vim.lsp.log.get_filename()
  if lsp_log then
    vim.health.info('Neovim LSP log: ' .. lsp_log)
  end
end

return M
