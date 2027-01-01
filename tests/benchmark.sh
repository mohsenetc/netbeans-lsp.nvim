#!/usr/bin/env bash
# Milestone 2.5 performance benchmark runner.
#
# Measures, per available server, on a disposable copy of a fixture:
#   startup_ms, indexed_ms (NetBeans only), productive_ms,
#   completion_ms / definition_ms samples, diagnostics appear/clear latency,
#   plus ide_files (count in the checkout) and cache_kib (state cache size).
#
# Servers are available only when explicitly configured:
#   netbeans : NB_LSP_LAUNCHER + NB_LSP_JDK_HOME
#   jdtls    : NB_BENCH_JDTLS_CMD   (plain command string, no shell quoting;
#              must contain {data}, replaced per cold run / warm cohort)
#   intellij : NB_BENCH_INTELLIJ_CMD (plain command string; must contain {data})
# Unconfigured servers are reported as UNAVAILABLE, never skipped silently
# and never given invented numbers.
#
# Options (environment):
#   NB_BENCH_REPEATS       repeats per server/mode (default 5)
#   NB_BENCH_MODE          cold | warm | both (default both)
#   NB_BENCH_FIXTURE       fixture name under tests/fixtures (default maven-app)
#   NB_BENCH_OUT           output directory for raw.tsv/env.txt/summary.md
#                          (default: a fresh dir under TMPDIR, printed)
#   NB_BENCH_KEEP=1        keep per-run project copies for inspection
#
# Cold runs use a fresh state dir and project copy per repeat. Warm runs
# reuse one state dir + project copy per server, preceded by an unrecorded
# pre-warm run so repeat 1 is already indexed. Server order rotates across
# repeats. First-time dependency downloads inside the isolated state are
# part of cold import; keep the OS-level Maven/Gradle caches populated if
# you want them excluded (see doc/BENCHMARKS.md).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd -P)"

# Substitute every {data} placeholder in a generic-server command template
# with the per-run (cold) or per-cohort (warm) data directory. Sharing one
# fixed external data dir across runs would mix cold and warm indexes, so
# a configured generic command without {data} is rejected before any run.
template_cmd() {
  local cmd="$1" data="$2"
  cmd="${cmd//\{data\}/$data}"
  printf '%s' "$cmd"
}

# Validate one scenario run log (before any of its rows are appended):
# required metrics present with expected counts, finite nonnegative
# numbers. $1 log, $2 server, $3 editing_repeats. Returns 1 with a
# reason on stderr when the run is partial or malformed.
validate_bench_log() {
  # Counts use the exact record shape that run_once appends, so validated
  # counts and appended rows cannot diverge.
  local log="$1" server="$2" editing="$3"
  local metric got line value digits
  for metric in startup_ms productive_ms diagnostics_appear_ms diagnostics_clear_ms; do
    got="$(grep -o "BENCH server=[^ ]* metric=${metric} ms=[^ ]*" "$log" | wc -l | tr -d ' ')"
    [ "$got" = "1" ] || { echo "FAIL bench validation: server=$server metric=$metric count=$got want=1" >&2; return 1; }
  done
  for metric in completion_ms definition_ms; do
    got="$(grep -o "BENCH server=[^ ]* metric=${metric} ms=[^ ]*" "$log" | wc -l | tr -d ' ')"
    [ "$got" = "$editing" ] || { echo "FAIL bench validation: server=$server metric=$metric count=$got want=$editing" >&2; return 1; }
  done
  if [ "$server" = "netbeans" ]; then
    got="$(grep -o 'BENCH server=[^ ]* metric=indexed_ms ms=[^ ]*' "$log" | wc -l | tr -d ' ')"
    [ "$got" = "1" ] || { echo "FAIL bench validation: server=$server metric=indexed_ms count=$got want=1" >&2; return 1; }
    got="$(grep -o 'BENCH server=[^ ]* metric=cache_hit value=[^ ]*' "$log" | wc -l | tr -d ' ')"
    [ "$got" = "1" ] || { echo "FAIL bench validation: server=$server metric=cache_hit count=$got want=1" >&2; return 1; }
    value="$(grep -o 'BENCH server=[^ ]* metric=cache_hit value=[^ ]*' "$log" | head -1 | sed 's/.*value=//')"
    case "$value" in 0|1) ;; *) echo "FAIL bench validation: server=$server cache_hit value='${value}' want 0|1" >&2; return 1 ;; esac
  fi
  while IFS= read -r line; do
    value="${line#ms=}"
    case "$value" in
      ''|*[!0-9.]*|*.*.*) echo "FAIL bench validation: server=$server metric value '${value}' is not a finite nonnegative number" >&2; return 1 ;;
    esac
    # At least one digit (a lone '.' passes the character checks above),
    # and no overflow: at most 15 significant digits (~31 years of ms).
    # Valid zero spellings (0, 0.0, 0.000) are accepted: they have a digit
    # and strip to zero significant digits, which is in range.
    case "$value" in
      *[0-9]*) ;;
      *) echo "FAIL bench validation: server=$server metric value '${value}' has no digit" >&2; return 1 ;;
    esac
    digits="$(printf '%s' "$value" | tr -d '.' | sed 's/^0*//')"
    if [ "${#digits}" -gt 15 ]; then
      echo "FAIL bench validation: server=$server metric value '${value}' is not a finite nonnegative number with a digit in range" >&2
      return 1
    fi
  done <<EOF
