# Swift Interface Generator

`swift-interface-gen` is a command-line tool designed to generate clean, compilable Swift interfaces (`.swiftinterface` and `.swift`) directly from macOS/iOS Text-Based Stub (`.tbd`) files. 

This tool is primarily used for reverse-engineering and reconstructing the public Swift APIs of private Apple frameworks, allowing developers to link against them and explore their capabilities in standalone test programs.

## Features

- **Automated Demangling:** Leverages the native Swift demangler (`_stdlib_demangle`) to accurately reconstruct types, methods, and properties from mangled symbols.
- **Zero-Config Dynamic Inference:** Automatically infers complex multi-parameter generics, dotted protocol namespaces, and concrete types without relying on hardcoded lists.
- **Local Framework Bundling:** Generates a complete, self-contained `.framework` structure (including `.swiftmodule` and `.swiftinterface`) that can be seamlessly passed to the Swift compiler using standard `-F` flags.
- **Mock Executability:** Generates safe mock implementations (e.g., empty initializers `{}`, safe default return values like `[]` or `nil`, and `fatalError()` for complex logic) so that client code can layout and instantiate types without runtime crash triggers.
- **Recursive Dependency Resolution:** Automatically parses imports from target APIs, resolves target-level cross-module dependencies (e.g. `ModelCatalog` -> `FeatureFlags`), and recursively builds dependencies in correct pipeline order using `orchestrate.py`.
- **Dynamic Stub Module Generation:** Dynamically detects external types not present in the SDK's Swift interface, generates dedicated mock source files for them (e.g. `FeatureFlags.swift`), and compiles them into local mock frameworks.
- **Assembly-Based Symbol Alignment (100% Matching):** Resolves missing expected symbols (like re-exported or inlined compiler symbols) by assembling stub sources (`stubs_{name}.s`) to object code (`stubs_{name}.o`) using `clang` and linking via `-Xlinker` with `-exported_symbols_list`. This achieves 100% symbol alignment with 0 missing/extra symbols, preventing Swift compiler IR-gen collisions.

## Quick Start (Orchestration Pipeline)

The easiest way to use the tool is via the included `orchestrate.py` tool, which automates the entire compilation and verification process.

1. **Create a Test File** (e.g., `tests/test_TokenGenerationCore.swift`):
   ```swift
   import TokenGenerationCore
   import Foundation

   print("Starting TokenGenerationCore test")
   // Reference layouts and APIs from TokenGenerationCore
   print("Types verified")
   ```
   The `tests/` directory holds the client programs used to exercise generated
   frameworks under `LocalFrameworks/` (see `run_regression_tests.py`'s `TESTS`
   list for the full set).

2. **Run the Orchestration Tool**:
   Pass the target framework name and your test file.
   ```bash
   ./orchestrate.py TokenGenerationCore tests/test_TokenGenerationCore.swift
   ```

The script will automatically:
- Parse `TokenGenerationCore.tbd` to extract its dependencies and stubs.
- Recursively resolve and build all dependencies (like `ModelCatalog`) and stub modules (like `PromptKit`) under `LocalFrameworks/`.
- Compile `TokenGenerationCore`'s `.swiftinterface` and its dynamic library with assembly stubs for 100% exact symbol matching.
- Compile and execute your test binary using the built local frameworks.

> [!NOTE]
> **Automated Dependency Ordering:**
> `orchestrate.py` resolves the entire dependency graph (including nested targets like `CoreAICompiler` -> `CoreAICommon`) and builds them automatically in the correct topology. You do not need to build dependency frameworks manually.

## Running the Test Suites

Two suites are checked in; both are also wired into GitHub Actions (`.github/workflows/ci.yml`).

- **`run_regression_tests.py`** — the 9 private-target regression suite. Builds each target and its private dependencies into `LocalFrameworks/` via `orchestrate.py`.
  ```bash
  ./run_regression_tests.py
  ```
- **`verify_public.py`** — compiles 184 curated public SDK frameworks (all at 0 first-pass stubs) as ground truth (declaration coverage + exact symbol alignment).
  ```bash
  ./verify_public.py --jobs 4
  ```
  Other flags: `--frameworks A,B,C` to test a specific subset, `--all` for every public Swift
  framework in the SDK (194/194 PASS in the macOS 27.3 SDK, 191/194 at 0 first-pass stubs, slow), `--baseline`/`--compare-baseline` to snapshot and diff results
  across commits.

> [!NOTE]
> `verify_public.py`'s HealthKit and MetalPerformanceShadersGraph cases import private modules
> (`FeatureFlags`, `CoreAICompiler`) that `run_regression_tests.py` builds under `LocalFrameworks/`.
> `verify_public.py` builds either one itself on demand if missing, so it's safe to run standalone
> on a bare checkout (e.g. `./verify_public.py --frameworks HealthKit`) -- CI still runs the
> regression suite first so that dependency build isn't repeated across workers.

- **`categorize_stubs.py`** — buckets a framework's remaining first-pass stub symbols (from
  `generated/stubs_<Framework>.s`) by demangled shape, to prioritize which stub-elimination fix to
  tackle next.
  ```bash
  python3 categorize_stubs.py generated/stubs_HealthKit.s
  python3 categorize_stubs.py --sample "protocol witness table" generated/stubs_HealthKit.s
  ```


