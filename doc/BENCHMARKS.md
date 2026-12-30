# Milestone 2.5 — Performance benchmarks

Status: **harness implemented; one NetBeans-only smoke run recorded
(below); the multi-server comparison table remains pending.**
All comparison-table cells below stay `TBD`/`UNAVAILABLE` until a
pinned multi-repeat run produces raw records. Do not quote numbers
that are not in a raw file produced by `tests/benchmark.sh`.

## Harness

| Piece | File |
|---|---|
| Pure statistics (median, nearest-rank p95, grouping, env capture, Markdown rendering) | `lua/netbeans_lsp/bench.lua` |
| Unit checks for the statistics/env helpers | `tests/bench.lua` |
| One measured headless run (startup, indexed, productive editing, completion/definition samples, diagnostics latency) | `tests/bench_scenario.lua` |
| Runner: cold/warm modes, ≥5 repeats, rotating server order, raw TSV + env record + summary | `tests/benchmark.sh` |
| Raw TSV → Markdown summary | `tests/bench_summarize.lua` |

Definitions used by the scenario. The clock starts at the scenario
script's first line — t0 is **after editor launch** (Neovim binary
startup excluded; not the roadmap's wall-clock-from-launch boundary,
applied identically to every server) — and uses a high-resolution
monotonic clock
(`vim.uv.hrtime()`; `vim.uv.now()` is cached loop time and can report
0 ms for blocking work). The same launch boundary and readiness-probe
sequence apply to every server:

- `startup_ms`: scenario start → server `on_init` state exists (NetBeans
  progress state attached; generic servers: their `on_init` fired).
- `productive_ms`: scenario start → both readiness probes (definition
  and completion) have answered correctly, timestamped when the second
  correct response was observed (before any polling sleep). Probes
  poll until both succeed; indexing never gates this sequence.
- `indexed_ms`: scenario start → NetBeans indexing-complete signal,
  observed independently during/after the readiness polls. This is a
  polling-detection timestamp (first poll at/after the transition;
  100–250 ms cadence plus any in-flight blocking request), not the
  server's internal transition instant.
  Emitted for NetBeans only; other servers have no comparable signal
  here, so the metric is absent (not zero) for them.
- `cache_hit` (NetBeans only, 0/1): whether the session reused the
  persistent cache. The runner rejects a cold run with a hit or a
  warm run without one, and rejects a warm cohort whose pre-warm run
  failed or whose client did not shut down cleanly.
- `completion_ms` / `definition_ms`: per-request latencies across
  `NB_BENCH_EDITING_REPEATS` samples (default 10); summarized as median
  and p95. A wrong/missing answer fails the run instead of recording
  a sample.
- `diagnostics_appear_ms` / `diagnostics_clear_ms`: edit → error
  diagnostic appears, and fix → error clears.
- `ide_files`: IDE metadata entries found in the checkout after the run.
- `cache_kib`: size of the isolated XDG cache directory for the run.

## Running

```sh
# NetBeans only (real bundle + server JDK), 5 repeats, cold+warm:
NB_LSP_LAUNCHER=/path/to/nbcode/bin/nbcode \
NB_LSP_JDK_HOME=/path/to/jdk-21 \
./tests/benchmark.sh

# Add JDT LS / IntelliJ LSP (plain command strings; generic vim.lsp.start
# launches, NOT nvim-jdtls configuration parity; unverified in this repo
# until a run with them installed is recorded). Every generic command must
# contain {data}: the runner substitutes a fresh per-repeat path for cold
# runs and one stable path per server for the warm cohort, and rejects
# commands without the placeholder so indexes are never shared by accident:
NB_BENCH_JDTLS_CMD="jdtls -data {data}" ./tests/benchmark.sh

# Template substitution self-test (no server needed):
NB_BENCH_SELFTEST=1 ./tests/benchmark.sh
```

Outputs land in `NB_BENCH_OUT` (or a fresh temp dir whose path is printed):
`raw.tsv`, `env.txt` (Neovim/OS/Java versions, fixture, servers,
unavailable servers, date), `summary.md`.

Rules from the roadmap, and how the harness follows them:

1. Pin fixture revisions and record hardware/OS/Neovim/plugins/servers/
   JDKs/build tools. `env.txt` records the fixture tree hash and git
   revision, Neovim/OS, full Java version output, the NetBeans launcher
   path, and the generic-server command templates. Hardware model and
   plugin revisions must still be filled in from the run machine and
   committed with the raw results before publishing comparisons.
