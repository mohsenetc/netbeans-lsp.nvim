# Public integration fixtures

Small, reproducible Java projects used by the real NetBeans integration checks
in `tests/real_integration.sh` (via `tests/real_scenario.lua`) and by the
fixture sanity checks in `tests/unit.lua`.

Always copy a fixture into a disposable temporary directory before importing or
building it. Do not commit IDE metadata, `.netbeans`, `nbproject`, `target`,
`build`, `.gradle`, or dependency caches produced by running these fixtures.

| Fixture | Purpose |
|---|---|
| `maven-app/` | Plain Maven project (Java 17 release) with cross-file `Greeter`/`App` sources for completion, hover, definition, diagnostics, and import checks. |
| `gradle-app/` | Groovy DSL Gradle 8.8 project (Java 17 source compatibility) for wrapper/import/status checks. `gradlew` is generated in the temporary copy by the integration runner when a matching Gradle launcher is available, and `build.gradle` records the effective Gradle/Java runtime to an external temp marker during real import. |
| `lombok-app/` | Maven project pinned to Lombok 1.18.48 with explicit `annotationProcessorPaths`, using `@Data` accessors in `App.java`. On the NetBeans 32.0.1 bundle (Java 27-based `nb-javac`), 1.18.48 resolves the generated accessors; older versions such as 1.18.28 reproduced missing generated members. |
| `archive-app/` | Maven project depending on commons-lang3 3.14.0, for archive/source navigation: `String` resolves into the JDK `lib/src.zip`, `StringUtils.capitalize` into the dependency sources jar, and `Uni.café()` exercises a nonzero UTF-16 column (non-ASCII `é漢` before the identifier on the target line). NetBeans attaches/downloads the sources jar during import, so that scenario needs network access (or a pre-populated Maven cache). Set `NB_LSP_SKIP_ARCHIVE=1` to skip it explicitly. The runner copies it under a path with a space. |
| `junit-app/` | Maven project with JUnit Jupiter and the JUnit Platform Console Launcher (test scope) for the single-test debug scenario (`AppTest.greets` selected via `--select-method`). `Greeter`/`App` sources match `maven-app`. Set `NB_LSP_SKIP_JUNIT=1` to skip it explicitly. |

The Lombok fixture resolves `org.projectlombok:lombok` from Maven Central on a
fresh isolated home unless it is already cached, so that scenario needs
network access (or a pre-populated Maven cache). Set `NB_LSP_SKIP_LOMBOK=1` to
skip it explicitly.