$(grep -oE 'BENCH server=[^ ]* metric=[^ ]* ms=[^ ]*' "$log" | sed 's/.* \(ms=[^ ]*\)/\1/')
EOF
  return 0
}

# Template self-test: cold paths differ per repeat, warm path is stable.
if [ "${NB_BENCH_SELFTEST:-}" = "1" ]; then
  c1="$(template_cmd 'jdtls -data {data} -x {data}' '/tmp/bench-data-cold-1')"
  c2="$(template_cmd 'jdtls -data {data} -x {data}' '/tmp/bench-data-cold-2')"
  w1="$(template_cmd 'jdtls -data {data}' '/tmp/bench-data-warm')"
  w2="$(template_cmd 'jdtls -data {data}' '/tmp/bench-data-warm')"
  [ "$c1" != "$c2" ] || { echo "FAIL bench template selftest: cold paths collide" >&2; exit 1; }
  [ "$w1" = "$w2" ] || { echo "FAIL bench template selftest: warm path unstable" >&2; exit 1; }
  case "$c1$w1" in *'{data}'*) echo "FAIL bench template selftest: placeholder remains" >&2; exit 1 ;; esac
  echo "BENCH_TEMPLATE_SELFTEST PASS"

  # Validation regression: a complete log passes; a partial second repeat
  # (only startup_ms), a wrong editing count, and a negative value fail.
  selftest_dir="$(mktemp -d "${TMPDIR:-/tmp}/netbeans-lsp.nvim-bench-selftest.XXXXXX")"
  trap 'rm -rf "$selftest_dir"' EXIT
  good="$selftest_dir/good.log"
  {
    echo 'BENCH server=netbeans metric=startup_ms ms=100.5'
    echo 'BENCH server=netbeans metric=cache_hit value=0'
    echo 'BENCH server=netbeans metric=productive_ms ms=900.25'
    echo 'BENCH server=netbeans metric=indexed_ms ms=800'
    echo 'BENCH server=netbeans metric=definition_ms ms=3'
    echo 'BENCH server=netbeans metric=completion_ms ms=30'
    echo 'BENCH server=netbeans metric=definition_ms ms=4'
    echo 'BENCH server=netbeans metric=completion_ms ms=31'
    echo 'BENCH server=netbeans metric=diagnostics_appear_ms ms=600'
    echo 'BENCH server=netbeans metric=diagnostics_clear_ms ms=500'
  } > "$good"
  validate_bench_log "$good" netbeans 2 || { echo "FAIL bench validation selftest: complete log rejected" >&2; exit 1; }
  partial="$selftest_dir/partial.log"
  echo 'BENCH server=netbeans metric=startup_ms ms=100' > "$partial"
  if validate_bench_log "$partial" netbeans 2 2>/dev/null; then
    echo "FAIL bench validation selftest: partial repeat accepted" >&2; exit 1
  fi
  short="$selftest_dir/short.log"
  grep -v 'metric=completion_ms' "$good" > "$short"
  if validate_bench_log "$short" netbeans 2 2>/dev/null; then
    echo "FAIL bench validation selftest: wrong editing count accepted" >&2; exit 1
  fi
  negative="$selftest_dir/negative.log"
  sed 's/ms=100.5/ms=-1/' "$good" > "$negative"
  if validate_bench_log "$negative" netbeans 2 2>/dev/null; then
    echo "FAIL bench validation selftest: negative value accepted" >&2; exit 1
  fi
  lone_dot="$selftest_dir/lone-dot.log"
  sed 's/ms=30/ms=./' "$good" > "$lone_dot"
  if validate_bench_log "$lone_dot" netbeans 2 2>/dev/null; then
    echo "FAIL bench validation selftest: lone-dot value accepted" >&2; exit 1
  fi
  overflow="$selftest_dir/overflow.log"
  sed 's/ms=800/ms=99999999999999999999/' "$good" > "$overflow"
  if validate_bench_log "$overflow" netbeans 2 2>/dev/null; then
    echo "FAIL bench validation selftest: overflow value accepted" >&2; exit 1
  fi
  zero="$selftest_dir/zero.log"
  sed 's/ms=100.5/ms=0.000/' "$good" > "$zero"
  validate_bench_log "$zero" netbeans 2 || { echo "FAIL bench validation selftest: valid zero spelling rejected" >&2; exit 1; }
  echo "BENCH_VALIDATION_SELFTEST PASS"
  exit 0
