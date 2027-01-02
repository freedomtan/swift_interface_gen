# Swift Interface Generator

`swift-interface-gen` generates compilable Swift interfaces (`.swiftinterface` and `.swift`) and local mock `.framework` bundles directly from Apple SDK Text-Based Stub (`.tbd`) files, enabling development and link-time verification against private and public frameworks.

## Requirements

- macOS on Apple Silicon (`arm64`)
- Xcode 27.x / MacOSX27 SDK (verified on Xcode 27.1 in CI and Xcode 27.3 locally)
- Swift 6 language mode (`-enable-experimental-feature NonescapableTypes -enable-experimental-feature Lifetimes`)

## Current Status

| Suite | Command | Status |
|---|---|---|
| Unit tests | `swift test --package-path SwiftInterfaceGen` | `139/139 PASS` (+ determinism check in CI) |
| Private regression | `./run_regression_tests.py` | `14/14 PASS`, `0` first-pass stubs (pure Swift, no `--self-align`) |
| Public SDK (curated) | `./verify_public.py --jobs 4` | `184/184 PASS`, `0` first-pass stubs, `99.8%` avg type / `98.4%` avg member coverage (`14,983` `@_silgen_name` shims on Xcode 27.3) |
| Public SDK (all) | `./verify_public.py --all --verify-interface` | `194/194 PASS`, **`194/194` at `0` first-pass stubs**, `17,956` `@_silgen_name` shims, `194/194` `.swiftinterface` emit + client import PASS (Xcode 27.3) |
| CI | `.github/workflows/ci.yml` (`xcode-27`) | Push/PR build smoke; nightly (`06:00 UTC`) full 14 + 184 suite; manual `workflow_dispatch` supports `frameworks` (targeted) and `all_frameworks` |

## Key Capabilities

- **Native Demangling:** Uses `swift_demangle` plus the C++ `CDemangleWrapper` target (`dlopen` of `libswiftDemangle.dylib` for flat and AST demangling).
- **Zero External Config:** Dynamically infers types, generics, conformances, and dependencies from `.tbd` and SDK metadata, paired with built-in framework post-processing passes (`SwiftInterfaceGen/Sources/SwiftInterfaceGen/PostProcess/`). `--config` is accepted as a no-op.
- **Deterministic Output:** Re-execs with `SWIFT_DETERMINISTIC_HASHING=1` for reproducible output and cross-process stub caching.
- **Recursive Orchestration:** `orchestrate.py` resolves dependency graphs, synthesizes stub modules, and bundles `.framework`s under `LocalFrameworks/` (with `.build_stamp.json` toolchain/TBD staleness invalidation).
- **Multi-Tier Symbol Alignment:** Pure Swift emission (`orchestrate.py`), optional `--self-align` `@_silgen_name` Swift shims + sidecar object (`verify_public.py`), and assembly stub fallback (`stubs_<Framework>.s`) linked with `-exported_symbols_list`.
- **Mock Executability:** Emits empty initializers (`{}`), safe default return values, and `fatalError()` bodies for instantiation and type-layout tests.

## Quick Start (`orchestrate.py`)

```bash
./orchestrate.py TokenGenerationCore tests/test_TokenGenerationCore.swift
```

`orchestrate.py` builds missing dependencies and stub modules under `LocalFrameworks/`, routes intermediates (`Interface.swift`, ObjC bridges, `exports.txt`, stubs, test binaries) into gitignored `generated/`, aligns exported symbols, and runs the test binary. Optional flags: `--clean`, `--keep-stubs`, `--force-rebuild-deps`.

## Running the Test Suites

- **Unit tests:** `swift test --package-path SwiftInterfaceGen` (139 tests across 6 files).
- **Private regression (14 targets):** `./run_regression_tests.py` (builds each target and its dependencies via `orchestrate.py`).
- **Public SDK ground truth (184 curated):** `./verify_public.py --jobs 4`.
  - Flags: `--frameworks A,B`, `--all`, `--verify-interface` (emit `.swiftinterface` + typecheck client `import`), `--baseline`, `--compare-baseline`, `--keep-temp` (temp dirs are cleaned up by default).
  - `HealthKit` and `MetalPerformanceShadersGraph` auto-build their missing private dependencies under `LocalFrameworks/` if absent.
