#!/usr/bin/env bash
# Initialize netbeans-lsp.nvim inside this container's fresh LazyVim config.
#
# Default mode is SPEC-ONLY, matching the real end-user flow: this script
# writes ~/.config/nvim/lua/plugins/netbeans.lua, and stops. The next
# interactive Neovim launch is where Lazy syncs the plugin dependencies
# and netbeans-lsp.nvim downloads its managed NetBeans/JDK/Maven in the background —
# that in-editor experience is what manual testing is meant to expose.
#
# Opt-in script mode (--install) additionally runs :Lazy sync and
# :NbInstall headlessly from the terminal, so downloads happen before
# the tester ever opens the editor.
#
# Run it by hand inside the container:
#
#   bash /workspace/netbeans-lsp.nvim/tests/docker/install-netbeans-lsp.nvim.sh            # spec only
#   bash /workspace/netbeans-lsp.nvim/tests/docker/install-netbeans-lsp.nvim.sh --install  # script downloads too
#
# Trust approval and the first editing session stay interactive either
# way. Safe to re-run: an existing spec is backed up, and installs
# resume/skip when already done.
set -euo pipefail

profile="${NB_LSP_PROFILE:-full}"
install=0

usage() {
  cat <<'EOF'
Usage: install-netbeans-lsp.nvim.sh [--profile full|core] [--install|--spec-only]

Modes:
  (default)  --spec-only   write the lazy.nvim spec only; nothing is
                           synced or downloaded — Neovim does that on
                           next launch, as it would for a real user
  --install                also run :Lazy sync and :NbInstall from the
                           script (alias: --download)
  --skip-install           deprecated alias for --spec-only

Environment:
  NB_LSP_PROFILE       same as --profile (default: full)
  NB_LSP_SOURCE_DIR    netbeans-lsp.nvim checkout to point the spec at
                       (default: repo root relative to this script;
                       the compose file sets it to /workspace/netbeans-lsp.nvim)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --profile)
      [ $# -ge 2 ] || { echo "error: --profile needs a value" >&2; exit 2; }
      profile="$2"; shift 2 ;;
    --install|--download)
      install=1; shift ;;
    --spec-only|--skip-install)
      install=0; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$profile" in
  full|core) ;;
  *) echo "error: profile must be 'full' or 'core', got '$profile'" >&2; exit 2 ;;
esac

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/../.." && pwd -P)"
netbeans_lsp_source="${NB_LSP_SOURCE_DIR:-$repo_root}"
lazyvim_lua="$netbeans_lsp_source/lazyvim.lua"

config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/nvim"
spec_file="$config_dir/lua/plugins/netbeans.lua"
data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/nvim/netbeans-lsp.nvim"

command -v nvim >/dev/null 2>&1 || { echo "error: nvim not found on PATH" >&2; exit 1; }
[ -f "$lazyvim_lua" ] || { echo "error: no lazyvim.lua spec builder at $lazyvim_lua" >&2; exit 1; }
[ -f "$config_dir/init.lua" ] || {
  echo "error: no Neovim config at $config_dir/init.lua — run this inside the test container" >&2
  exit 1
}
if command -v java >/dev/null 2>&1; then
  echo "note: java is already on PATH; netbeans-lsp.nvim managed installs still apply"
fi

escaped_source="$(printf '%s' "$netbeans_lsp_source" | sed 's/\\/\\\\/g; s/"/\\"/g')"
desired="$(printf 'return dofile("%s/lazyvim.lua")({\n  profile = "%s",\n})\n' "$escaped_source" "$profile")"

mkdir -p "$(dirname "$spec_file")"
if [ -f "$spec_file" ] && [ "$(cat "$spec_file")" = "$desired" ]; then
  echo "spec already present: $spec_file"
else
  if [ -f "$spec_file" ]; then
    backup="$spec_file.bak.$(date +%Y%m%d%H%M%S)"
    cp "$spec_file" "$backup"
    echo "existing spec backed up to $backup"
  fi
  printf '%s\n' "$desired" > "$spec_file"
  echo "wrote spec: $spec_file"
fi

if [ "$install" -eq 0 ]; then
  cat <<'EOF'

Spec-only mode: nothing was synced or downloaded by this script.
Start Neovim and let it do the install in the editor, as a real
user would experience it:

    nvim /workspace/project

Lazy will sync the plugin dependencies, netbeans-lsp.nvim will download its
managed NetBeans/JDK/Maven in the background (watch :NbStatus),
then trust the project when prompted, wait for indexing, and run
:checkhealth netbeans-lsp.nvim.

To have the script download everything up front instead, re-run:

    bash /workspace/netbeans-lsp.nvim/tests/docker/install-netbeans-lsp.nvim.sh --install
EOF
  exit 0
fi

echo "==> Syncing plugins (:Lazy sync)"
nvim --headless "+Lazy! sync" +qa

echo "==> Installing managed NetBeans/JDK/Maven (:NbInstall, resumable)"
nvim --headless "+NbInstall" +qa
echo "==> Managed components:"
find "$data_dir" \( -name nbcode -o -path '*/jdks/*/bin/java' -o -name mvn \) -type f 2>/dev/null | sort || true

cat <<'EOF'

Done. Now run the interactive part:

    nvim /workspace/project

Trust the project when prompted, wait for indexing to complete, then:
    :checkhealth netbeans-lsp.nvim
    :NbStatus
EOF
