--- JDK path, discovery, project requirements, and managed runtime helpers.

local M = {}

local uv = vim.uv or vim.loop

local state = require('netbeans_lsp.state')
local platform = require('netbeans_lsp.platform')
local download = require('netbeans_lsp.download')

--- @param path string
--- @return string
function M.abs(path)
  path = vim.fn.expand(path)
  path = vim.fs.normalize(path)
  if not path:match('^/') then
    path = vim.fs.joinpath(vim.uv.cwd(), path)
  end
  path = vim.fs.normalize(path)
  if #path > 1 and path:sub(-1) == '/' then
    path = path:sub(1, -2)
  end
  return path
end

local function is_file(path)
  return vim.fn.filereadable(path) == 1
end

local function is_executable(path)
  return vim.fn.executable(path) == 1
end

local VERSION_PROBE_TIMEOUT_MS = 1000

local function read_text(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return text
end

--- Normalize a JDK home, accepting macOS bundle-like roots that contain
--- `Contents/Home`.
--- @param path string|nil
--- @return string|nil home
--- @return string|nil err
function M.resolve_home(path)
  if type(path) ~= 'string' or vim.trim(path) == '' then
    return nil, 'JDK path is empty'
  end
  local home = M.abs(path)
  if is_executable(home .. '/bin/java') then
    return home
  end
  local nested = home .. '/Contents/Home'
  if is_executable(nested .. '/bin/java') then
    return nested
  end
  return nil, 'not a JDK home (missing or non-executable bin/java): ' .. home
end

local function parse_release(home)
  local release_path = home .. '/release'
  if not is_file(release_path) then
    return {}
  end
  local fd = io.open(release_path, 'r')
  if not fd then
    return {}
  end
  local props = {}
  for line in fd:lines() do
    local key, value = line:match('^([%w_]+)="(.-)"%s*$')
    if key then
      props[key] = value
    end
  end
  fd:close()
  return props
end

local function spec_from_version(version)
  if type(version) ~= 'string' or version == '' then
    return nil
  end
  if version:match('^1%.') then
    return version:match('^(1%.%d+)')
  end
  return version:match('^(%d+)')
end

--- @param home string normalized JDK home
--- @return table { home, version, spec_version, major, vendor, runtime_version }
function M.info(home)
  local props = parse_release(home)
  local version = props.JAVA_VERSION or props.JAVA_RUNTIME_VERSION
  local vendor = props.IMPLEMENTOR
  if not version then
    -- Older/unusual layouts: ask the launcher for the version line, with a
    -- bounded wait so a hanging wrapper cannot stall setup.
    local ok, res = pcall(vim.system, { home .. '/bin/java', '-version' }, { text = true })
    local text = ''
    if ok and res and res.wait then
      local ok_wait, out = pcall(res.wait, res, VERSION_PROBE_TIMEOUT_MS)
      if ok_wait and type(out) == 'table' then
        text = (out.stdout or '') .. '\n' .. (out.stderr or '')
      end
    end
    version = text:match('version "([^"]+)"')
    vendor = vendor or text:match('(%S+) Runtime Environment')
  end
  local spec = spec_from_version(version)
  local major
  if type(version) == 'string' and version ~= '' then
    if version:match('^1%.') then
      major = tonumber(version:match('^1%.(%d+)'))
    else
      major = tonumber(version:match('^(%d+)'))
    end
  end
  return {
    home = home,
    version = version,
    spec_version = spec,
    major = major,
    vendor = vendor,
    runtime_version = props.JAVA_RUNTIME_VERSION,
  }
end

--- Numeric Java feature version from an info table or version string.
--- @param input table|string|nil
--- @return integer|nil
function M.major_version(input)
  if type(input) == 'table' and type(input.major) == 'number' then
    return input.major
  end
  local version
  if type(input) == 'table' then
    version = input.spec_version or input.version or input.runtime_version
  else
    version = input
  end
  if type(version) ~= 'string' or version == '' then
    return nil
  end
  local first, second = version:match('^(%d+)%.(%d+)')
  if first == '1' and second then
    return tonumber(second)
  end
  if first then
    return tonumber(first)
  end
  return tonumber(version:match('^(%d+)'))
end

--- @param text string
--- @return string
function M.xml_escape(text)
  return (tostring(text)
    :gsub('&', '&amp;')
    :gsub('<', '&lt;')
    :gsub('>', '&gt;')
    :gsub('"', '&quot;'))
end

--- @param id string
--- @return string
function M.safe_id(id)
  return (id:gsub('[^%w_.-]', '_'))
end

-- Installed JDK discovery -----------------------------------------------------

--- @param path string
--- @param suffix string|nil
--- @return string[]
local function glob_paths(pattern, suffix)
  local out = {}
  local expanded = vim.fn.expand(pattern)
  for _, path in ipairs(vim.fn.glob(expanded, false, true)) do
    if suffix and suffix ~= '' then
      path = vim.fs.joinpath(path, suffix)
    end
    out[#out + 1] = path
  end
  return out
end

--- Scan JDK homes from standard locations, SDKMAN, Maven toolchains, managed
--- installs, and JAVA_HOME. Returns metadata sorted by home path.
--- @param opts table|nil { dirs = string[], include_env = boolean }
--- @return table[]
function M.detect_installed(opts)
  opts = opts or {}
  local list = {}
  local seen = {}
  local function add(path, source)
    if type(path) ~= 'string' or path == '' then
      return
    end
    local home = M.resolve_home(path)
    if not home then
      return
    end
    local real = uv.fs_realpath(home) or home
    if seen[real] then
      return
    end
    seen[real] = true
    local info = M.info(home)
    info.home = home
    info.real_home = real
    info.major = M.major_version(info)
    info.source = source or 'installed'
    if info.major then
      list[#list + 1] = info
    end
  end

  local paths = state.data_paths()
  local ok_manifest, manifest = pcall(require, 'netbeans_lsp.manifest')
  if ok_manifest then
    local data = manifest.load()
    for _, entry in pairs(data.jdks or {}) do
      if type(entry) == 'table' and type(entry.home) == 'string' then
        add(entry.home, 'managed')
      end
    end
  end
  local handle = uv.fs_scandir(paths.jdks)
  if handle then
    while true do
      local name = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if not name:match('^%.staging%-') and not name:match('%.old%-') then
        add(vim.fs.joinpath(paths.jdks, name), 'managed')
      end
    end
  end

  if opts.include_env ~= false and vim.env.JAVA_HOME and vim.env.JAVA_HOME ~= '' then
    add(vim.fn.expand(vim.env.JAVA_HOME), 'JAVA_HOME')
  end
  for _, dir in ipairs(opts.dirs or {}) do
    add(dir, 'installed')
  end

  if opts.scan_system ~= false then
    local patterns = {
      { '~/Library/Java/JavaVirtualMachines/*', 'installed' },
      { '/Library/Java/JavaVirtualMachines/*', 'installed' },
      { '/opt/homebrew/opt/openjdk*', 'installed', 'libexec/openjdk.jdk/Contents/Home' },
      { '/usr/local/opt/openjdk*', 'installed', 'libexec/openjdk.jdk/Contents/Home' },
      { '~/.sdkman/candidates/java/*', 'installed' },
      { '~/.jdks/*', 'installed' },
      { '/usr/lib/jvm/*', 'installed' },
      { '/usr/java/*', 'installed' },
      { '/opt/java/*', 'installed' },
      { '/home/linuxbrew/.linuxbrew/opt/openjdk*', 'installed', 'libexec/openjdk.jdk/Contents/Home' },
    }
    for _, spec in ipairs(patterns) do
      for _, path in ipairs(glob_paths(spec[1], spec[3])) do
        add(path, spec[2])
      end
    end
  end

  -- Maven toolchains.xml can point at non-standard JDK homes.
  if opts.toolchains ~= false then
    local toolchains = vim.fn.expand('~/.m2/toolchains.xml')
    local toolchains_text = read_text(toolchains)
    if toolchains_text then
      for jdk_home in toolchains_text:gmatch('<jdkHome>%s*([^<]-)%s*</jdkHome>') do
        jdk_home = jdk_home:gsub('&amp;', '&'):gsub('&lt;', '<'):gsub('&gt;', '>')
        add(vim.trim(jdk_home), 'toolchain')
      end
    end
  end

  table.sort(list, function(a, b)
    if a.major ~= b.major then
      return a.major > b.major
    end
    return a.home < b.home
  end)
  return list
end

--- Resolve the server runtime JDK without downloading anything.
--- @param cfg table|nil resolved setup config
--- @param opts table|nil { include_env = boolean, discover = boolean }
--- @return table resolution { home, info, major, source, notes, missing?, error? }
function M.resolve_server(cfg, opts)
  cfg = cfg or {}
  opts = opts or {}
  local min_major = tonumber(cfg.jdk and cfg.jdk.server_major or 21) or 21
  local notes = {}
  local explicit = cfg.jdk_home
  if explicit ~= nil and explicit ~= '' then
    local home, err = M.resolve_home(explicit)
    local source = 'setup({ jdk_home = ... })'
    if not home then
      return {
        error = ('server jdk_home is invalid (%s): %s'):format(tostring(err), tostring(explicit)),
        source = source,
        notes = notes,
        min_major = min_major,
      }
    end
    local info = M.info(home)
    local major = info.major
    if not info.version or not major then
      return {
        error = ('could not determine Java version for server JDK at %s'):format(home),
        source = source,
        info = info,
        major = major,
        notes = notes,
        min_major = min_major,
      }
    end
    if major < min_major then
      return {
        error = ('server JDK at %s is Java %s, but Java %d or newer is required'):format(
          home,
          tostring(major),
          min_major
        ),
        source = source,
        info = info,
        major = major,
        notes = notes,
        min_major = min_major,
      }
    end
    return { home = home, info = info, major = major, source = source, notes = notes, min_major = min_major }
  end

  if opts.include_env ~= false and vim.env.JAVA_HOME and vim.env.JAVA_HOME ~= '' then
    local jh = vim.fn.expand(vim.env.JAVA_HOME)
    local home = M.resolve_home(jh)
    if home then
      local info = M.info(home)
      local major = info.major
      if not info.version or not major then
        notes[#notes + 1] = 'could not determine Java version for JAVA_HOME: ' .. jh .. '; skipped'
      elseif major >= min_major then
        return { home = home, info = info, major = major, source = 'JAVA_HOME', notes = notes, min_major = min_major }
      else
        notes[#notes + 1] = ('JAVA_HOME uses Java %s, older than required Java %d; skipped'):format(
          tostring(major),
          min_major
        )
      end
    else
      notes[#notes + 1] = 'JAVA_HOME is not a JDK home: ' .. jh
    end
  end

  local scan_system = opts.scan_system
  local toolchains = opts.toolchains
  if type(cfg.jdk) == 'table' then
    if scan_system == nil then
      scan_system = cfg.jdk.scan_system
    end
    if toolchains == nil then
      toolchains = cfg.jdk.toolchains
    end
  end
  local installed = M.detect_installed({
    include_env = false,
    dirs = opts.dirs,
    scan_system = scan_system,
    toolchains = toolchains,
  })
  local function compatible(info)
    return info.major and info.major >= min_major
  end
  local function pick(source_filter)
    local exact, best
    for _, info in ipairs(installed) do
      if compatible(info) and (not source_filter or info.source == source_filter) then
        if info.major == min_major then
          if not exact or info.home < exact.home then
            exact = info
          end
        elseif not best or info.major < best.major or (info.major == best.major and info.home < best.home) then
          best = info
        end
      end
    end
    return exact or best
  end
  local chosen = pick('managed') or pick(nil)
  if chosen then
    local source = chosen.source == 'managed' and ('managed (' .. chosen.major .. ')') or 'installed JDK'
    return {
      home = chosen.home,
      info = chosen,
      major = chosen.major,
      source = source,
      notes = notes,
      min_major = min_major,
      managed = chosen.source == 'managed',
    }
  end
  return {
    missing = true,
    min_major = min_major,
    notes = notes,
  }
end

-- Adoptium / Temurin metadata -------------------------------------------------

local function adoptium_metadata_url(major, params, opts)
  local vendor = opts.vendor or 'eclipse'
  local image_type = opts.image_type or 'jdk'
  return ('https://api.adoptium.net/v3/assets/latest/%s/hotspot?architecture=%s&image_type=%s&os=%s&vendor=%s'):format(
    tostring(major),
    params.arch,
    image_type,
    params.os,
    vendor
  )
end

local function parse_temurin_response(decoded, params, major, vendor, metadata_url)
  if type(decoded) ~= 'table' or #decoded == 0 then
    return nil, 'empty Temurin metadata response'
  end
  for _, item in ipairs(decoded) do
    local binary = item.binary
    local pkg = binary and binary.package
    if type(pkg) == 'table' and type(pkg.link) == 'string' and type(pkg.checksum) == 'string' and type(pkg.name) == 'string' then
      local arch_match = binary.architecture == nil or binary.architecture == params.arch
      local os_match = binary.os == nil or binary.os == params.os
      if arch_match and os_match then
        return {
          url = pkg.link,
          filename = pkg.name,
          sha256 = pkg.checksum,
          size = tonumber(pkg.size),
          major = major,
          version = item.release_name or (type(item.version) == 'table' and item.version.openjdk_version) or nil,
          vendor = item.vendor or vendor,
          os = params.os,
          arch = params.arch,
          metadata_url = metadata_url,
        }
      end
    end
  end
  return nil, ('no Temurin JDK package found for Java %s on %s'):format(tostring(major), params.os .. '-' .. params.arch)
end

--- Look up the latest Temurin GA JDK metadata for a major version.
--- @param major integer|string
--- @param opts table|nil { platform, vendor, image_type, http_text }
--- @return table|nil spec
--- @return string|nil err
function M.lookup_temurin(major, opts)
  opts = opts or {}
  local major_num = tonumber(major)
  if not major_num or major_num < 8 or major_num > 99 then
    return nil, ('invalid JDK major version %q'):format(tostring(major))
  end
  local info = opts.platform or platform.detect()
  local params = platform.adoptium_params(info)
  if not params then
    return nil, ('automatic JDK download is not supported on %s'):format(tostring(info.key))
  end
  local vendor = opts.vendor or 'eclipse'
  local metadata_url = adoptium_metadata_url(major_num, params, opts)
  local fetch = opts.http_text or download.http_text
  local text, err = fetch(metadata_url, opts)
  if not text then
    return nil, 'could not fetch Temurin metadata: ' .. tostring(err)
  end
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok then
    return nil, 'invalid Temurin metadata JSON'
  end
  return parse_temurin_response(decoded, params, major_num, vendor, metadata_url)
end

--- Async variant of lookup_temurin.
--- @param major integer|string
--- @param opts table|nil
--- @param cb fun(spec: table|nil, err: string|nil)
function M.lookup_temurin_async(major, opts, cb)
  opts = opts or {}
  local major_num = tonumber(major)
  if not major_num or major_num < 8 or major_num > 99 then
    vim.schedule(function()
      cb(nil, ('invalid JDK major version %q'):format(tostring(major)))
    end)
    return
  end
  local info = opts.platform or platform.detect()
  local params = platform.adoptium_params(info)
  if not params then
    vim.schedule(function()
      cb(nil, ('automatic JDK download is not supported on %s'):format(tostring(info.key)))
    end)
    return
  end
  local vendor = opts.vendor or 'eclipse'
  local metadata_url = adoptium_metadata_url(major_num, params, opts)
  local fetch = opts.async_http_text or download.http_text_async
  fetch(metadata_url, opts, function(text, err)
    if not text then
      cb(nil, 'could not fetch Temurin metadata: ' .. tostring(err))
      return
    end
    local ok, decoded = pcall(vim.json.decode, text)
    if not ok then
      cb(nil, 'invalid Temurin metadata JSON')
      return
    end
    cb(parse_temurin_response(decoded, params, major_num, vendor, metadata_url))
  end)
end

-- Project JDK requirement detection ------------------------------------------

--- @param text string|nil
--- @return integer|nil
function M.parse_version_major(text)
  if type(text) ~= 'string' then
    return nil
  end
  local trimmed = vim.trim(text)
  if trimmed == '' or trimmed:match('^%${') then
    return nil
  end
  local first, second = trimmed:match('^(%d+)%.(%d+)')
  if first == '1' and second then
    return tonumber(second)
  end
  local major = trimmed:match('^%s*[%a_%-]*(%d+)')
  if major then
    return tonumber(major)
  end
  major = trimmed:match('(%d+)')
  return major and tonumber(major) or nil
end

--- @param root string|nil
--- @return table|nil { major, raw, file }
function M.read_java_version(root)
  if not root then
    return nil
  end
  local path = vim.fs.joinpath(root, '.java-version')
  local text = read_text(path)
  if not text then
    return nil
  end
  for line in text:gmatch('[^\r\n]+') do
    line = vim.trim(line)
    if line ~= '' and not line:match('^#') then
      local major = M.parse_version_major(line)
      if major then
        return { major = major, raw = line, file = path }
      end
    end
  end
  return nil
end

--- @param root string|nil
--- @return table|nil { major, raw, file }
function M.read_sdkmanrc(root)
  if not root then
    return nil
  end
  local path = vim.fs.joinpath(root, '.sdkmanrc')
  local text = read_text(path)
  if not text then
    return nil
  end
  for line in text:gmatch('[^\r\n]+') do
    line = vim.trim(line)
    local key, value = line:match('^([%w_]+)=(.-)$')
    if key == 'java' and value and value ~= '' then
      local major = M.parse_version_major(value)
      if major then
        return { major = major, raw = value, file = path }
      end
    end
  end
  return nil
end

local function decode_xml_entities(text)
  if type(text) ~= 'string' then
    return text
  end
  return text
    :gsub('&lt;', '<')
    :gsub('&gt;', '>')
    :gsub('&quot;', '"')
    :gsub('&apos;', "'")
    :gsub('&amp;', '&')
end

local function pom_context(root)
  if not root then
    return nil
  end
  local path = vim.fs.joinpath(root, 'pom.xml')
  local content = read_text(path)
  if not content then
    return nil
  end
  content = content:gsub('<!%-%-.-%-%->', '')
  local props = {}
  local props_block = content:match('<properties>(.-)</properties>')
  if props_block then
    for key, value in props_block:gmatch('<([%w_%.%-]+)>%s*([^<]-)%s*</[%w_%.%-]+>') do
      props[key] = vim.trim(value)
    end
  end
  local function resolve(value)
    value = vim.trim(value or '')
    for _ = 1, 4 do
      local changed = false
      value = value:gsub('%${([%w_%.%-]+)}', function(name)
        local replacement = props[name]
        if replacement ~= nil then
          changed = true
          return vim.trim(replacement)
        end
        return '${' .. name .. '}'
      end)
      if not changed then
        break
      end
    end
    return value
  end
  return { path = path, content = content, props = props, resolve = resolve }
end

local function maven_version_segments(version)
  local segments = {}
  local normalized = tostring(version or ''):gsub('^[vV]', '')
  for digits in normalized:gmatch('%d+') do
    segments[#segments + 1] = tonumber(digits) or 0
  end
  if #segments == 0 then
    return nil
  end
  return segments
end

local function compare_maven_versions(a, b)
  local left, right = maven_version_segments(a), maven_version_segments(b)
  if not left or not right then
    local la, lb = tostring(a), tostring(b)
    if la == lb then
      return 0
    end
    return la < lb and -1 or 1
  end
  for index = 1, math.max(#left, #right) do
    local x, y = left[index] or 0, right[index] or 0
    if x ~= y then
      return x < y and -1 or 1
    end
  end
  return 0
end

--- Parse a Maven version requirement (plain version or version range/union).
--- @param spec string|nil
--- @return table|nil { exact = boolean, raw = string, intervals? = table[] }
function M.parse_maven_version_range(spec)
  if type(spec) ~= 'string' then
    return nil
  end
  spec = vim.trim(spec)
  if spec == '' then
    return nil
  end
  local first = spec:sub(1, 1)
  if first ~= '[' and first ~= '(' then
    return { exact = true, raw = spec }
  end
  local intervals = {}
  local pos = 1
  while pos <= #spec do
    while pos <= #spec and spec:sub(pos, pos):match('[%s,]') do
      pos = pos + 1
    end
    if pos > #spec then
      break
    end
    local open = spec:sub(pos, pos)
    if open ~= '[' and open ~= '(' then
      return nil
    end
    local comma = spec:find(',', pos + 1, true)
    local close_at = spec:find('[%]%)]', pos + 1)
    if not close_at then
      return nil
    end
    if not comma or close_at < comma then
      local content = vim.trim(spec:sub(pos + 1, close_at - 1))
      if
        open ~= '['
        or spec:sub(close_at, close_at) ~= ']'
        or content == ''
        or content:find(',', 1, true)
      then
        return nil
      end
      intervals[#intervals + 1] = {
        lower = content,
        upper = content,
        lower_inc = true,
        upper_inc = true,
        single = true,
      }
      pos = close_at + 1
    else
      local lower = vim.trim(spec:sub(pos + 1, comma - 1))
      local close_pos = spec:find('[%]%)]', comma + 1)
      if not close_pos then
        return nil
      end
      local upper = vim.trim(spec:sub(comma + 1, close_pos - 1))
      if upper:find('[%[%(]') then
        return nil
      end
      intervals[#intervals + 1] = {
        lower = lower ~= '' and lower or nil,
        upper = upper ~= '' and upper or nil,
        lower_inc = open == '[',
        upper_inc = spec:sub(close_pos, close_pos) == ']',
      }
      pos = close_pos + 1
    end
    local next_char = spec:sub(pos, pos)
    if next_char ~= '' and not next_char:match('[%s,]') then
      return nil
    end
  end
  if #intervals == 0 then
    return nil
  end
  return { exact = false, intervals = intervals, raw = spec }
end

local function maven_version_in_interval(version, interval)
  if interval.single then
    return compare_maven_versions(version, interval.lower) == 0
  end
  if interval.lower then
    local cmp = compare_maven_versions(version, interval.lower)
    if cmp < 0 or (cmp == 0 and not interval.lower_inc) then
      return false
    end
  end
  if interval.upper then
    local cmp = compare_maven_versions(version, interval.upper)
    if cmp > 0 or (cmp == 0 and not interval.upper_inc) then
      return false
    end
  end
  return true
end

--- Match a parsed Maven JDK toolchain requirement against a toolchain candidate
--- using Maven's exact-version or version-range and case-insensitive vendor rules.
--- @param requirement table
--- @param candidate table { version = string, vendor = string|nil, home = string }
--- @return boolean
function M.match_maven_toolchain(requirement, candidate)
  if type(requirement) ~= 'table' or type(candidate) ~= 'table' then
    return false
  end
  if requirement.vendor ~= nil and requirement.vendor ~= '' then
    if type(candidate.vendor) ~= 'string' then
      return false
    end
    if vim.trim(candidate.vendor):lower() ~= vim.trim(requirement.vendor):lower() then
      return false
    end
  end
  if requirement.version ~= nil and requirement.version ~= '' then
    if type(candidate.version) ~= 'string' or vim.trim(candidate.version) == '' then
      return false
    end
    local range = M.parse_maven_version_range(requirement.version)
    if not range then
      return false
    end
    if range.exact then
      return vim.trim(candidate.version) == vim.trim(requirement.version)
    end
    for _, interval in ipairs(range.intervals) do
      if maven_version_in_interval(vim.trim(candidate.version), interval) then
        return true
      end
    end
    return false
  end
  return true
end

--- Read Maven JDK toolchains from ~/.m2/toolchains.xml (or opts.path).
--- @param opts table|nil { path = string }
--- @return table[] entries { version, vendor, home, jdk_home }
--- @return string path
function M.read_maven_toolchains(opts)
  opts = opts or {}
  local path = opts.path or vim.fs.joinpath(vim.fn.expand('~'), '.m2', 'toolchains.xml')
  local text = read_text(path)
  local entries = {}
  if not text then
    return entries, path
  end
  text = text:gsub('<!%-%-.-%-%-->', '')
  for block in text:gmatch('<toolchain>(.-)</toolchain>') do
    local kind = block:match('<type>%s*([^<]-)%s*</type>')
    if kind and vim.trim(kind) == 'jdk' then
      local provides = block:match('<provides>(.-)</provides>') or ''
      local version = provides:match('<version>%s*([^<]-)%s*</version>')
      local vendor = provides:match('<vendor>%s*([^<]-)%s*</vendor>')
      local jdk_home = block:match('<jdkHome>%s*([^<]-)%s*</jdkHome>')
      if jdk_home and (version or vendor) then
        version = version and decode_xml_entities(vim.trim(version)) or nil
        vendor = vendor and decode_xml_entities(vim.trim(vendor)) or nil
        if version == '' then
          version = nil
        end
        if vendor == '' then
          vendor = nil
        end
        jdk_home = decode_xml_entities(vim.trim(jdk_home))
        local valid_home = M.resolve_home(jdk_home)
        entries[#entries + 1] = {
          version = version,
          vendor = vendor,
          home = valid_home or M.abs(jdk_home),
          jdk_home = jdk_home,
          valid = valid_home ~= nil,
        }
      end
    end
  end
  return entries, path
end

--- Parse Maven JDK toolchain requirements from pom.xml.
--- Supports maven-toolchains-plugin <toolchains><jdk> and plugin-level
--- <jdkToolchain>, including property-resolved versions, ranges, and vendors.
--- @param root string|nil
--- @return table|nil requirement { kind, version?, vendor?, source, file }
function M.parse_maven_toolchain(root)
  local ctx = pom_context(root)
  if not ctx then
    return nil
  end
  local function requirement_from(block)
    if type(block) ~= 'string' or block == '' then
      return nil
    end
    local version = block:match('<version>%s*([^<]-)%s*</version>')
    local vendor = block:match('<vendor>%s*([^<]-)%s*</vendor>')
    version = version and vim.trim(ctx.resolve(version)) or nil
    vendor = vendor and vim.trim(ctx.resolve(vendor)) or nil
    if version == '' then
      version = nil
    end
    if vendor == '' then
      vendor = nil
    end
    if not version and not vendor then
      return nil
    end
    return {
      kind = 'toolchain',
      version = version,
      vendor = vendor,
      source = 'pom.xml (maven toolchain)',
      file = ctx.path,
    }
  end
  local toolchains = ctx.content:match('<toolchains>(.-)</toolchains>')
  if toolchains then
    local block = toolchains:match('<jdk>(.-)</jdk>') or toolchains:match('<jdkToolchain>(.-)</jdkToolchain>')
    local requirement = requirement_from(block)
    if requirement then
      return requirement
    end
  end
  local jdk_toolchain = ctx.content:match('<jdkToolchain>(.-)</jdkToolchain>')
  local requirement = requirement_from(jdk_toolchain)
  if requirement then
    return requirement
  end
  local legacy = ctx.content:match('<toolchain>(.-)</toolchain>')
  if legacy and legacy:match('<type>%s*jdk%s*</type>') then
    return requirement_from(legacy)
  end
  return nil
end

--- Resolve the project's Maven JDK toolchain requirement separately from the
--- JVM that runs Maven, using entries from toolchains.xml.
--- @param cfg table|nil
--- @param root string|nil
--- @param opts table|nil { requirement = table, toolchains_file = string, path = string }
--- @return table|nil result { requirement, matched, home?, version?, vendor?, source?, error?, matches }
function M.resolve_maven_toolchain(cfg, root, opts)
  local _ = cfg
  opts = opts or {}
  local requirement = type(opts.requirement) == 'table' and opts.requirement or M.parse_maven_toolchain(root)
  if not requirement then
    return nil
  end
  local entries, path = M.read_maven_toolchains({ path = opts.toolchains_file or opts.path })
  local matches = {}
  for _, entry in ipairs(entries) do
    if M.match_maven_toolchain(requirement, entry) then
      matches[#matches + 1] = entry
    end
  end
  if #matches > 0 then
    local chosen = matches[1]
    return {
      requirement = requirement,
      matched = true,
      home = chosen.home,
      version = chosen.version,
      vendor = chosen.vendor,
      source = 'toolchains.xml',
      file = path,
      matches = matches,
    }
  end
  local description = requirement.version or '*'
  if requirement.vendor then
    description = description .. ' vendor ' .. requirement.vendor
  end
  return {
    requirement = requirement,
    matched = false,
    error = ('no JDK toolchain in %s matches %s'):format(path, description),
    file = path,
    matches = {},
  }
end

--- @param root string|nil
--- @return table { major?, source? }
function M.parse_maven_java(root)
  local ctx = pom_context(root)
  if not ctx then
    return {}
  end
  local content = ctx.content
  local keys = {
    'maven.compiler.release',
    'maven.compiler.source',
    'maven.compiler.target',
    'java.version',
    'jdk.version',
  }
  for _, key in ipairs(keys) do
    local value = ctx.props[key] or content:match('<' .. key:gsub('%.', '%.') .. '>%s*([^<]-)%s*</')
    if value then
      local major = M.parse_version_major(ctx.resolve(value))
      if major then
        return { major = major, source = 'pom.xml (' .. key .. ')', file = ctx.path }
      end
    end
  end
  for _, tag in ipairs({ 'release', 'source', 'target' }) do
    local value = content:match('<' .. tag .. '>%s*([^<]-)%s*</' .. tag .. '>')
    local major = M.parse_version_major(ctx.resolve(value))
    if major then
      return { major = major, source = 'pom.xml (' .. tag .. ')', file = ctx.path }
    end
  end
  return {}
end

--- @param suffix string|nil e.g. "17" or "1_8" from JavaVersion.VERSION_1_8
--- @return integer|nil
local function parse_java_enum(suffix)
  if not suffix then
    return nil
  end
  local first, second = suffix:match('^(%d+)_(%d+)$')
  if first == '1' and second then
    return tonumber(second)
  end
  local major = suffix:match('^(%d+)')
  return major and tonumber(major) or nil
end

--- @param root string|nil
--- @return table { major?, source?, kind? }
function M.parse_gradle_java(root)
  if not root then
    return {}
  end
  for _, file in ipairs({ 'build.gradle', 'build.gradle.kts' }) do
    local path = vim.fs.joinpath(root, file)
    local content = read_text(path)
    if content then
      local toolchain = content:match('JavaLanguageVersion%.of%s*%(%s*["\']?([%d_%.]+)')
        or content:match('jvmToolchain%s*%(%s*["\']?([%d_%.]+)')
      if toolchain then
        local major = parse_java_enum(toolchain) or M.parse_version_major(toolchain)
        if major then
          return { major = major, source = file .. ' toolchain', kind = 'toolchain', file = path }
        end
      end
      local major
      local enum = content:match('sourceCompatibility%s*=%s*JavaVersion%.VERSION_([%d_]+)')
        or content:match('targetCompatibility%s*=%s*JavaVersion%.VERSION_([%d_]+)')
      if enum then
        major = parse_java_enum(enum)
      end
      if not major then
        local version_text = content:match('sourceCompatibility%s*=%s*JavaVersion%.toVersion%s*%(%s*["\']([^"\']+)["\']')
          or content:match('targetCompatibility%s*=%s*JavaVersion%.toVersion%s*%(%s*["\']([^"\']+)["\']')
        if version_text then
          major = M.parse_version_major(version_text)
        end
      end
      if not major then
        local version_text = content:match('sourceCompatibility%s*=%s*["\']?([%d_%.]+)["\']?')
          or content:match('targetCompatibility%s*=%s*["\']?([%d_%.]+)["\']?')
        if version_text then
          major = M.parse_version_major(version_text)
        end
      end
      if not major then
        local kotlin_target = content:match('JvmTarget%.JVM_([%d_]+)')
          or content:match('jvmTarget%s*=%s*["\']?([%d_%.]+)')
        if kotlin_target then
          major = parse_java_enum(kotlin_target) or M.parse_version_major(kotlin_target)
        end
      end
      if major then
        return { major = major, source = file .. ' compatibility', kind = 'compatibility', file = path }
      end
    end
  end
  return {}
end

--- Read the Gradle wrapper version from gradle-wrapper.properties.
--- @param root string|nil
--- @return table|nil { version, file, distribution_url }
function M.gradle_wrapper(root)
  if not root then
    return nil
  end
  local path = vim.fs.joinpath(root, 'gradle', 'wrapper', 'gradle-wrapper.properties')
  local text = read_text(path)
  if not text then
    return nil
  end
  local url = text:match('distributionUrl%s*=%s*([^\r\n]+)')
  if not url then
    return nil
  end
  local normalized = url:gsub('\\:', ':'):gsub('\\=', '=')
  local version = normalized:match('gradle%-([%d][%d%.]*)%-')
    or normalized:match('gradle%-([%d][%d%.]*)%.zip')
  if not version then
    return nil
  end
  return { version = version, file = path, distribution_url = normalized }
end

--- @param version string
--- @param target string
--- @return boolean
local function version_ge(version, target)
  local function parts(v)
    local out = {}
    for piece in tostring(v):gmatch('%d+') do
      out[#out + 1] = tonumber(piece)
    end
    return out
  end
  local a, b = parts(version), parts(target)
  for index = 1, math.max(#a, #b) do
    local left, right = a[index] or 0, b[index] or 0
    if left ~= right then
      return left > right
    end
  end
  return true
end

--- Official Gradle/Java runtime compatibility bounds for the wrapper version.
--- @param version string|nil
--- @return table { min_java = integer, max_java = integer }
function M.gradle_compat(version)
  if not version then
    return { min_java = 8, max_java = 27 }
  end
  local max_java
  local min_java = 8
  if version_ge(version, '9.8') then
    max_java = 27
  elseif version_ge(version, '9.4') then
    max_java = 26
  elseif version_ge(version, '9.1') then
    max_java = 25
  elseif version_ge(version, '9.0') then
    max_java = 24
  elseif version_ge(version, '8.14') then
    max_java = 24
  elseif version_ge(version, '8.10') then
    max_java = 23
  elseif version_ge(version, '8.8') then
    max_java = 22
  elseif version_ge(version, '8.5') then
    max_java = 21
  elseif version_ge(version, '8.3') then
    max_java = 20
  elseif version_ge(version, '7.6') then
    max_java = 19
  elseif version_ge(version, '7.5') then
    max_java = 18
  elseif version_ge(version, '7.3') then
    max_java = 17
  elseif version_ge(version, '7.0') then
    max_java = 16
  elseif version_ge(version, '6.7') then
    max_java = 15
  elseif version_ge(version, '6.3') then
    max_java = 14
  elseif version_ge(version, '6.0') then
    max_java = 13
  elseif version_ge(version, '5.4') then
    max_java = 12
  elseif version_ge(version, '5.0') then
    max_java = 11
  elseif version_ge(version, '4.7') then
    max_java = 10
  elseif version_ge(version, '4.3') then
    max_java = 9
  else
    max_java = 8
  end
  if version_ge(version, '9.0') then
    min_java = 17
  end
  return { min_java = min_java, max_java = max_java }
end

--- Whether `root` looks like a Gradle build (Gradle JDK resolution must not
--- run for Maven-only project roots).
--- @param root string|nil
--- @return boolean
function M.is_gradle_root(root)
  if type(root) ~= 'string' or root == '' then
    return false
  end
  for _, marker in ipairs({
    'settings.gradle',
    'settings.gradle.kts',
    'build.gradle',
    'build.gradle.kts',
    'gradle/wrapper/gradle-wrapper.properties',
  }) do
    if is_file(vim.fs.joinpath(root, marker)) then
      return true
    end
  end
  return false
end

--- Combine project JDK requirement sources.
--- @param root string|nil
--- @return table requirements
function M.project_requirements(root)
  local req = { root = root, sources = {}, notes = {} }
  if not root or type(root) ~= 'string' then
    return req
  end
  local function set_target(major, source)
    req.sources[#req.sources + 1] = { source = source, major = major }
    if not req.target_major then
      req.target_major = major
      req.target_source = source
    elseif req.target_major ~= major then
      req.notes[#req.notes + 1] = ('project JDK sources disagree: %s wants Java %d, %s wants Java %d'):format(
        tostring(req.target_source),
        req.target_major,
        tostring(source),
        major
      )
    end
  end

  local java_version = M.read_java_version(root)
  if java_version then
    req.java_version = java_version
    set_target(java_version.major, '.java-version')
  end
  local sdkman = M.read_sdkmanrc(root)
  if sdkman then
    req.sdkmanrc = sdkman
    set_target(sdkman.major, '.sdkmanrc')
  end
  local gradle_java = M.parse_gradle_java(root)
  if gradle_java.major then
    req.gradle_java = gradle_java
    if gradle_java.kind == 'toolchain' then
      req.toolchain_major = gradle_java.major
      req.toolchain_source = gradle_java.source
    else
      req.compile_major = gradle_java.major
      req.compile_source = gradle_java.source
    end
    set_target(gradle_java.major, gradle_java.source)
  end
  local maven = M.parse_maven_java(root)
  if maven.major then
    req.maven_java = maven
    req.maven_compile_major = maven.major
    set_target(maven.major, maven.source)
  end
  local maven_toolchain = M.parse_maven_toolchain(root)
  if maven_toolchain then
    req.maven_toolchain = maven_toolchain
  end
  local wrapper = M.gradle_wrapper(root)
  if wrapper then
    req.gradle_wrapper = wrapper
    req.gradle_version = wrapper.version
    req.gradle_compat = M.gradle_compat(wrapper.version)
  end
  return req
end

--- Pick a sensible LTS daemon runtime within a Gradle compatibility interval.
--- @param version string|nil
--- @param min_java integer
--- @param max_java integer
--- @return integer
local function wrapper_preferred(version, min_java, max_java)
  for _, candidate in ipairs({ 21, 17, 11, 8 }) do
    if candidate >= min_java and candidate <= max_java then
      if candidate ~= 21 or version_ge(version or '0', '8.5') then
        return candidate
      end
    end
  end
  return math.max(min_java, math.min(max_java, 17))
end

--- Select the Gradle runtime JDK for a project from shared resolution rules.
--- Compilation/toolchain targets are preferences for the daemon runtime, but
--- the daemon runtime itself must stay inside the wrapper's supported Java
--- interval (including after an automatic download).
--- @param cfg table|nil resolved setup config
--- @param root string|nil project build root
--- @param opts table|nil { ensure = boolean, allow_fallback = boolean, dirs = string[], allow_non_gradle = boolean }
--- @return table|nil resolution { home, info, major, source, ... } | { error = ... } | nil
function M.resolve_gradle(cfg, root, opts)
  cfg = cfg or {}
  opts = opts or {}
  if not M.is_gradle_root(root) and opts.allow_non_gradle ~= true then
    return nil
  end
  local req = M.project_requirements(root)
  if
    type(opts.wrapper_version) == 'string'
    and opts.wrapper_version ~= ''
    and (opts.wrapper_override == true or not req.gradle_version)
  then
    req.gradle_wrapper = {
      version = opts.wrapper_version,
      file = opts.wrapper_file,
    }
    req.gradle_version = opts.wrapper_version
    req.gradle_compat = M.gradle_compat(opts.wrapper_version)
  end
  local notes = vim.list_extend({}, req.notes or {})
  local wrapper_compat = req.gradle_compat
  local wrapper_min = wrapper_compat and wrapper_compat.min_java or 8
  local wrapper_max = wrapper_compat and wrapper_compat.max_java
  local wrapper_version = req.gradle_version
  local target = req.target_major
  local desired, desired_source
  if target then
    if target < wrapper_min then
      desired = wrapper_min
      desired_source = req.target_source
      notes[#notes + 1] = (
        'project target Java %d is below Gradle %s minimum runtime Java %d; using Java %d for the Gradle daemon'
      ):format(target, tostring(wrapper_version or '?'), wrapper_min, desired)
    elseif wrapper_max and target > wrapper_max then
      desired = wrapper_preferred(wrapper_version, wrapper_min, wrapper_max)
      desired_source = req.target_source
      notes[#notes + 1] = (
        'project target Java %d exceeds Gradle %s max supported Java %d; using Java %d for the Gradle daemon'
      ):format(target, tostring(wrapper_version or '?'), wrapper_max, desired)
    else
      desired = target
      desired_source = req.target_source
    end
  elseif wrapper_version then
    desired = wrapper_preferred(wrapper_version, wrapper_min, wrapper_max)
    desired_source = 'Gradle wrapper ' .. wrapper_version
  end
  if not desired then
    return nil
  end
  desired = math.max(wrapper_min, math.min(wrapper_max or desired, desired))

  local scan_system = opts.scan_system
  local toolchains = opts.toolchains
  if type(cfg.jdk) == 'table' then
    if scan_system == nil then
      scan_system = cfg.jdk.scan_system
    end
    if toolchains == nil then
      toolchains = cfg.jdk.toolchains
    end
  end
  local installed = M.detect_installed({
    dirs = opts.dirs,
    scan_system = scan_system,
    toolchains = toolchains,
    include_env = opts.include_env,
  })
  -- Offer the resolved server JDK as a candidate too (for example an explicit
  -- nonstandard jdk_home), subject to the wrapper interval below.
  local ok_server, server_res = pcall(M.resolve_server, cfg, {
    dirs = opts.dirs,
    scan_system = scan_system,
    toolchains = toolchains,
    include_env = opts.include_env,
  })
  if ok_server and server_res and server_res.home and server_res.info and server_res.info.major then
    local real = uv.fs_realpath(server_res.home) or server_res.home
    local existing_info
    for _, info in ipairs(installed) do
      if (info.real_home or info.home) == real then
        existing_info = info
        break
      end
    end
    local explicit_server = type(cfg.jdk_home) == 'string' and cfg.jdk_home ~= ''
    if existing_info then
      if explicit_server then
        existing_info.source = 'server'
      end
    else
      local info = vim.deepcopy(server_res.info)
      info.home = server_res.home
      info.real_home = real
      info.major = server_res.info.major or server_res.major
      info.source = 'server'
      installed[#installed + 1] = info
    end
  end
  local function compatible(info)
    if not info.major then
      return false
    end
    if info.major < wrapper_min then
      return false
    end
    if wrapper_max and info.major > wrapper_max then
      return false
    end
    return true
  end
  local function score(info, exact)
    local source_rank = (info.source == 'JAVA_HOME' or info.source == 'server') and 1
      or (info.source == 'managed' and 2 or 3)
    if exact then
      return source_rank * 1000 + info.major
    end
    local distance = math.abs(info.major - desired)
    return source_rank * 1000 + distance * 10 + info.major
  end
  local exact, fallback
  for _, info in ipairs(installed) do
    if compatible(info) then
      if info.major == desired then
        if not exact or score(info, true) < score(exact, true) then
          exact = info
        end
      elseif opts.allow_fallback ~= false then
        if not fallback or score(info, false) < score(fallback, false) then
          fallback = info
        end
      end
    end
  end
  local chosen = exact
  if not chosen and fallback then
    chosen = fallback
    notes[#notes + 1] = ('JDK %d not found; using compatible JDK %d'):format(desired, chosen.major)
  end
  if chosen then
    local source = chosen.source == 'managed' and ('managed (' .. chosen.major .. ')') or chosen.source
    return {
      home = chosen.home,
      info = chosen,
      major = chosen.major,
      source = source,
      requested_major = desired,
      requested_source = desired_source,
      target_major = req.target_major,
      target_source = req.target_source,
      toolchain_major = req.toolchain_major,
      compile_major = req.compile_major,
      gradle_version = wrapper_version,
      wrapper_min = wrapper_min,
      wrapper_max = wrapper_max,
      requirements = req,
      notes = notes,
      effective = 'gradle_jdk',
    }
  end

  local auto_allowed = opts.ensure == true
    and cfg.auto_install ~= false
    and (type(cfg.jdk) ~= 'table' or cfg.jdk.auto_install ~= false)
  if auto_allowed then
    local installer = require('netbeans_lsp.installer')
    local result, err = installer.ensure_jdk(cfg, {
      major = desired,
      platform = opts.platform,
      http_text = opts.http_text,
      async_http_text = opts.async_http_text,
      transport = opts.transport,
    })
    if not result then
      return {
        error = err or ('could not install JDK %d'):format(desired),
        requested_major = desired,
        target_major = req.target_major,
        target_source = req.target_source,
        toolchain_major = req.toolchain_major,
        compile_major = req.compile_major,
        gradle_version = wrapper_version,
        wrapper_min = wrapper_min,
        wrapper_max = wrapper_max,
        requirements = req,
        notes = notes,
      }
    end
    local info = result.info or M.info(result.home)
    local result_major = info.major or M.major_version(info)
    if not result_major or result_major < wrapper_min or (wrapper_max and result_major > wrapper_max) then
      return {
        error = (
          'installed JDK Java %s is outside Gradle %s supported runtime range Java %d-%s'
        ):format(
          tostring(result_major or 'unknown'),
          tostring(wrapper_version or '?'),
          wrapper_min,
          tostring(wrapper_max or '?')
        ),
        requested_major = desired,
        target_major = req.target_major,
        target_source = req.target_source,
        toolchain_major = req.toolchain_major,
        compile_major = req.compile_major,
        gradle_version = wrapper_version,
        wrapper_min = wrapper_min,
        wrapper_max = wrapper_max,
        requirements = req,
        notes = notes,
      }
    end
    info.major = result_major
    return {
      home = result.home,
      info = info,
      major = result_major,
      source = result.source or ('managed (' .. result_major .. ')'),
      requested_major = desired,
      requested_source = desired_source,
      target_major = req.target_major,
      target_source = req.target_source,
      toolchain_major = req.toolchain_major,
      compile_major = req.compile_major,
      gradle_version = wrapper_version,
      wrapper_min = wrapper_min,
      wrapper_max = wrapper_max,
      requirements = req,
      notes = notes,
      effective = 'gradle_jdk',
      installed = true,
    }
  end
  return {
    error = ('no compatible JDK for Java %d found (Gradle %s supports Java %d-%s); install JDK %d or configure gradle_jdk'):format(
      desired,
      tostring(wrapper_version or '?'),
      wrapper_min,
      tostring(wrapper_max or '?'),
      desired
    ),
    requested_major = desired,
    target_major = req.target_major,
    target_source = req.target_source,
    toolchain_major = req.toolchain_major,
    compile_major = req.compile_major,
    gradle_version = wrapper_version,
    wrapper_min = wrapper_min,
    wrapper_max = wrapper_max,
    requirements = req,
    notes = notes,
  }
end

--- Resolve the Java runtime for Maven execution.
---
--- Explicit `maven_jdk` (or `maven.jdk_home`) wins. Otherwise project
--- requirements (`.java-version`, `.sdkmanrc`, Maven compiler configuration)
--- select an exact JDK when available, with a newer compatible JDK fallback.
--- Maven JDK toolchain requirements are resolved separately against
--- toolchains.xml and never become the Maven runtime JVM; when a toolchain owns
--- the project's compilation target, the Maven runtime prefers the resolved
--- server JDK or the best available runtime independently. With no project
--- target, the resolved server JDK is preferred.
--- @param cfg table|nil resolved setup config
--- @param root string|nil Maven project root
--- @param opts table|nil { ensure = boolean, allow_fallback = boolean, dirs = string[], scan_system = boolean, toolchains = boolean, include_env = boolean, platform = string, http_text = function, transport = function, toolchains_file = string }
--- @return table|nil resolution { home, info, major, source, effective, toolchain?, ... } | { error = ... } | nil
function M.resolve_maven(cfg, root, opts)
  cfg = cfg or {}
  opts = opts or {}
  local req = M.project_requirements(root)
  local notes = vim.list_extend({}, req.notes or {})
  local toolchain_resolution = req.maven_toolchain
      and M.resolve_maven_toolchain(cfg, root, opts)
    or nil
  local explicit = opts.maven_jdk
  if explicit == nil then
    explicit = cfg.maven_jdk
  end
  if explicit == nil and type(cfg.maven) == 'table' then
    explicit = cfg.maven.jdk_home
  end
  if type(explicit) == 'function' then
    local ok, value = pcall(explicit, root)
    if not ok then
      return {
        error = 'maven_jdk function failed: ' .. tostring(value),
        requirements = req,
        notes = notes,
        toolchain = toolchain_resolution,
      }
    end
    explicit = value
  end
  if explicit ~= nil and explicit ~= '' then
    if type(explicit) ~= 'string' then
      return {
        error = 'invalid maven_jdk value: ' .. tostring(explicit),
        requirements = req,
        notes = notes,
        toolchain = toolchain_resolution,
      }
    end
    local home, err = M.resolve_home(explicit)
    if not home then
      return {
        error = 'maven_jdk is invalid: ' .. tostring(err),
        requirements = req,
        notes = notes,
        toolchain = toolchain_resolution,
      }
    end
    local info = M.info(home)
    local major = info.major
    if not info.version or not major then
      return {
        error = 'could not determine Java version for maven_jdk at ' .. home,
        requirements = req,
        notes = notes,
        toolchain = toolchain_resolution,
      }
    end
    return {
      home = home,
      info = info,
      major = major,
      source = 'maven_jdk',
      effective = 'maven_jdk',
      requested_major = major,
      target_major = req.target_major,
      target_source = req.target_source,
      requirements = req,
      notes = notes,
      toolchain = toolchain_resolution,
    }
  end

  local scan_system = opts.scan_system
  local toolchains = opts.toolchains
  if type(cfg.jdk) == 'table' then
    if scan_system == nil then
      scan_system = cfg.jdk.scan_system
    end
    if toolchains == nil then
      toolchains = cfg.jdk.toolchains
    end
  end
  local installed = M.detect_installed({
    dirs = opts.dirs,
    scan_system = scan_system,
    toolchains = toolchains,
    include_env = opts.include_env,
  })
  local ok_server, server_res = pcall(M.resolve_server, cfg, {
    dirs = opts.dirs,
    scan_system = scan_system,
    toolchains = toolchains,
    include_env = opts.include_env,
  })
  if ok_server and server_res and server_res.home and server_res.info and server_res.info.major then
    local real = uv.fs_realpath(server_res.home) or server_res.home
    local existing_info
    for _, info in ipairs(installed) do
      if (info.real_home or info.home) == real then
        existing_info = info
        break
      end
    end
    local explicit_server = (type(cfg.jdk_home) == 'string' and cfg.jdk_home ~= '')
    if existing_info then
      if explicit_server then
        existing_info.source = 'server'
      end
    else
      local info = vim.deepcopy(server_res.info)
      info.home = server_res.home
      info.real_home = real
      info.major = server_res.info.major or server_res.major
      info.source = 'server'
      installed[#installed + 1] = info
    end
  end

  local desired, desired_source = req.target_major, req.target_source
  if
    desired
    and req.maven_toolchain
    and req.maven_java
    and desired_source == req.maven_java.source
  then
    desired = nil
    desired_source = nil
    notes[#notes + 1] = 'Maven toolchain is resolved separately; selecting the Maven runtime JDK independently of the Maven compile target'
  end

  local function source_rank(info)
    return (info.source == 'JAVA_HOME' or info.source == 'server') and 1
        or (info.source == 'managed' and 2 or 3)
  end
  local function exact_score(info)
    return source_rank(info) * 1000 - (info.major or 0)
  end
  local function fallback_score(info)
    local distance = math.abs((info.major or 0) - (desired or 0))
    return distance * 10 + source_rank(info)
  end

  if not desired then
    if server_res and server_res.home and server_res.info then
      return {
        home = server_res.home,
        info = server_res.info,
        major = server_res.major or server_res.info.major,
        source = 'server',
        effective = 'server',
        requirements = req,
        notes = notes,
        target_major = req.target_major,
        target_source = req.target_source,
        toolchain = toolchain_resolution,
      }
    end
    local best
    for _, info in ipairs(installed) do
      if info.home and info.major and (not best or exact_score(info) < exact_score(best)) then
        best = info
      end
    end
    if best then
      return {
        home = best.home,
        info = best,
        major = best.major,
        source = best.source,
        effective = 'maven_jdk',
        requirements = req,
        notes = notes,
        target_major = req.target_major,
        target_source = req.target_source,
        toolchain = toolchain_resolution,
      }
    end
    return nil
  end

  local exact, fallback
  for _, info in ipairs(installed) do
    if info.home and info.major then
      if info.major == desired then
        if not exact or exact_score(info) < exact_score(exact) then
          exact = info
        end
      elseif opts.allow_fallback ~= false and info.major > desired then
        if not fallback or fallback_score(info) < fallback_score(fallback) then
          fallback = info
        end
      end
    end
  end
  local chosen = exact or fallback
  if not chosen and opts.ensure == true then
    local auto_allowed = cfg.auto_install ~= false
      and (type(cfg.jdk) ~= 'table' or cfg.jdk.auto_install ~= false)
      and (type(cfg.maven) ~= 'table' or cfg.maven.auto_install ~= false)
    if auto_allowed then
      local installer = require('netbeans_lsp.installer')
      local result, err = installer.ensure_jdk(cfg, {
        major = desired,
        platform = opts.platform,
        http_text = opts.http_text,
        async_http_text = opts.async_http_text,
        transport = opts.transport,
      })
      if not result then
        return {
          error = err or ('could not install JDK %d for Maven'):format(desired),
          requested_major = desired,
          requested_source = desired_source,
          target_major = req.target_major,
          target_source = req.target_source,
          requirements = req,
          notes = notes,
          toolchain = toolchain_resolution,
        }
      end
      local info = result.info or M.info(result.home)
      local result_major = info.major or M.major_version(info)
      if not result_major or result_major < desired then
        return {
          error = ('installed JDK Java %s is not compatible with Maven project target Java %d'):format(
            tostring(result_major or 'unknown'),
            desired
          ),
          requested_major = desired,
          requested_source = desired_source,
          target_major = req.target_major,
          target_source = req.target_source,
          requirements = req,
          notes = notes,
          toolchain = toolchain_resolution,
        }
      end
      info.major = result_major
      return {
        home = result.home,
        info = info,
        major = result_major,
        source = result.source or ('managed (' .. result_major .. ')'),
        effective = 'maven_jdk',
        requested_major = desired,
        requested_source = desired_source,
        target_major = req.target_major,
        target_source = req.target_source,
        requirements = req,
        notes = notes,
        toolchain = toolchain_resolution,
        installed = true,
      }
    end
  end
  if chosen then
    if not exact then
      notes[#notes + 1] = ('JDK %d not found; using compatible JDK %d for Maven'):format(
        desired,
        chosen.major
      )
    end
    local source = chosen.source == 'managed' and ('managed (' .. chosen.major .. ')') or chosen.source
    return {
      home = chosen.home,
      info = chosen,
      major = chosen.major,
      source = source,
      effective = 'maven_jdk',
      requested_major = desired,
      requested_source = desired_source,
      target_major = req.target_major,
      target_source = req.target_source,
      requirements = req,
      notes = notes,
      toolchain = toolchain_resolution,
    }
  end
  return {
    error = ('no compatible JDK for Java %d found for Maven project (%s); install JDK %d or configure maven_jdk'):format(
      desired,
      tostring(desired_source or 'project target'),
      desired
    ),
    requested_major = desired,
    requested_source = desired_source,
    target_major = req.target_major,
    target_source = req.target_source,
    requirements = req,
    notes = notes,
    toolchain = toolchain_resolution,
  }
end

return M
