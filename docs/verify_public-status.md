# Plan: the remaining public SDK frameworks

## Latest status (2026-12-28, HEAD `906a631`)

All 5 follow-up tracks and Xcode 27.1 CI compatibility fixes are complete and green across both local Xcode 27.3 and hosted GitHub Actions `xcode-27` (Xcode 27.1):

- **Unit tests:** `131/131 PASS` (`swift test --package-path SwiftInterfaceGen`).
- **Private regression (`run_regression_tests.py`):** `14/14 PASS`, `0` total first-pass stubs (without `--self-align`).
- **Public SDK curated (`verify_public.py`):** `184/184 PASS`, `0` first-pass stubs, `0` final missing (`17,224` `@_silgen_name` shims, `99.8%` type / `98.4%` member on Xcode 27.3; `16,948` shims, `99.8%` type / `98.6%` member on Xcode 27.1 CI).
- **Public SDK all (`--all --verify-interface`, Xcode 27.3):** `194/194 PASS`, `191/194` at `0` first-pass stubs (`21` total across `AppKit`, `SwiftUI`, `_MapKit_SwiftUI`), `20,217` shims, `194/194` `.swiftinterface` emit + client `import` PASS.

### Wins since `b4bc76c`

1. **Batches 28–30 (`7b41d16`):** Reduced `@_silgen_name` shims across `--all` from `23,160 → 20,290` (`-2,870`).
2. **Track #3 (`64f494c`):** Added `--verify-interface` to `verify_public.py`; fixed `StoreKit`, `SwiftUICore`, and `SwiftUI` → `194/194 PASS (0 emit fail, 0 import fail)` on Xcode 27.3.
3. **Track #4 (`fe2bc3d`):** Expanded private regression suite `9 → 14` targets (`CoreMLOdie`, `FeatureFlags`, `MLModelAsset`, `CoreMotionFDNML`, `MediaControl`, all `0` stubs); reduced public shims `20,290 → 20,217` (`-73`; `17,224` across 184 curated).
4. **Track #5 (`e7b67fa`):** Split `main.swift` (`3,426 → 261` lines) into `TBDSymbolLoader.swift`, `ImportResolver.swift`, `ObjCBridge.swift`, `PostProcess/PostProcessPipeline.swift`, and `PostProcess/MiscFrameworks.swift`; centralized shared constants in `Config.swift` and `verify_public.py` (byte-for-byte golden diffs verified).
5. **Xcode 27.1 CI parity (`da9117e`, `d4c2820`, `906a631`):** Fixed `HealthKit`, `FoundationModels`, and `SwiftUICore` on hosted `xcode-27`; added targeted `workflow_dispatch -f frameworks=...` support. Full CI runs `52228137673` (`workflow_dispatch`, 46m58s) and `52236557147` (`schedule`, 42m46s) both passed completely (`14/14` private + `184/184` curated public, `0` first-pass stubs, `16,948` shims).

---

Older status sections, bucket breakdowns and investigations are archived in [verify_public-history.md](verify_public-history.md).