fi
REPEATS="${NB_BENCH_REPEATS:-5}"
MODE="${NB_BENCH_MODE:-both}"
FIXTURE="${NB_BENCH_FIXTURE:-maven-app}"

case "$MODE" in cold|warm|both) ;; *) echo "FAIL benchmark: NB_BENCH_MODE must be cold|warm|both" >&2; exit 1 ;; esac
case "$REPEATS" in ''|*[!0-9]*) echo "FAIL benchmark: NB_BENCH_REPEATS must be a positive integer" >&2; exit 1 ;; esac
[ "$REPEATS" -ge 1 ] || { echo "FAIL benchmark: NB_BENCH_REPEATS must be >= 1" >&2; exit 1; }

OUT="${NB_BENCH_OUT:-}"
if [ -z "$OUT" ]; then
  OUT="$(mktemp -d "${TMPDIR:-/tmp}/netbeans-lsp.nvim-bench.XXXXXX")"
fi
mkdir -p "$OUT"
RAW="$OUT/raw.tsv"
: > "$RAW"
RUNS="$(mktemp -d "${TMPDIR:-/tmp}/netbeans-lsp.nvim-bench-runs.XXXXXX")"
cleanup() {
  if [ "${NB_BENCH_KEEP:-}" != "1" ]; then
    rm -rf "$RUNS"
  else
    echo "bench run copies kept at: $RUNS" >&2
  fi
}
trap cleanup EXIT

SERVERS=""
UNAVAILABLE=""
if [ -n "${NB_LSP_LAUNCHER:-}" ] && [ -n "${NB_LSP_JDK_HOME:-}" ]; then
  SERVERS="$SERVERS netbeans"
else
  UNAVAILABLE="${UNAVAILABLE}netbeans"
fi
if [ -n "${NB_BENCH_JDTLS_CMD:-}" ]; then
  SERVERS="$SERVERS jdtls"
else
  UNAVAILABLE="${UNAVAILABLE:+$UNAVAILABLE,}jdtls"
