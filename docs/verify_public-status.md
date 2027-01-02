# Plan: the remaining public SDK frameworks

## Latest status (2027-01-02)

All 5 follow-up tracks, sidecar self-align (`0` stubs across all `194/194`), toolchain build-stamp invalidation, and Batches 31–32 shim reductions are complete and green on local Xcode 27.3 (`--all --verify-interface`):

- **Unit tests:** `139/139 PASS` (`swift test --package-path SwiftInterfaceGen`).
- **Private regression (`run_regression_tests.py`):** `14/14 PASS`, `0` total first-pass stubs (without `--self-align`).
- **Public SDK curated (`verify_public.py`, 187):** `187/187 PASS`, `0` first-pass stubs, `0` final missing (`17,956` `@_silgen_name` shims, `99.8%` type / `98.4%` member on Xcode 27.3).
- **Public SDK all (`--all --verify-interface`, Xcode 27.3):** `194/194 PASS`, **`194/194` at `0` first-pass stubs**, **`17,956` `@_silgen_name` shims**, `194/194` `.swiftinterface` emit + client `import` PASS.

### Wins since `b4bc76c`

1. **Batches 28–30 (`7b41d16`):** Reduced `@_silgen_name` shims across `--all` from `23,160 → 20,290` (`-2,870`).
2. **Track #3 (`64f494c`):** Added `--verify-interface` to `verify_public.py`; fixed `StoreKit`, `SwiftUICore`, and `SwiftUI` → `194/194 PASS (0 emit fail, 0 import fail)` on Xcode 27.3.
3. **Track #4 (`fe2bc3d`):** Expanded private regression suite `9 → 14` targets (`CoreMLOdie`, `FeatureFlags`, `MLModelAsset`, `CoreMotionFDNML`, `MediaControl`, all `0` stubs); reduced public shims `20,290 → 20,217` (`-73`; `17,224` across 184 curated).
4. **Track #5 (`e7b67fa`):** Split `main.swift` (`3,426 → 261` lines) into `TBDSymbolLoader.swift`, `ImportResolver.swift`, `ObjCBridge.swift`, `PostProcess/PostProcessPipeline.swift`, and `PostProcess/MiscFrameworks.swift`; centralized shared constants in `Config.swift` and `verify_public.py` (byte-for-byte golden diffs verified).
5. **Xcode 27.1 CI parity (`da9117e`, `d4c2820`, `906a631`):** Fixed `HealthKit`, `FoundationModels`, and `SwiftUICore` on hosted `xcode-27`; added targeted `workflow_dispatch -f frameworks=...` support. Full CI runs `52228137673` (`workflow_dispatch`, 46m58s) and `52236557147` (`schedule`, 42m46s) both passed completely (`14/14` private + `184/184` curated public, `0` first-pass stubs, `16,948` shims).
6. **Build-stamp invalidation (`d8efd36`, `fb3a8cb`):** Added `.build_stamp.json` (SDK realpath, Swift version, generator SHA-256, TBD realpath/SHA-256) in `orchestrate.py` + `verify_public.py` so `LocalFrameworks/` rebuilds cleanly across Xcode upgrades.
7. **Sidecar self-align (`d77d4fa`):** Parsed `nm -m` linkage (`SymbolCompare.swift`) and emitted `<Module>Interface_selfalign.swift` (`SelfAlign.swift`), eliminating the remaining `21` first-pass stubs (`SwiftUI`, `AppKit`, `_MapKit_SwiftUI`) → **`194/194` at `0` stubs** (`20,230` shims).
8. **Batch 31 (`e82c2bd`):** Constrained-extension nested type routing + `AppIntents` associated-type paths reduced shims **`20,230 → 18,595` (`-1,635`)**.
9. **Temp cleanup & Batch 32 (`b509c47`, `ef68628`):** Default `work_root` cleanup + `--keep-temp` in `verify_public.py`; per-parameter protocol associated-type preservation + `@propertyWrapper` synthesis reduced shims **`18,595 → 17,956` (`-639`)**.
10. **Xcode 27.1 CI verification & `CURATED` promotion (`d8f67a8`):** Verified all 19 affected + candidate frameworks on `xcode-27` (`53300799832` 18/19 + `53303891842` `SwiftUI` PASS after `UserDefaultKeyedFeature` stub) and promoted `AppKit`, `SwiftUI`, and `_MapKit_SwiftUI` to `CURATED` (`184 → 187`, `17,956` shims).

---

Older status sections, bucket breakdowns and investigations are archived in [verify_public-history.md](verify_public-history.md).
