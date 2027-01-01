#!/usr/bin/env bash
# First-install smoke checks in isolated Neovim state:
#   1. actual lazy.nvim loading the repository-level lazyvim.lua spec in a clean config
#   2. plain Neovim loading the plugin from a package/start directory
#
# lazy.nvim (and its GitHub dependencies) are required; set NB_LSP_LAZY_NVIM to
# an existing lazy.nvim checkout to avoid cloning it. Dependencies are cloned
# into the temporary data directory only and removed on exit.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd -P)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/netbeans-lsp.nvim-pkg.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

LAZY="${NB_LSP_LAZY_NVIM:-$HOME/.local/share/nvim/lazy/lazy.nvim}"
if [ ! -d "$LAZY/lua/lazy" ]; then
  git clone --depth 1 https://github.com/folke/lazy.nvim.git "$TMP/lazy.nvim" >/dev/null 2>&1
  LAZY="$TMP/lazy.nvim"
fi

# 1. Actual lazy.nvim in a clean config -------------------------------------

LAZY_TMP="$TMP/lazy"
mkdir -p "$LAZY_TMP/config/nvim" "$LAZY_TMP/data/nvim" "$LAZY_TMP/state/nvim" "$LAZY_TMP/cache/nvim"
cat > "$LAZY_TMP/config/nvim/init.lua" <<'LUA'
vim.opt.rtp:prepend(vim.env.LAZY_NVIM)
local spec = dofile(vim.env.NB_LSP_REPO .. '/lazyvim.lua')({
  profile = 'full',
  launcher = '/bin/sh',
  auto_install = false,
})
require('lazy').setup({
  spec = spec,
  checker = { enabled = false },
  rocks = { enabled = false },
})
vim.defer_fn(function()
  local ok, plugin = pcall(require, 'netbeans_lsp')
  local lazy_cfg = require('lazy.core.config')
  local deps = {}
  for _, name in ipairs({ 'maven.nvim', 'nui.nvim', 'overseer.nvim', 'nvim-dap', 'netbeans-lsp.nvim' }) do
    local p = lazy_cfg.plugins[name]
    deps[#deps + 1] = name .. ':' .. tostring(p ~= nil and p._.loaded ~= nil)
  end
  table.sort(deps)
  local result = {
    loaded = ok,
    error = ok and vim.NIL or tostring(plugin),
    launcher = ok and plugin.config and plugin.config.launcher or nil,
    profile = ok and plugin.config and plugin.config.profile or nil,
    lsp_config = vim.lsp.config['netbeans'] ~= nil,
    entrypoint = vim.fn.filereadable(spec[1].dir .. '/lua/netbeans_lsp/init.lua') == 1,
    maven_keymap = (function()
      local m = vim.fn.maparg((vim.g.mapleader or '\\') .. 'me', 'n', false, true)
      return type(m) == 'table' and m.desc or nil
    end)(),
    maven_projects_keymap = (function()
      local m = vim.fn.maparg((vim.g.mapleader or '\\') .. 'mm', 'n', false, true)
      return type(m) == 'table' and m.desc or nil
    end)(),
    gradle_build_keymap = (function()
      local m = vim.fn.maparg((vim.g.mapleader or '\\') .. 'Gb', 'n', false, true)
      return type(m) == 'table' and m.desc or nil
    end)(),
    gradle_picker_keymap = (function()
      local m = vim.fn.maparg((vim.g.mapleader or '\\') .. 'Gg', 'n', false, true)
      return type(m) == 'table' and m.desc or nil
    end)(),
    dap_adapter = (function()
      local ok_dap, dap = pcall(require, 'dap')
      return ok_dap and type(dap.adapters) == 'table' and dap.adapters['java+'] ~= nil or false
    end)(),
    deps = deps,
  }
  vim.fn.writefile({ vim.json.encode(result) }, vim.env.RESULT_PATH)
  vim.cmd('qa!')
end, 15000)
LUA

LAZY_RESULT="$LAZY_TMP/result.json"
(
  cd "$LAZY_TMP"
  XDG_CONFIG_HOME="$LAZY_TMP/config" \
  XDG_DATA_HOME="$LAZY_TMP/data" \
  XDG_STATE_HOME="$LAZY_TMP/state" \
  XDG_CACHE_HOME="$LAZY_TMP/cache" \
  LAZY_NVIM="$LAZY" NB_LSP_REPO="$REPO" RESULT_PATH="$LAZY_RESULT" \
  nvim --headless -u "$LAZY_TMP/config/nvim/init.lua" >"$LAZY_TMP/nvim.log" 2>&1
) || true
# lazy.nvim reports plugin config failures only in its UI/messages, which
# headless runs suppress above; reject them explicitly (e.g. an opts={}
# on a plugin without setup(), like nvim-dap, must fail this smoke).
if grep -q "Failed to run" "$LAZY_TMP/nvim.log" 2>/dev/null; then
  echo "FAIL lazy.nvim smoke: plugin config error:" >&2
  grep -A3 "Failed to run" "$LAZY_TMP/nvim.log" >&2
  exit 1
fi
if [ ! -f "$LAZY_RESULT" ]; then
  echo "FAIL lazy.nvim smoke: no result written" >&2
  exit 1
fi
RESULT="$(cat "$LAZY_RESULT")"
for expected in '"loaded":true' '"profile":"full"' '"lsp_config":true' '"entrypoint":true' \
  '"maven_keymap":"NetBeans LSP: Execute Maven command"' \
  '"maven_projects_keymap":"NetBeans LSP: Maven projects and goals"' \
  '"gradle_build_keymap":"NetBeans LSP: Gradle build"' \
  '"gradle_picker_keymap":"NetBeans LSP: Gradle task picker"' '"dap_adapter":true' \
  'maven.nvim:true' 'nui.nvim:true' 'overseer.nvim:true' 'nvim-dap:true' 'netbeans-lsp.nvim:true'; do
  case "$RESULT" in
    *"$expected"*) ;;
    *)
      echo "FAIL lazy.nvim smoke: missing $expected in $RESULT" >&2
      exit 1
      ;;
  esac