fi
if [ -n "${NB_BENCH_INTELLIJ_CMD:-}" ]; then
  SERVERS="$SERVERS intellij"
else
  UNAVAILABLE="${UNAVAILABLE:+$UNAVAILABLE,}intellij"
fi

# shellcheck disable=SC2086
set -- $SERVERS
if [ "$#" -eq 0 ]; then
  echo "SKIP benchmark: no server configured (set NB_LSP_LAUNCHER+NB_LSP_JDK_HOME and/or NB_BENCH_JDTLS_CMD/NB_BENCH_INTELLIJ_CMD)" >&2
  echo "UNAVAILABLE: $UNAVAILABLE" >&2
  exit 0
fi

# Generic-server commands must isolate their index/data dir per run or
# cohort via the {data} placeholder; a fixed shared path is rejected.
for server in $SERVERS; do
  case "$server" in
    jdtls)
      case "${NB_BENCH_JDTLS_CMD:-}" in
        *'{data}'*) ;;
        *) echo "FAIL benchmark: NB_BENCH_JDTLS_CMD must contain a {data} placeholder for per-run index isolation (got: ${NB_BENCH_JDTLS_CMD:-})" >&2; exit 1 ;;
      esac
      ;;
    intellij)
      case "${NB_BENCH_INTELLIJ_CMD:-}" in
        *'{data}'*) ;;
        *) echo "FAIL benchmark: NB_BENCH_INTELLIJ_CMD must contain a {data} placeholder for per-run index isolation (got: ${NB_BENCH_INTELLIJ_CMD:-})" >&2; exit 1 ;;
      esac
      ;;
  esac
done

fixture_tree_sha="unknown"
if [ -d "$REPO/tests/fixtures/$FIXTURE" ]; then
  fixture_tree_sha="$(cd "$REPO/tests/fixtures/$FIXTURE" && find . -type f | sort | xargs shasum 2>/dev/null | shasum 2>/dev/null | cut -d' ' -f1)"
  [ -n "$fixture_tree_sha" ] || fixture_tree_sha="unknown"
fi

{
  echo "fixture=$FIXTURE"
  echo "fixture_tree_sha=$fixture_tree_sha"
  echo "fixture_git_rev=$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "mode=$MODE"
  echo "repeats=$REPEATS"
  echo "nvim=$(nvim --version 2>/dev/null | head -1)"
  echo "os=$(uname -s) $(uname -m)"
  echo "java=$(java -version 2>&1 | head -1)"
  echo "java_full=$(java -version 2>&1 | head -3 | tr '\n' ';' | sed 's/;$//')"
  echo "netbeans_launcher=${NB_LSP_LAUNCHER:-unavailable}"
  echo "jdtls_cmd_template=${NB_BENCH_JDTLS_CMD:-unavailable}"
  echo "intellij_cmd_template=${NB_BENCH_INTELLIJ_CMD:-unavailable}"
  echo "servers=$SERVERS"
  echo "unavailable=$UNAVAILABLE"
  echo "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$OUT/env.txt"

server_cmd() {
  # $1 server, $2 mode, $3 repeat -> command with {data} substituted.
  local server="$1" mode="$2" rep="$3" cmd="" data=""
  case "$server" in
    jdtls) cmd="${NB_BENCH_JDTLS_CMD:-}" ;;
    intellij) cmd="${NB_BENCH_INTELLIJ_CMD:-}" ;;
    *) printf ''; return ;;
  esac
  if [ "$mode" = "cold" ]; then
    data="$RUNS/data-${server}-cold-${rep}"
  else
    data="$RUNS/data-${server}-warm"
  fi
  mkdir -p "$data"
  template_cmd "$cmd" "$data"
}

copy_fixture() {
  local dest="$1"
  mkdir -p "$dest"
  cp -R "$REPO/tests/fixtures/$FIXTURE/." "$dest/"
}