2. Preinstall tools. Cold clears only the isolated test indexes
   (fresh state dir per run); warm reuses one state dir per server
   after an unrecorded pre-warm run. First-time dependency downloads
   inside the isolated home are part of cold import — pre-populate
   the shared Maven/Gradle caches if they should be excluded, and
   say so in the published record.
3. Repeat each scenario at least 5 times, rotating server order;
   startup/import report median and range (min/max columns),
   editing requests report median and p95.
4. Measure server processes separately from build daemons: the
   scenario stops its client at the end of each run; no daemon is
   left as part of the measurement. Checkout contents are compared
   via the `ide_files` metric.
5. Publish raw timings with failures. A failed probe exits the run
   non-zero and records no sample for that metric.

Fixture probes default to `tests/fixtures/maven-app` (`greeter.greet`
→ `Greeter.java`, completion label `greet`). Other fixtures need the
`NB_BENCH_*_NEEDLE/LABEL/SUFFIX/PREFIX` overrides documented at the
top of `tests/bench_scenario.lua`. Roadmap fixtures such as Spring
Boot/Micronaut/multi-module/large-Gradle/Commons-lang are **not yet
in this repo**; adding them is follow-up work, not done by the harness.

## Recorded smoke runs (not yet a comparison)

One recorded smoke run of the harness itself (NetBeans only, single
fixture, 2 repeats per mode — the roadmap comparison requires at least
5 repeats, multiple fixtures, and the other servers, so the table
below remains TBD/UNAVAILABLE):

- Environment: macOS ARM64 (Darwin arm64), Neovim 0.13.0, NetBeans
  32.0.1 (pinned VSIX), Corretto 21.0.8 server JDK, fixture
  `maven-app` (tree SHA-1 `c09b1292…` as generated by the runner's
  `shasum`, harness git `636462c`), 2026-12-30. Provenance: `636462c`
  was HEAD at launch; the working tree already contained the
  `3c55532` timing correction (productive-endpoint timestamps),
  committed immediately after this run, and the fixture tree hash is
  unaffected by harness-only changes. t0 is scenario-script entry
  (after editor launch), per the definitions above; `indexed_ms` is
  polling-detection time.

| Metric | Cold median (n=2) | Warm median (n=2) |
|---|---|---|
| startup_ms | 3774.3 | 1985.7 |
| indexed_ms | 11008.6 | 5209.7 |
| productive_ms | 11183.2 | 5148.7 |
| completion_ms (median / p95, n=20) | 39.3 / 45.6 | 41.5 / 47.8 |
| definition_ms (median / p95, n=20) | 25.3 / 31.1 | 30.7 / 117.8 |
| diagnostics_appear_ms | 799.3 | 672.0 |
| diagnostics_clear_ms | 899.4 | 656.6 |
| cache_kib | 17236 | 17430 |
| ide_files | 0 | 0 |

Memory/CPU were not collected. JDT LS and IntelliJ LSP were not
configured on the run machine (`UNAVAILABLE`).

## Results

| Metric | NetBeans | JDT LS | IntelliJ LSP (optional) |
|---|---|---|---|
| Cold startup to LSP initialization (s) | TBD | UNAVAILABLE | UNAVAILABLE |
| Warm startup to LSP initialization (s) | TBD | UNAVAILABLE | UNAVAILABLE |
| Initial Maven import (s) | TBD | UNAVAILABLE | UNAVAILABLE |
| Initial Gradle import (s) | TBD | UNAVAILABLE | UNAVAILABLE |
| First useful completion (s) | TBD | UNAVAILABLE | UNAVAILABLE |
| Time to productive editing, cold and warm (s) | TBD | UNAVAILABLE | UNAVAILABLE |
| Completion latency after indexing (ms) | TBD | UNAVAILABLE | UNAVAILABLE |
| Go-to-definition latency (ms) | TBD | UNAVAILABLE | UNAVAILABLE |
| Time from edit to correct diagnostics (ms) | TBD | UNAVAILABLE | UNAVAILABLE |
| Idle memory (MiB) | TBD | UNAVAILABLE | UNAVAILABLE |
| Peak memory during import (MiB) | TBD | UNAVAILABLE | UNAVAILABLE |
| Idle CPU (%) | TBD | UNAVAILABLE | UNAVAILABLE |
| Disk cache size (MiB) | TBD | UNAVAILABLE | UNAVAILABLE |
| IDE files created in the checkout (count and paths) | TBD | UNAVAILABLE | UNAVAILABLE |

`UNAVAILABLE` means the server was not configured/installed on the
run machine. Memory/CPU rows are not collected by the current
scenario (only cache size and IDE-file count are); treat them as
TBD until a sampler is added. Performance claims must be limited to
the tested versions, projects, and conditions recorded in `env.txt`.