- **Stub triage:** `python3 categorize_stubs.py <path/to/stubs_Framework.s>` (or `--sample <bucket> <path>`). Note that `verify_public.py` writes its temp artifacts under `/tmp`/`/var/folders/.../verify_public_*`, not `generated/`.

## Manual Usage

### 1. Build the Generator
```bash
swift build -c release --package-path SwiftInterfaceGen
rm -f ./swift-interface-gen && cp SwiftInterfaceGen/.build/release/swift-interface-gen ./swift-interface-gen
```

### 2. Generate the Interface Source
Run from `generated/` so sidecar outputs (`<Module>_exports.txt`, `<Module>Interface_bridge.{h,m}`, `discovered_generics.json`) stay out of the repo root:

```bash
mkdir -p generated
(cd generated && ../swift-interface-gen $(xcrun --show-sdk-path)/System/Library/PrivateFrameworks/ModelCatalog.framework/ModelCatalog.tbd > ModelCatalogInterface.swift)
```

Other CLI flags: `--self-align`, `--generate-stubs <dir>`, `--compare <tbd> <dylib> [aliases]`, `--verbose`/`--debug`.

### 3. Bundle the Local Framework
```bash
SDK=$(xcrun --show-sdk-path)
mkdir -p LocalFrameworks/ModelCatalog.framework/Modules/ModelCatalog.swiftmodule

swiftc -emit-module -module-name ModelCatalog generated/ModelCatalogInterface.swift \
    -enable-experimental-feature NonescapableTypes -enable-experimental-feature Lifetimes \
    -enable-library-evolution -language-mode 6 -F LocalFrameworks -sdk "$SDK" \
    -emit-module-interface-path LocalFrameworks/ModelCatalog.framework/Modules/ModelCatalog.swiftmodule/arm64-apple-macos.swiftinterface \
    -o LocalFrameworks/ModelCatalog.framework/Modules/ModelCatalog.swiftmodule/arm64-apple-macos.swiftmodule

swiftc -emit-library -o LocalFrameworks/ModelCatalog.framework/ModelCatalog \
    -enable-experimental-feature NonescapableTypes -enable-experimental-feature Lifetimes \
    generated/ModelCatalogInterface.swift -enable-library-evolution -module-name ModelCatalog \
    -F LocalFrameworks -sdk "$SDK"
```

> [!NOTE]
> Full parity requires `-import-objc-header` (when a bridge header is emitted), `-Xlinker -exported_symbols_list`, and `-Xlinker -install_name` matching the real `.tbd` — all handled automatically by `orchestrate.py`.

### 4. Compile and Run Client Code
```bash
swiftc -F LocalFrameworks tests/test_ModelCatalog.swift \
    -enable-experimental-feature NonescapableTypes -enable-experimental-feature Lifetimes \
    -sdk "$(xcrun --show-sdk-path)" -language-mode 6 \
    -o generated/test_run

# Isolated mock execution (loads LocalFrameworks/ModelCatalog.framework)
DYLD_FRAMEWORK_PATH=LocalFrameworks ./generated/test_run

# Live system execution (loads /System/Library/PrivateFrameworks/ModelCatalog.framework)
./generated/test_run
```

## Entitlements & AMFI

Invoking live XPC/daemon-backed APIs requires signing with private entitlements:

```bash
codesign --force --options runtime --entitlements entitlements/ModelCatalog.entitlements -s - generated/test_run
```

> [!WARNING]
> Ad-hoc signing with private Apple entitlements generally works only with **AMFI disabled** (e.g., `amfi_get_out_of_my_way=1`). Standard macOS kills such binaries (`Killed: 9`).

## Project Layout & License

- `SwiftInterfaceGen/Sources/SwiftInterfaceGen/` — core generator (`main.swift`, `Parser.swift`, `Model.swift`, `GenerateStubs.swift`, `SelfAlign.swift`, `ObjCBridge.swift`, `ImportResolver.swift`, `TBDSymbolLoader.swift`, `SymbolCompare.swift`, `Config.swift`) and `PostProcess/` (per-framework passes).
- `SwiftInterfaceGen/Sources/SwiftInterfaceGen/README.md` — deeper architecture notes.
- `docs/` — technical write-ups and historical plans.
- `LICENSE` — repository license.