done
echo "lazy.nvim smoke PASS"

# 1b. Real maven.nvim console unload cancellation regression -----------------
UNLOAD_TMP="$TMP/console-unload"
mkdir -p "$UNLOAD_TMP/config/nvim" "$UNLOAD_TMP/data/nvim" "$UNLOAD_TMP/state/nvim" "$UNLOAD_TMP/cache/nvim"
if ! (
  cd "$UNLOAD_TMP"
  XDG_CONFIG_HOME="$UNLOAD_TMP/config" \
  XDG_DATA_HOME="$UNLOAD_TMP/data" \
  XDG_STATE_HOME="$UNLOAD_TMP/state" \
  XDG_CACHE_HOME="$UNLOAD_TMP/cache" \
  NB_LSP_REPO="$REPO" \
  NB_LSP_MAVEN_NVIM="$LAZY_TMP/data/nvim/lazy/maven.nvim" \
  NB_LSP_NUI_NVIM="$LAZY_TMP/data/nvim/lazy/nui.nvim" \
  nvim --headless -u NONE -l "$REPO/tests/maven_console_unload.lua" >"$UNLOAD_TMP/out.log" 2>&1
); then
  cat "$UNLOAD_TMP/out.log" >&2
  echo "FAIL maven.nvim console unload smoke" >&2
  exit 1
fi
cat "$UNLOAD_TMP/out.log"
echo "maven console unload smoke PASS"

# 1c. Real Overseer Gradle integration smoke ---------------------------------
GRADLE_OVERSEER_TMP="$TMP/gradle-overseer"
mkdir -p "$GRADLE_OVERSEER_TMP/config/nvim" "$GRADLE_OVERSEER_TMP/data/nvim" "$GRADLE_OVERSEER_TMP/state/nvim" "$GRADLE_OVERSEER_TMP/cache/nvim"
if ! (
  cd "$GRADLE_OVERSEER_TMP"
  XDG_CONFIG_HOME="$GRADLE_OVERSEER_TMP/config" \
  XDG_DATA_HOME="$GRADLE_OVERSEER_TMP/data" \
  XDG_STATE_HOME="$GRADLE_OVERSEER_TMP/state" \
  XDG_CACHE_HOME="$GRADLE_OVERSEER_TMP/cache" \
  NB_LSP_REPO="$REPO" \
  NB_LSP_OVERSEER_NVIM="$LAZY_TMP/data/nvim/lazy/overseer.nvim" \
  nvim --headless -u NONE -l "$REPO/tests/gradle_overseer.lua" >"$GRADLE_OVERSEER_TMP/out.log" 2>&1
); then
  cat "$GRADLE_OVERSEER_TMP/out.log" >&2
  echo "FAIL real Overseer Gradle smoke" >&2
  exit 1
fi
cat "$GRADLE_OVERSEER_TMP/out.log"
echo "gradle overseer smoke PASS"

# 2. Plain Neovim package/start installation ---------------------------------

PLAIN_TMP="$TMP/plain"
mkdir -p "$PLAIN_TMP/config/nvim" "$PLAIN_TMP/data/nvim/site/pack/core/start" \
  "$PLAIN_TMP/state/nvim" "$PLAIN_TMP/cache/nvim"
