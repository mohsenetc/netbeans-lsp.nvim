#!/usr/bin/env bash
# Real headless NetBeans end-to-end integration checks using public fixtures.
#
# Required environment:
#   NB_LSP_LAUNCHER  path to a real Apache NetBeans bundle bin/nbcode
#   NB_LSP_JDK_HOME  path to a JDK 21+ used by the language server
# Optional environment:
#   NB_LSP_GRADLE_BIN       Gradle 8.8 launcher matching the fixture (otherwise cached dist or gradle on PATH)
#   NB_LSP_GRADLE_JDK_HOME  JDK used for the Gradle fixture (defaults to NB_LSP_JDK_HOME)
#   NB_LSP_SKIP_LOMBOK=1    skip the Lombok fixture check
#   NB_LSP_SKIP_ARCHIVE=1   skip the archive/source navigation check
#   NB_LSP_SKIP_DEBUG=1     skip the socket-transport debug check
#   NB_LSP_SKIP_JUNIT=1     skip the JUnit single-test debug check
#   NB_LSP_SKIP_REFACTOR=1  skip the multi-step refactoring check
#
# All fixtures are copied into a disposable temp directory; nothing is written
# into the repository. Network access may be needed for the first Lombok Maven
# dependency resolution unless it is already in the isolated Maven cache.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd -P)"
REAL_HOME="${HOME:-}"

if [ -z "${NB_LSP_LAUNCHER:-}" ] || [ -z "${NB_LSP_JDK_HOME:-}" ]; then
  echo "SKIP real NetBeans integration: set NB_LSP_LAUNCHER and NB_LSP_JDK_HOME" >&2
  exit 0
fi
if [ ! -x "$NB_LSP_LAUNCHER" ]; then
  echo "FAIL real NetBeans integration: launcher is not executable: $NB_LSP_LAUNCHER" >&2
  exit 1
fi
if [ ! -d "$NB_LSP_JDK_HOME" ]; then
  echo "FAIL real NetBeans integration: server JDK home not found: $NB_LSP_JDK_HOME" >&2
  exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/netbeans-lsp.nvim-real.XXXXXX")"