run_once() {
  # $1 server, $2 mode, $3 repeat, $4 project, $5 state_dir, $6 record(1/0)
  local server="$1" mode="$2" rep="$3" project="$4" state_dir="$5" record="$6"
  mkdir -p "$state_dir/home" "$state_dir/config" "$state_dir/data" "$state_dir/cache" "$state_dir/state" "$state_dir/cwd"
  local log="$RUNS/${server}-${mode}-${rep}.log"
  if ! (
    cd "$state_dir/cwd"
    env -i \
      HOME="$state_dir/home" \
      PATH="$PATH" \
      TMPDIR="${TMPDIR:-/tmp}" \
      LANG="${LANG:-en_US.UTF-8}" \
      XDG_CONFIG_HOME="$state_dir/config" \
      XDG_DATA_HOME="$state_dir/data" \
      XDG_CACHE_HOME="$state_dir/cache" \
      XDG_STATE_HOME="$state_dir/state" \
      NB_LSP_REPO="$REPO" \
      NB_BENCH_SERVER="$server" \
      NB_BENCH_PROJECT="$project" \
      NB_BENCH_LAUNCHER="${NB_LSP_LAUNCHER:-}" \
      NB_BENCH_JDK_HOME="${NB_LSP_JDK_HOME:-}" \
      NB_BENCH_SERVER_CMD="$(server_cmd "$server" "$mode" "$rep")" \
      NB_BENCH_JAVA_REL="${NB_BENCH_JAVA_REL:-}" \
      NB_BENCH_EDITING_REPEATS="${NB_BENCH_EDITING_REPEATS:-10}" \
      nvim --headless -u NONE --cmd "set rtp^=$REPO" -l "$REPO/tests/bench_scenario.lua" >"$log" 2>&1
  ); then
    cat "$log" >&2
    if [ "$record" = "1" ]; then
      echo "FAIL benchmark run: server=$server mode=$mode repeat=$rep" >&2
    else
      echo "FAIL benchmark pre-warm: server=$server repeat=$rep (warm cohort rejected)" >&2
    fi
    return 1
  fi
  if [ "$record" = "1" ]; then
    # NetBeans cache identity must match the labelled mode: cold runs miss,
    # warm runs hit. A mismatch means the mode label is meaningless.
    if [ "$server" = "netbeans" ]; then
      local hit want_hit
      hit="$(grep -o 'metric=cache_hit value=[^ ]*' "$log" | head -1 | sed 's/.*value=//')"
      if [ "$mode" = "cold" ]; then want_hit=0; else want_hit=1; fi
      if [ "$hit" != "$want_hit" ]; then
        echo "FAIL benchmark cache_hit mismatch: server=$server mode=$mode repeat=$rep got '${hit:-missing}' want $want_hit" >&2
        cat "$log" >&2
        return 1
      fi
    fi
    # Per-repeat completeness: this run alone must carry the full sample
    # set before any of its rows are appended (cohort checks are not enough).
    if ! validate_bench_log "$log" "$server" "${NB_BENCH_EDITING_REPEATS:-10}"; then
      echo "FAIL benchmark run rejected (incomplete/malformed): server=$server mode=$mode repeat=$rep" >&2
      cat "$log" >&2
      return 1
    fi
    grep -oE 'BENCH server=[^ ]* metric=[^ ]* (ms|value)=[^ ]*' "$log" | while IFS= read -r line; do
      local metric ms
      metric="$(printf '%s' "$line" | sed -n 's/.* metric=\([^ ]*\).*/\1/p')"
      ms="$(printf '%s' "$line" | sed -n 's/.* ms=\([^ ]*\).*/\1/p')"
      if [ -z "$ms" ]; then
        ms="$(printf '%s' "$line" | sed -n 's/.* value=\([^ ]*\).*/\1/p')"
      fi
      printf '%s\t%s\t%s\t%s\t%s\n' "$server" "$mode" "$rep" "$metric" "$ms" >> "$RAW"
    done
    local ide_files cache_kib
    ide_files="$(find "$project" \( -name .netbeans -o -name nbproject -o -name .idea -o -name .classpath -o -name .project \) 2>/dev/null | wc -l | tr -d ' ')"
    cache_kib="$(du -sk "$state_dir/cache" 2>/dev/null | cut -f1)"
    printf '%s\t%s\t%s\t%s\t%s\n' "$server" "$mode" "$rep" "ide_files" "$ide_files" >> "$RAW"
    printf '%s\t%s\t%s\t%s\t%s\n' "$server" "$mode" "$rep" "cache_kib" "${cache_kib:-0}" >> "$RAW"
  fi
  cat "$log"
}