ln -s "$REPO" "$PLAIN_TMP/data/nvim/site/pack/core/start/netbeans-lsp.nvim"
cat > "$PLAIN_TMP/config/nvim/init.lua" <<'LUA'
require('netbeans_lsp').setup({
  profile = 'core',
  launcher = '/bin/sh',
  auto_install = false,
})
local plugin = require('netbeans_lsp')
local entrypoints = vim.api.nvim_get_runtime_file('lua/netbeans_lsp/init.lua', true)
local rtp = #entrypoints > 0 and entrypoints[1]:find('site/pack/core/start/netbeans%-lsp%.nvim') ~= nil
local result = {
  rtp = rtp,
  loaded = plugin.config ~= nil and plugin.config.setup_error == nil,
  profile = plugin.config and plugin.config.profile or nil,
  lsp_config = vim.lsp.config['netbeans'] ~= nil,
  maven = plugin.config and plugin.config.features and plugin.config.features.maven,
}
vim.fn.writefile({ vim.json.encode(result) }, vim.env.RESULT_PATH)
vim.cmd('qa!')
LUA
PLAIN_RESULT="$PLAIN_TMP/result.json"
(
  cd "$PLAIN_TMP"
  XDG_CONFIG_HOME="$PLAIN_TMP/config" \
  XDG_DATA_HOME="$PLAIN_TMP/data" \
  XDG_STATE_HOME="$PLAIN_TMP/state" \
  XDG_CACHE_HOME="$PLAIN_TMP/cache" \
  NB_LSP_REPO="$REPO" RESULT_PATH="$PLAIN_RESULT" \
  nvim --headless -u "$PLAIN_TMP/config/nvim/init.lua" >/dev/null 2>&1
) || true
if [ ! -f "$PLAIN_RESULT" ]; then
  echo "FAIL plain package smoke: no result written" >&2
  exit 1
fi
PLAIN="$(cat "$PLAIN_RESULT")"
for expected in '"rtp":true' '"loaded":true' '"profile":"core"' '"lsp_config":true' '"maven":false'; do
  case "$PLAIN" in
    *"$expected"*) ;;
    *)
      echo "FAIL plain package smoke: missing $expected in $PLAIN" >&2
      exit 1
      ;;
  esac
done
echo "plain package smoke PASS"

# 3. First-install spec profile selection from a clean runtimepath ------------

SPEC_TMP="$TMP/spec"
mkdir -p "$SPEC_TMP/config/nvim" "$SPEC_TMP/data/nvim" "$SPEC_TMP/state/nvim" "$SPEC_TMP/cache/nvim"
SPEC_RESULT="$SPEC_TMP/result.json"
(
  cd "$SPEC_TMP"
  XDG_CONFIG_HOME="$SPEC_TMP/config" \
  XDG_DATA_HOME="$SPEC_TMP/data" \
  XDG_STATE_HOME="$SPEC_TMP/state" \
  XDG_CACHE_HOME="$SPEC_TMP/cache" \
  NB_LSP_REPO="$REPO" RESULT_PATH="$SPEC_RESULT" \
  nvim --headless -u NONE -c "lua
    local build = dofile(vim.env.NB_LSP_REPO .. '/lazyvim.lua')
    local full = build({ profile = 'full' })
    local core = build({ profile = 'core' })
    local no_gradle = build({ profile = 'full', gradle = { enabled = false } })
    local clean = #vim.api.nvim_get_runtime_file('lua/netbeans_lsp/init.lua', true) == 0
    local function has_dep(spec, name)
      for _, dep in ipairs(spec[1].dependencies or {}) do
        if dep[1] == name then
          return true
        end
      end
      return false
    end
    local result = {
      clean_rtp = clean,
      full_deps = #full[1].dependencies,
      core_deps = #core[1].dependencies,
      core_profile = core[1].opts.profile,
      no_gradle_deps = #no_gradle[1].dependencies,
      dap_dep = has_dep(full, 'mfussenegger/nvim-dap'),
      core_dap_dep = has_dep(core, 'mfussenegger/nvim-dap'),
      entrypoint = vim.fn.filereadable(core[1].dir .. '/lua/netbeans_lsp/init.lua') == 1,
    }
    vim.fn.writefile({ vim.json.encode(result) }, vim.env.RESULT_PATH)
    vim.cmd('qa!')
  " >/dev/null 2>&1
) || true
if [ ! -f "$SPEC_RESULT" ]; then
  echo "FAIL clean spec smoke: no result written" >&2
  exit 1
fi
SPEC="$(cat "$SPEC_RESULT")"
for expected in '"clean_rtp":true' '"full_deps":3' '"core_deps":0' '"core_profile":"core"' '"no_gradle_deps":2' '"dap_dep":true' '"core_dap_dep":false' '"entrypoint":true'; do
  case "$SPEC" in
    *"$expected"*) ;;
    *)
      echo "FAIL clean spec smoke: missing $expected in $SPEC" >&2
      exit 1
      ;;
  esac
done
echo "clean runtimepath spec smoke PASS"
