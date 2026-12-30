--- Locate the build root Neovim should hand to NetBeans.
---
--- Plain `root_markers` stop at the nearest directory with any marker. That is
--- wrong for two layouts this plugin supports:
---
---  * a Maven module has its own `pom.xml`, but the build root is the
---    aggregator above it that lists the module (possibly through another
---    aggregator),
---  * a Gradle subproject has only `build.gradle`; its build root is the
---    ancestor with `settings.gradle`.
---
--- A nested, independent build inside a larger checkout keeps its own root;
--- `.git` is only a last-resort root when no build file is found inside it.

local M = {}

local function is_file(path)
  return vim.fn.filereadable(path) == 1
end

local function stat(path)
  return vim.uv.fs_stat(path)
end

local function trim_trailing_slash(path)
  if #path > 1 and path:sub(-1) == '/' then
    return path:sub(1, -2)
  end
  return path
end

--- Absolute, normalized path without a trailing slash.
--- @param path string
--- @return string
local function abspath(path)
  path = vim.fs.normalize(path)
  if not path:match('^/') then
    path = vim.fs.joinpath(vim.uv.cwd(), path)
    path = vim.fs.normalize(path)
  end
  return trim_trailing_slash(path)
end
M.abspath = abspath

--- @param parent string
--- @param child string
--- @return boolean
local function is_ancestor(parent, child)
  if child == parent then
    return true
  end
  if parent == '/' then
    return child:sub(1, 1) == '/'
  end
  return child:sub(1, #parent + 1) == parent .. '/'
end
M.is_ancestor = is_ancestor

--- Ancestor directories, nearest first, stopping after the Git root (if any).
--- @param dir string
--- @return string[] ancestors
--- @return string|nil git_root
local function ancestors_to_git_root(dir)
  local out = {}
  local current = dir
  while current and current ~= '' do
    out[#out + 1] = current
    if stat(vim.fs.joinpath(current, '.git')) then
      return out, current
    end
    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      break
    end
    current = parent
  end
  return out, nil
end

--- @param dir string
--- @param names string[]
--- @return string|nil matched_name
local function first_marker(dir, names)
  for _, name in ipairs(names) do
    if stat(vim.fs.joinpath(dir, name)) then
      return name
    end
  end
  return nil
end

local function read_file(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then
    return nil
  end
  return table.concat(lines, '\n')
end

--- Module directories declared by a Maven POM.
--- @param pom_dir string
--- @return string[] module_dirs absolute paths
local function pom_modules(pom_dir)
  local content = read_file(vim.fs.joinpath(pom_dir, 'pom.xml'))
  if not content then
    return {}
  end
  content = content:gsub('<!%-%-.-%-%->', '')
  local out = {}
  for value in content:gmatch('<module%s*>(.-)</module>') do
    value = vim.trim(value)
    -- A module path using a property cannot be resolved without evaluating
    -- Maven; leave it to the nearest POM instead of guessing.
    if value ~= '' and not value:find('%${') then
      out[#out + 1] = abspath(vim.fs.joinpath(pom_dir, value))
    end
  end
  return out
end

--- Whether `pom_dir` is an aggregator that builds `target_dir`, directly or
--- through one or more intermediate aggregators.
--- @param pom_dir string
--- @param target_dir string
--- @return boolean
local function pom_aggregates(pom_dir, target_dir)
  local visiting = {}
  local function visit(dir)
    if visiting[dir] then
      return false
    end
    visiting[dir] = true
    for _, module_dir in ipairs(pom_modules(dir)) do
      if module_dir == target_dir then
        return true
      end
      if is_ancestor(module_dir, target_dir) and is_file(vim.fs.joinpath(module_dir, 'pom.xml')) then
        if visit(module_dir) then
          return true
        end
      end
    end
    return false
  end
  return visit(pom_dir)
end

--- @param ancestors string[]
--- @param index integer first index to inspect (usually nearest + 1)
--- @return string[] markers
local function markers_at(dir)
  local found = {}
  for _, name in ipairs({
    'settings.gradle',
    'settings.gradle.kts',
    'pom.xml',
    'build.gradle',
    'build.gradle.kts',
    'build.xml',
    'mvnw',
    'gradlew',
  }) do
    if stat(vim.fs.joinpath(dir, name)) then
      found[#found + 1] = name
    end
  end
  return found
end

--- @param source integer|string
--- @return string|nil file_path
local function source_path(source)
  if type(source) == 'number' then
    if not vim.api.nvim_buf_is_valid(source) then
      return nil
    end
    if vim.bo[source].buftype ~= '' then
      return nil
    end
    local name = vim.api.nvim_buf_get_name(source)
    if name == '' then
      return nil
    end
    return name
  end
  return source
end

--- Resolve project root and record the evidence for `:checkhealth`.
--- @param source integer|string Buffer number or file path.
--- @return { root: string|nil, kind: string|nil, markers: string[], git_root: string|nil, nearest_build_dir: string|nil }
function M.resolve(source)
  local path = source_path(source)
  local start_dir
  if path then
    local abs = abspath(path)
    if stat(abs) and stat(abs).type == 'directory' then
      start_dir = abs
    else
      start_dir = vim.fs.dirname(abs)
    end
  else
    start_dir = abspath(vim.uv.cwd() or '.')
  end

  local ancestors, git_root = ancestors_to_git_root(start_dir)
  local nearest_index, nearest_markers
  for index, dir in ipairs(ancestors) do
    local found = markers_at(dir)
    local has_build = false
    for _, marker in ipairs(found) do
      if marker ~= 'mvnw' and marker ~= 'gradlew' then
        has_build = true
        break
      end
    end
    if has_build then
      nearest_index = index
      nearest_markers = found
      break
    end
  end

  if not nearest_index then
    if git_root then
      return {
        root = git_root,
        kind = 'git',
        markers = { '.git' },
        git_root = git_root,
        nearest_build_dir = nil,
      }
    end
    return { root = nil, kind = nil, markers = {}, git_root = nil, nearest_build_dir = nil }
  end

  local nearest_dir = ancestors[nearest_index]
  local function has(marker)
    for _, entry in ipairs(nearest_markers) do
      if entry == marker then
        return true
      end
    end
    return false
  end
  local has_gradle_settings = has('settings.gradle') or has('settings.gradle.kts')
  local has_maven = has('pom.xml')
  local has_gradle_build = has('build.gradle') or has('build.gradle.kts')
  local has_ant = has('build.xml')

  if has_gradle_settings then
    return {
      root = nearest_dir,
      kind = 'gradle',
      markers = nearest_markers,
      git_root = git_root,
      nearest_build_dir = nearest_dir,
    }
  end

  if has_maven then
    local root = nearest_dir
    -- Walk upwards from the module POM and keep the outermost aggregator that
    -- reaches it. Ancestors are ordered nearest first, so a later match wins.
    for index = nearest_index + 1, #ancestors do
      local dir = ancestors[index]
      if stat(vim.fs.joinpath(dir, 'pom.xml')) and pom_aggregates(dir, nearest_dir) then
        root = dir
      end
    end
    return {
      root = root,
      kind = 'maven',
      markers = markers_at(root),
      git_root = git_root,
      nearest_build_dir = nearest_dir,
    }
  end

  if has_gradle_build then
    local root = nearest_dir
    for index = nearest_index + 1, #ancestors do
      local dir = ancestors[index]
      if first_marker(dir, { 'settings.gradle', 'settings.gradle.kts' }) then
        root = dir
        break
      end
    end
    return {
      root = root,
      kind = 'gradle',
      markers = markers_at(root),
      git_root = git_root,
      nearest_build_dir = nearest_dir,
    }
  end

  if has_ant then
    return {
      root = nearest_dir,
      kind = 'ant',
      markers = nearest_markers,
      git_root = git_root,
      nearest_build_dir = nearest_dir,
    }
  end

  return { root = nil, kind = nil, markers = {}, git_root = git_root, nearest_build_dir = nearest_dir }
end

--- Root directory for `bufnr`, suitable for `vim.lsp.config` root_dir.
--- @param bufnr integer
--- @return string|nil
function M.find(bufnr)
  return M.resolve(bufnr).root
end

return M