## Manual Usage

If you prefer to run the steps manually:

### 1. Build the Generator
```bash
swift build -c release --package-path SwiftInterfaceGen
cp SwiftInterfaceGen/.build/release/swift-interface-gen ./swift-interface-gen
```

### 2. Generate the Interface Source
```bash
mkdir -p generated
./swift-interface-gen $(xcrun --show-sdk-path)/System/Library/PrivateFrameworks/ModelCatalog.framework/ModelCatalog.tbd > generated/ModelCatalogInterface.swift
```

> [!NOTE]
> `orchestrate.py` and `verify_public.py` route all generator-produced intermediates (per-framework
> `Interface.swift`, ObjC bridge `.h`/`.m`/`.o`, `exports.txt`, assembly stubs, `test_run` binaries)
> into a `generated/` subdirectory to keep the repo root clean. `generated/` is gitignored. The
> manual steps below follow the same convention.

### 3. Create the Local Framework Structure
```bash
mkdir -p LocalFrameworks/ModelCatalog.framework/Modules/ModelCatalog.swiftmodule

# Emit Module Interface
swiftc -emit-module -module-name ModelCatalog generated/ModelCatalogInterface.swift \
    -enable-experimental-feature NonescapableTypes -enable-experimental-feature Lifetimes \
    -enable-library-evolution -language-mode 6 -F LocalFrameworks \
    -sdk $(xcrun --show-sdk-path) \
    -emit-module-interface-path LocalFrameworks/ModelCatalog.framework/Modules/ModelCatalog.swiftmodule/arm64-apple-macos.swiftinterface \
    -o LocalFrameworks/ModelCatalog.framework/Modules/ModelCatalog.swiftmodule/arm64-apple-macos.swiftmodule

# Compile Mock Dynamic Library
swiftc -emit-library -o LocalFrameworks/ModelCatalog.framework/ModelCatalog \
    -enable-experimental-feature NonescapableTypes -enable-experimental-feature Lifetimes \
    generated/ModelCatalogInterface.swift -enable-library-evolution -module-name ModelCatalog \
    -F LocalFrameworks -sdk $(xcrun --show-sdk-path)
```

### 4. Compile Your Client Code
```bash
swiftc -F LocalFrameworks tests/test_ModelCatalog.swift \
    -enable-experimental-feature NonescapableTypes -enable-experimental-feature Lifetimes \
    -sdk $(xcrun --show-sdk-path) -language-mode 6 \
    -o generated/test_run

# Run against the local framework
DYLD_FRAMEWORK_PATH=LocalFrameworks ./generated/test_run
```

## 100% Dynamic Inference (No Configuration Required)

This tool has been fully refactored to achieve **100% dynamic inference**. There is no longer a need for `config.json` or manual override files. 

All generic parameter counts, namespaces, type definitions, protocol conformances, and concrete/protocol type classifications are inferred automatically at runtime by scanning and parsing the demangled binary symbols and referencing the SDK's metadata headers.

For backward compatibility, the `--config` parameter is still accepted but operates as a no-op.

## Mock Dynamic Library Usage Notes

When compiling client code against the reconstructed mock framework, the Swift compiler links against the generated mock dynamic library (e.g., `LocalFrameworks/ModelCatalog.framework/ModelCatalog`).

At runtime, the dynamic linker (`dyld`) resolves this dependency based on environment variables and library paths. This provides two distinct execution modes:

### 1. Isolated Mock Execution (Unit Testing / Type Verification)
To run your test program using only the mock implementation (e.g., verifying type layouts, initializing classes without triggering system side effects or network requests):
```bash
DYLD_FRAMEWORK_PATH=LocalFrameworks ./generated/test_run
```
* **How it works:** `dyld` prioritizes `LocalFrameworks` and loads your mock dynamic library. Methods invoked on mock instances will return mock default values (like `nil` or empty arrays) or trigger a `fatalError()` if they contain complex logic, without executing system code.

### 2. Live System Execution (Integration Testing / Real API Calls)
To run your test program against the actual system implementation (e.g., calling live XPC services or secure system daemons):
```bash
./generated/test_run
```
* **How it works:** Without `DYLD_FRAMEWORK_PATH=LocalFrameworks`, `dyld` falls back to the system's dynamic linker search paths and loads the *real* system framework from `/System/Library/PrivateFrameworks/...`.
* **Benefit:** This allows you to check types and compile your code locally against the mock framework without needing private framework headers, while executing the actual system implementation at runtime.

## Security, Entitlements, and AMFI

When writing integration tests that actually invoke methods requiring XPC services or secure enclaves (rather than just inspecting types), you must link against the *real* system framework and sign your binary with private entitlements.

```bash
codesign --force --options runtime --entitlements entitlements/ModelCatalog.entitlements -s - generated/test_integration_run
```

**⚠️ Important:** Ad-hoc codesigning with private Apple entitlements is generally only effective on devices where **AMFI (Apple Mobile File Integrity)** has been disabled (e.g., via the `amfi_get_out_of_my_way=1` boot argument). On standard macOS configurations, the kernel will immediately kill (`Killed: 9`) binaries attempting to impersonate system entitlements.