modes=""
case "$MODE" in cold) modes="cold" ;; warm) modes="warm" ;; both) modes="cold warm" ;; esac

for mode in $modes; do
  for rep in $(seq 1 "$REPEATS"); do
    # Rotate server order across repeats.
    set -- $SERVERS
    i=0
    ordered=""
    count="$#"
    while [ "$i" -lt "$count" ]; do
      idx=$(( (i + rep - 1) % count + 1 ))
      eval "ordered=\"\$ordered \${$idx}\""
      i=$((i + 1))
    done
    for server in $ordered; do
      echo "=== benchmark: server=$server mode=$mode repeat=$rep ==="
      if [ "$mode" = "cold" ]; then
        project="$RUNS/project-${server}-${mode}-${rep}"
        state_dir="$RUNS/state-${server}-${mode}-${rep}"
        copy_fixture "$project"
        run_once "$server" "$mode" "$rep" "$project" "$state_dir" 1
      else
        project="$RUNS/project-${server}-warm"
        state_dir="$RUNS/state-${server}-warm"
        if [ ! -d "$project" ]; then
          copy_fixture "$project"
        fi
        if [ ! -f "$state_dir/.prewarmed" ]; then
          echo "--- pre-warm (unrecorded): server=$server mode=warm ---"
          if ! run_once "$server" "$mode" "$rep" "$project" "$state_dir" 0; then
            echo "FAIL benchmark: warm cohort rejected for server=$server (pre-warm failed)" >&2
            exit 1
          fi
          mkdir -p "$state_dir"
          : > "$state_dir/.prewarmed"
        fi
        run_once "$server" "$mode" "$rep" "$project" "$state_dir" 1
      fi
    done
  done
done

# A successful benchmark must contain the full required sample set for
# every measured server/mode; a partial run is a failure, not a PASS.
require_metric() {
  local pattern
  pattern="$(printf '^%s\t%s\t[0-9]*\t%s\t' "$1" "$2" "$3")"
  if ! grep -q "$pattern" "$RAW"; then
    echo "FAIL benchmark: missing required sample server=$1 mode=$2 metric=$3" >&2
    return 1
  fi
}
for server in $SERVERS; do
  for mode in $modes; do
    for metric in startup_ms productive_ms completion_ms definition_ms diagnostics_appear_ms diagnostics_clear_ms ide_files cache_kib; do
      require_metric "$server" "$mode" "$metric"
    done
    if [ "$server" = "netbeans" ]; then
      require_metric "$server" "$mode" indexed_ms
      require_metric "$server" "$mode" cache_hit
    fi
  done
done

if ! env -i PATH="$PATH" NB_BENCH_RAW="$RAW" NB_BENCH_UNAVAILABLE="$UNAVAILABLE" \
  nvim --headless -u NONE --cmd "set rtp^=$REPO" -l "$REPO/tests/bench_summarize.lua" > "$OUT/summary.md" 2> "$OUT/summary.err"; then
  cat "$OUT/summary.err" >&2
  echo "FAIL benchmark: summary generation failed" >&2
  exit 1
fi
if [ ! -s "$OUT/summary.md" ]; then
  echo "FAIL benchmark: summary report is empty" >&2
  exit 1
fi
cat "$OUT/env.txt"
cat "$OUT/summary.md"
echo "BENCHMARK PASS raw=$RAW summary=$OUT/summary.md env=$OUT/env.txt"