cleanup() {
  if [ -n "${TMP:-}" ]; then
    ps ax -o pid=,command= 2>/dev/null | grep -F "$TMP" | grep -E 'nbcode|org\.netbeans|platform/lib/nbexec' | grep -v grep | awk '{print $1}' | xargs -r kill 2>/dev/null || true
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

mkdir -p "$TMP/cwd"
EXPECTED_GRADLE_VERSION=""
EXPECTED_GRADLE_JAVA_MAJOR=""

copy_fixture() {
  local name="$1"
  local dest="$TMP/$name"
  cp -R "$REPO/tests/fixtures/$name/." "$dest"
  printf '%s\n' "$dest"
}

run_scenario() {
  local label="$1"
  local scenario="$2"
  local project="$3"
  local state_dir="$4"
  local java_rel="${5:-src/main/java/demo/App.java}"

  mkdir -p "$state_dir/home" "$state_dir/config" "$state_dir/data" "$state_dir/cache" \
    "$state_dir/state" "$state_dir/gradle-home"
  echo "=== real integration: $label ==="
  if ! (
    cd "$TMP/cwd"
    env -i \
      HOME="$state_dir/home" \
      PATH="$PATH" \
      TMPDIR="${TMPDIR:-/tmp}" \
      LANG="${LANG:-en_US.UTF-8}" \
      XDG_CONFIG_HOME="$state_dir/config" \
      XDG_DATA_HOME="$state_dir/data" \
      XDG_CACHE_HOME="$state_dir/cache" \
      XDG_STATE_HOME="$state_dir/state" \
      NVIM_LOG_FILE="$state_dir/nvim.log" \
      GRADLE_USER_HOME="$state_dir/gradle-home" \
      JAVA_HOME="${NB_LSP_GRADLE_JDK_HOME:-$NB_LSP_JDK_HOME}" \
      NB_LSP_LAUNCHER="$NB_LSP_LAUNCHER" \
      NB_LSP_JDK_HOME="$NB_LSP_JDK_HOME" \
      NB_LSP_GRADLE_JDK_HOME="${NB_LSP_GRADLE_JDK_HOME:-}" \
      NB_LSP_REPO="$REPO" \
      NB_REAL_SCENARIO="$scenario" \
      NB_REAL_PROJECT="$project" \
      NB_REAL_JAVA_REL="$java_rel" \
      NB_REAL_UNRELATED_REPO="${NB_REAL_UNRELATED_REPO:-}" \
      NB_REAL_DAP_DIR="${NB_REAL_DAP_DIR:-}" \
      NB_REAL_EXPECTED_GRADLE_VERSION="${EXPECTED_GRADLE_VERSION}" \
      NB_REAL_EXPECTED_GRADLE_JAVA_MAJOR="${EXPECTED_GRADLE_JAVA_MAJOR}" \
      NB_REAL_GRADLE_MARKER="$state_dir/gradle-runtime.txt" \
      nvim --headless -u NONE -l "$REPO/tests/real_scenario.lua" >"$TMP/$label.log" 2>&1
  ); then
    cat "$TMP/$label.log" >&2
    echo "FAIL real integration: $label" >&2
    exit 1
  fi
  cat "$TMP/$label.log"
  grep -q "REAL $scenario PASS" "$TMP/$label.log"
}

# Maven fixture ---------------------------------------------------------------
MAVEN_PROJECT="$(copy_fixture maven-app)"
run_scenario maven maven "$MAVEN_PROJECT" "$TMP/state/maven"

# Gradle fixture --------------------------------------------------------------
GRADLE_PROJECT="$(copy_fixture gradle-app)"
GRADLE_WRAPPER_PROPS="$GRADLE_PROJECT/gradle/wrapper/gradle-wrapper.properties"
EXPECTED_GRADLE_VERSION="$(sed -n 's#.*gradle-\([0-9][0-9.]*\)-.*#\1#p' "$GRADLE_WRAPPER_PROPS" | head -1)"
if [ -z "$EXPECTED_GRADLE_VERSION" ]; then
  echo "FAIL real integration: could not read Gradle version from fixture wrapper properties" >&2
  exit 1
fi
CACHED_GRADLE_DIST_DIR=""
if [ -n "$REAL_HOME" ]; then
  CACHED_GRADLE_DIST_PATH="$(find "$REAL_HOME/.gradle/wrapper/dists" -type d -path "*/gradle-${EXPECTED_GRADLE_VERSION}-bin/*/gradle-${EXPECTED_GRADLE_VERSION}" 2>/dev/null | sort | head -1 || true)"
  if [ -n "$CACHED_GRADLE_DIST_PATH" ]; then
    CACHED_GRADLE_DIST_DIR="$(dirname "$CACHED_GRADLE_DIST_PATH")"
  fi
fi
GRADLE_BIN="${NB_LSP_GRADLE_BIN:-}"
if [ -z "$GRADLE_BIN" ] && [ -n "$CACHED_GRADLE_DIST_DIR" ]; then
  GRADLE_BIN="$CACHED_GRADLE_DIST_DIR/gradle-${EXPECTED_GRADLE_VERSION}/bin/gradle"
fi
if [ -z "$GRADLE_BIN" ]; then
  GRADLE_BIN="$(command -v gradle 2>/dev/null || true)"
fi
if [ -n "$GRADLE_BIN" ] && [ -x "$GRADLE_BIN" ]; then
  GRADLE_JAVA="${NB_LSP_GRADLE_JDK_HOME:-$NB_LSP_JDK_HOME}"
  mkdir -p "$TMP/gradle-probe-home" "$TMP/gradle-probe-user-home"
  ACTUAL_GRADLE_VERSION="$(env -i HOME="$TMP/gradle-probe-home" PATH="$PATH" JAVA_HOME="$GRADLE_JAVA" GRADLE_USER_HOME="$TMP/gradle-probe-user-home" "$GRADLE_BIN" --version 2>/dev/null | sed -n 's/^Gradle \([0-9][0-9.]*\)$/\1/p' | head -1 || true)"
  if [ "$ACTUAL_GRADLE_VERSION" != "$EXPECTED_GRADLE_VERSION" ]; then
    echo "FAIL real integration: selected Gradle launcher is '${ACTUAL_GRADLE_VERSION:-unknown}', fixture requires $EXPECTED_GRADLE_VERSION (set NB_LSP_GRADLE_BIN)" >&2
    exit 1
  fi
  EXPECTED_GRADLE_JAVA_MAJOR=""
  if [ -n "${NB_LSP_GRADLE_JDK_HOME:-}" ]; then
    GRADLE_JAVA_VERSION="$(sed -n 's/^JAVA_VERSION="\([^"]*\)".*/\1/p' "$NB_LSP_GRADLE_JDK_HOME/release" 2>/dev/null | head -1 || true)"
    EXPECTED_GRADLE_JAVA_MAJOR="$(printf '%s' "$GRADLE_JAVA_VERSION" | awk -F. '{ if ($1 == "1") print $2; else print $1 }')"
    if [ -z "$EXPECTED_GRADLE_JAVA_MAJOR" ]; then
      echo "FAIL real integration: could not determine Gradle JDK version from $NB_LSP_GRADLE_JDK_HOME/release" >&2
      exit 1
    fi
  fi
  cat > "$GRADLE_PROJECT/gradlew" <<EOF
#!/bin/sh
set -e
if [ -d "$GRADLE_JAVA" ]; then
  export JAVA_HOME="$GRADLE_JAVA"
  export PATH="\$JAVA_HOME/bin:\$PATH"
fi
DIR=\$(CDPATH= cd -- "\$(dirname -- "\$0")" && pwd)
cd "\$DIR"
exec "$GRADLE_BIN" "\$@"
EOF
  chmod +x "$GRADLE_PROJECT/gradlew"
  GRADLE_STATE="$TMP/state/gradle"
  if [ -n "$CACHED_GRADLE_DIST_DIR" ]; then
    GRADLE_DIST_PARENT="$(basename "$(dirname "$CACHED_GRADLE_DIST_DIR")")"
    mkdir -p "$GRADLE_STATE/gradle-home/wrapper/dists/$GRADLE_DIST_PARENT"
    cp -R "$CACHED_GRADLE_DIST_DIR" "$GRADLE_STATE/gradle-home/wrapper/dists/$GRADLE_DIST_PARENT/"
  fi
  run_scenario gradle gradle "$GRADLE_PROJECT" "$GRADLE_STATE"
  EXPECTED_GRADLE_VERSION=""
  EXPECTED_GRADLE_JAVA_MAJOR=""
else
  echo "SKIP gradle real scenario: no Gradle $EXPECTED_GRADLE_VERSION launcher found (set NB_LSP_GRADLE_BIN)" >&2
fi

# Nested Maven inside Git checkout + unrelated Git repository -----------------
NESTED_REPO="$TMP/nested-workspace/repo"
mkdir -p "$NESTED_REPO/.git" "$TMP/unrelated/.git"
cp -R "$REPO/tests/fixtures/maven-app/." "$NESTED_REPO/app"
printf 'not a Java project\n' > "$TMP/unrelated/README.md"
NB_REAL_UNRELATED_REPO="$TMP/unrelated" \
  run_scenario nested nested "$NESTED_REPO/app" "$TMP/state/nested"

# Warm persistent cache reopen -------------------------------------------------
WARM_PROJECT="$(copy_fixture maven-app)"
run_scenario warm-cold warm1 "$WARM_PROJECT" "$TMP/state/warm"
run_scenario warm-warm warm2 "$WARM_PROJECT" "$TMP/state/warm"

# Run/debug via socket transport + embedded NetBeans DAP adapter --------
# Real nvim-dap is cloned once into the temp dir and put on rtp by the
# scenario (NB_REAL_DAP_DIR); set it externally to reuse a local checkout.
ensure_dap_dir() {
  if [ -n "${NB_REAL_DAP_DIR:-}" ] && [ -f "$NB_REAL_DAP_DIR/lua/dap.lua" ]; then
    return 0
  fi
  NB_REAL_DAP_DIR="$TMP/nvim-dap"
  if [ ! -f "$NB_REAL_DAP_DIR/lua/dap.lua" ]; then
    git clone -q --depth 1 https://github.com/mfussenegger/nvim-dap "$NB_REAL_DAP_DIR"
  fi
}
if [ "${NB_LSP_SKIP_DEBUG:-0}" = "1" ]; then
  echo "SKIP debug real scenario (NB_LSP_SKIP_DEBUG=1)" >&2
else
  ensure_dap_dir
  DEBUG_PROJECT="$(copy_fixture maven-app)"
  mkdir -p "$TMP/state/debug/home" "$TMP/state/debug/config" "$TMP/state/debug/data" "$TMP/state/debug/cache" "$TMP/state/debug/state" "$TMP/state/debug/gradle-home"
  if ! (cd "$DEBUG_PROJECT" && JAVA_HOME="${NB_LSP_GRADLE_JDK_HOME:-$NB_LSP_JDK_HOME}" mvn -q -DskipTests compile); then
    echo "FAIL real integration: could not precompile debug fixture with Maven" >&2
    exit 1
  fi
  run_scenario debug debug "$DEBUG_PROJECT" "$TMP/state/debug"
fi

# JUnit single-test run via ConsoleLauncher + real nvim-dap ---------------
if [ "${NB_LSP_SKIP_JUNIT:-0}" = "1" ]; then
  echo "SKIP junit real scenario (NB_LSP_SKIP_JUNIT=1)" >&2
else
  ensure_dap_dir
  JUNIT_PROJECT="$(copy_fixture junit-app)"
  mkdir -p "$TMP/state/junit/home" "$TMP/state/junit/config" "$TMP/state/junit/data" "$TMP/state/junit/cache" "$TMP/state/junit/state" "$TMP/state/junit/gradle-home"
  if ! (cd "$JUNIT_PROJECT" && JAVA_HOME="${NB_LSP_GRADLE_JDK_HOME:-$NB_LSP_JDK_HOME}" mvn -q -DskipTests test-compile); then
    echo "FAIL real integration: could not precompile junit fixture with Maven" >&2
    exit 1
  fi
  NB_REAL_JAVA_REL="src/test/java/demo/AppTest.java" \
    run_scenario junit junit "$JUNIT_PROJECT" "$TMP/state/junit" "src/test/java/demo/AppTest.java"
fi

# Interactive refactoring (Extract Superclass multi-step prompts) -------
if [ "${NB_LSP_SKIP_REFACTOR:-0}" = "1" ]; then
  echo "SKIP refactor real scenario (NB_LSP_SKIP_REFACTOR=1)" >&2
else
  REFACTOR_PROJECT="$(copy_fixture maven-app)"
  run_scenario refactor refactor "$REFACTOR_PROJECT" "$TMP/state/refactor"
fi

# Archive/source navigation (JDK src.zip + dependency sources jar).
# The project copy lives under a path with a space to exercise URI decoding.
if [ "${NB_LSP_SKIP_ARCHIVE:-0}" = "1" ]; then
  echo "SKIP archive real scenario (NB_LSP_SKIP_ARCHIVE=1)" >&2
else
  ARCHIVE_PROJECT="$TMP/archive-app with space"
  mkdir -p "$ARCHIVE_PROJECT"
  cp -R "$REPO/tests/fixtures/archive-app/." "$ARCHIVE_PROJECT/"
  run_scenario archive archive "$ARCHIVE_PROJECT" "$TMP/state/archive"
fi

# Lombok generated members ----------------------------------------------------
if [ "${NB_LSP_SKIP_LOMBOK:-0}" = "1" ]; then
  echo "SKIP lombok real scenario (NB_LSP_SKIP_LOMBOK=1)" >&2
else
  LOMBOK_PROJECT="$(copy_fixture lombok-app)"
  run_scenario lombok lombok "$LOMBOK_PROJECT" "$TMP/state/lombok"
fi

sleep 1
if ! PROCESS_TABLE="$(ps ax -o pid=,command= 2>/dev/null)"; then
  echo "FAIL real integration: process inspection unavailable (ps failed)" >&2
  exit 1
fi
if [ -z "$PROCESS_TABLE" ]; then
  echo "FAIL real integration: process inspection returned no process rows" >&2
  exit 1
fi
LEFTOVER="$(printf '%s\n' "$PROCESS_TABLE" | grep -F "$TMP" | grep -E 'nbcode|org\.netbeans|platform/lib/nbexec' | grep -v grep || true)"
if [ -n "$LEFTOVER" ]; then
  echo "FAIL real integration: leftover NetBeans processes:" >&2
  echo "$LEFTOVER" >&2
  exit 1
fi
echo "REAL INTEGRATION PASS"
