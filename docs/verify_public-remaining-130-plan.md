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

## Previous status (2026-12-26, HEAD `b4bc76c`)

**194/194 public frameworks PASS, 0 with missing symbols, 0 errors** (100% of the macOS 27.3
SDK). Curated suite: **184/184 PASS, 0 total first-pass stubs, 0 total final missing**
(`Avg type coverage: 99.8%`, `Avg member coverage: 98.4%`) — up from `151/151` (`291` stubs,
`97.5%` / `96.6%`) at `0b533b3`. Full `--all` sweep: **194/194 PASS, 0 with missing symbols,
0 total final missing** (`Total first-pass stubs: 21`, down from `18,630` — **191/194
frameworks at 0 stubs**, `Avg type coverage: 99.8%`, `Avg member coverage: 98.4%`). Private
regression suite: **9/9 PASS** (`0` total first-pass stubs). Unit tests: **116/116 PASS** (up
from `115/115` and `111/111`).

*(10 additional passing frameworks remain excluded from `CURATED`: 6 vacuous 0-TBD-symbol
overlays — `CoreAI`, `FoundationModelsCore`, `_CoreData_CloudKit`, `_FoundationModels_SwiftUI`,
`_SwiftData_CoreData`, `_UserNotifications_AppIntents` — 1 minimal 2-symbol overlay —
`_DataDetection_SwiftUI` (0 stubs) — and 3 confirmed single-TU compiler/linker-floor frameworks
accounting for all `21` remaining first-pass stubs: `_MapKit_SwiftUI` (`1` local `[t]` `TW`
witness), `SwiftUI` (`18` local `[t]` symbols: 12 `TW` witnesses + 6 `fA` default args), and
`AppKit` (`2` `_OBJC_CLASS_$_NSColor`/`NSFont` from `-import-underlying-module`).)*

### Wins since `0b533b3` (Batches 24–27, `18,630 → 21` total stubs, `151 → 184` curated at 0 stubs, `99.8% / 98.4%` coverage)

1. **Batch 24 (`808bb8e`, `156/156` curated at 0 stubs, `184/194` total at 0):** Preserved
   embedded `>=5`-digit identifiers in `String.stripLongNumbers()` (`ISO18013MobileDocument*`);
   recovered `HealthKit` macOS 27.3 SDK-delta stubs (bridge types, opaque `SleepMetrics`
   providers, `Write`/`Mutate`/`QueryById` generic constraints & `Tn` descriptors, and
   `Coherence`/`HealthUtilities` extensions); added `// @stub-kind:` support in
   `verify_public.py` and `SymbolCompare.buildStubSource()`; recovered 36 small-stub items
   (`SuggestedActions`, `CompositorServices`, `_DeviceActivity_SwiftUI`, `TelephonyMessagingKit`,
   and `BackgroundAssets` all → `0` stubs and promoted `151 → 156`, plus `_AppIntents_AppKit`
   `3 → 1`); and fixed `SelfAlign.swift` to run `annotateMacOSUnavailableDeclarations` on its
   temp compile and use `buildStubSource()`, clearing the remaining 50 curated stubs and
   dropping total stubs `18,630 → 13,222`.
2. **Batch 25 (`743b4fd`, `191/194` total at 0 stubs, `13,222 → 21`):** Extended
   `SymbolCompare.extractMissingModules()` to parse `missing required module(s):` and
   `module 'X' is an implementation detail of` errors; passed `rawCode` from `main.swift` to
   `selfAlignInterface()` and unioned resolved imports so `SwiftUI` retains `import Spatial`
   after `SPPose3D → Pose3D`; added `AppKit`/`Foundation` to `-import-underlying-module`
   precedence; and proactively pre-stubbed private/`IMPLEMENTATION_DETAIL_FOR` imports
   (`AppIntents`, `Foundation`, `RealityFoundation`, `FinanceKit`, `_USDKit_RealityKit`,
   `RealityKit`, and `FoundationModels` all → `0`; `AppKit` `2,155 → 2`; `SwiftUI`
   `1,094 → 18`).
3. **Batch 26 (`6f7e38c`, `184/184` curated at 0 stubs):** Promoted all 28 real newly zero-stub
   frameworks into `CURATED`.
4. **Batch 27 (`b4bc76c`, `99.8%` type / `98.4%` member coverage):** Fixed `verify_public.py`'s
   `type_pattern` regex to allow leading `final` (`final public class`) and exclude
   `class func`/`var`/`let`/`subscript`; registered `View` in
   `getFrameworkDefinedTypes(module: "SwiftUI")` and allowed plain non-operator extension methods
   on `SwiftUI.{View,WidgetConfiguration,ControlWidgetConfiguration}` in Phase 2 (`WidgetKit`
   member coverage `60% → 100%`, `@_silgen_name` shims `874 → 693`); stripped shadowed
   `Translation.TranslationSession → TranslationSession` in `main.swift`; and added
   `testSwiftUIViewDefinedInFramework()`.

---

## Previous status (2026-12-25, HEAD `0b533b3`)

**194/194 public frameworks PASS, 0 with missing symbols, 0 errors** (100% of the macOS 27.3
SDK; up from 183/192 on 2026-12-15 and 62/130 when this plan was written). Curated suite:
**151/151 PASS**, **0 total final missing** (`291` total first-pass stubs from 3 macOS 27.3
SDK deltas: `HealthKit` 206, `IdentityDocumentServices` 71, `_MediaIntents_AppIntents` 14).
Full `--all` sweep: **194/194 PASS**, **0 with missing symbols**, **0 total final missing**
(`Total first-pass stubs: 18,630`, `Avg type coverage: 97.5%`, `Avg member coverage: 96.4%`).
Private regression suite: **9/9 PASS** (`0` total first-pass stubs). Unit tests: **111/111 PASS**
(up from 103/103 on 2026-12-15 and 52/52 originally).

*(43 additional passing frameworks remain excluded from `CURATED`: 6 vacuous 0-TBD-symbol
overlays — `CoreAI`, `FoundationModelsCore`, `_CoreData_CloudKit`, `_FoundationModels_SwiftUI`,
`_SwiftData_CoreData`, `_UserNotifications_AppIntents` — 1 tiny 2-symbol overlay —
`_DataDetection_SwiftUI` (0 stubs) — and 36 frameworks that compile with
`first_pass_stubs > 0`.)*

### Wins since `647123d` (Batches 17–23 + AuthenticationServices, `183/192 → 194/194 PASS`, `150 → 151` curated)

1. **Batch 17 (`3752488`, 186/194 PASS, 151 curated):** Fixed `CreateMLComponents` (5,165 syms,
   0 stubs, 100.0%/100.0%, promoted to `CURATED`) and `PaperKit` (7,789 syms, 1,850 stubs,
   100.0%/100.0%).
2. **AuthenticationServices (`a301d61`, 187/194 PASS, 151 curated):** Fixed
   `NS_REFINED_FOR_SWIFT` `__C` merge (2,497 syms, 78 stubs, 100.0%/98.9%).
3. **Batch 18 (`9ffa462`, 189/194 PASS, 151 curated):** Fixed `RealityFoundation` (21,152 syms,
   1,095 stubs, 99.1%/98.8%) and `RealityKit` (867 syms, 152 stubs, 100.0%/100.0%).
4. **Batch 19 (`5b75ba0`, 190/194 PASS, 151 curated):** Fixed `AppKit` (5,333 syms, 2,155 stubs,
   98.4%/100.0%).
5. **Batch 20 (`4ea8b11`, 191/194 PASS, 151 curated):** Fixed `Foundation` (13,360 syms,
   1,641 stubs, 99.5%/99.7%) — enabled Foundation Phase 1, fixed `__StdlibExt_`
   collisions/path resolution, added `"Darwin"` to `SYSTEM_MODULES`, and added
   `PostProcess/Foundation.swift`.
6. **Batch 21 (`9961c0a`, 192/194 PASS, 151 curated):** Fixed `SwiftUI` (21,194 syms,
   1,094 stubs, 99.8%/99.2%) — added `TypeNode.placeholderAlphabet` /
   `genericPlaceholder(at:)` (fixing `SwiftUICore` >10-generic SIGTRAP), expanded
   `protocolSPIStubs`, and added `PostProcess/SwiftUI.swift`.
7. **Batch 22 (`10c1043`, 193/194 PASS, 151 curated):** Fixed `AppIntents` (18,963 syms,
   6,154 stubs, 99.2%/100.0%) — extended `Model.swift` generic placeholders to
   `A1..Z1`/`A2..Z2` (while keeping method-body erasure scoped to `A1..G1`/`A2..G2`), and
   added `PostProcess/AppIntents.swift`.
8. **Batch 23 (`0b533b3`, 194/194 PASS, 151 curated):** Fixed `SwiftUICore` (171 syms,
   167 stubs, 96.7%/87.9%) — added idempotent `PostProcess/SwiftUICore.swift` (0 shared
   `Parser.swift`/`Model.swift` changes).

### Post-194/194 follow-up options

1. **Clear the 3 curated macOS 27.3 SDK-delta stub counts:** Eliminate the `291` first-pass
   stubs on `HealthKit` (206), `IdentityDocumentServices` (71), and `_MediaIntents_AppIntents`
   (14) to return `CURATED` to `0` total first-pass stubs.
2. **Drive small-stub uncurated frameworks to 0 stubs for `CURATED` promotion:** Start with the
   11 frameworks at `1–18` stubs — `_MapKit_SwiftUI` (1), `_AppIntents_AppKit` (3),
   `SuggestedActions` (3), `CompositorServices` (5), `_DeviceActivity_SwiftUI` (6),
   `TelephonyMessagingKit` (8), `BackgroundAssets` (12), `DeviceActivity` (14), `MapKit` (14),
   `SensorKit` (17), and `_AuthenticationServices_SwiftUI` (18).

---

## Previous status (2026-12-15, HEAD `647123d`)

**192 public frameworks, 183 PASS, 9 ERROR** (up from 101/91 on 2026-12-13, and 62/130 when
this plan was written). Curated suite: **150/150 PASS** (up from 96/96), **0 total first-pass
stubs**, **0 total final missing** (`Avg type coverage: 96.9%`, `Avg member coverage: 96.8%`).
Full `--all` sweep: **183/192 PASS**, **0 with missing symbols**, **0 total final missing**
(`Total first-pass stubs: 4,037`, `Avg type coverage: 97.4%`, `Avg member coverage: 96.4%`).
Private regression suite: **9/9 PASS** (`0` total first-pass stubs). Unit tests: **103/103 PASS**
(up from 52/52).

*(33 additional passing frameworks remain excluded from `CURATED` to preserve its 0-stub,
non-vacuous invariant: 5 vacuous 0-TBD-symbol overlays — `CoreAI`, `_CoreData_CloudKit`,
`_FoundationModels_SwiftUI`, `_SwiftData_CoreData`, `_UserNotifications_AppIntents` — and 28
frameworks that compile with `first_pass_stubs > 0`, led by `WidgetKit` (874),
`GroupActivities` (801), `FinanceKit` (481), `_USDKit_RealityKit` (378), `FinanceKitUI` (279),
`_GroupActivities_AppKit` (217), `CloudKit` (204), `_StoreKit_SwiftUI` (146), `ActivityKit` (130),
`AuthenticationServices` (85), `_FinanceKit_AppIntents` (78), and `FoundationModels` (69), plus
16 smaller ones with 1–53 stubs.)*

### Wins since `02a6c34` (Batches 4–16, +82 PASS overall, +54 in `CURATED`: 96 → 150)

1. **Batch 4 (`a268549`, 110/192 PASS, 105 curated):** Generalized `AttributedStringKey`,
   `Transferable`, and `associatedtype` synthesis plus Clang SPI detection.
2. **Batch 5 (`06e7cab`, 127/192 PASS, 117 curated):** Added referenced SPI stubbing,
   `associatedtype`/`Result`/`Tool` bound propagation, and `Task` `Sendable` inference.
3. **Batch 6 (`0917753`, 140/192 PASS, 129 curated):** Added `AppIntents`/`Transferable`/
   `AppExtensionScene` synthesis, circular-import guard, generic prefix/postfix handling, and
   `NS*` Clang SPI stubs.
4. **Batch 7 (`cf37ce1`, 149/192 PASS, 134 curated):** Added `@available(macOS, unavailable)`
   annotation, `Span` `~Escapable`/`@_lifetime` support, and `NSManagedObject`/`Hashable` bounds.
5. **Batch 8 (`89917eb`, 159/192 PASS, 137 curated):** Fixed 10 additional public frameworks
   (+3 promoted to `CURATED`).
6. **Batch 9 (`17ecf37`, 166/192 PASS, 141 curated):** Fixed 7 additional public frameworks
   (+4 promoted to `CURATED`).
7. **Batch 10 (`d12e5a6`, 170/192 PASS, 143 curated):** Fixed `CoreVideo`,
   `SensitiveContentAnalysis`, `TelephonyMessagingKit`, and `_MapKit_SwiftUI`.
8. **Batch 11 (`eea0b15`, 176/192 PASS, 146 curated):** Fixed `MusicUnderstanding`, `ImageIO`,
   `ManagedSettings`, `FinanceKitUI`, `_StoreKit_SwiftUI`, and `FoundationModels`.
9. **Batch 12 (`78d371d`, 178/192 PASS, 147 curated):** Fixed `MusicKit` (17,558 syms, 0 stubs,
   promoted to `CURATED`) and `FinanceKit` (32,210 syms, 481 stubs).
10. **Batch 13 (`69965c8`, 179/192 PASS, 147 curated):** Fixed `GroupActivities` (6,207 syms,
    801 stubs) — `TopicCatchupError: Swift.Error`, `Swift.Actor` alphabetical phase-ordering,
    class init bound propagation, qualified retroactive lookup, and stored-property init stubs.
11. **Batch 14 (`40e1630`, 181/192 PASS, 149 curated):** Fixed `CoreGraphics` (488 syms, 0 stubs)
    and `CoreMedia` (992 syms, 0 stubs), both promoted to `CURATED` — `-import-underlying-module`
    overlay compilation, `SetAlgebra`/`_ObjectiveCBridgeable` synthesis, and `CMTime: Equatable`
    ordering.
12. **Batch 15 (`8ed2974`, 182/192 PASS, 150 curated):** Fixed `USDKit` (16,060 syms, 0 stubs,
    100.0%/100.0%, promoted to `CURATED`) — dotted nested protocol witnesses, `SIMDScalar`
    `_SIMDStorage`, ambiguous literal/stride overloads, `IteratorProtocol` → `Swift.Sequence`,
    and `Spatial` transforms.
13. **Batch 16 (`647123d`, 183/192 PASS, 150 curated):** Fixed `WidgetKit` (4,799 syms, 874 stubs) —
    placeholders `H`/`I`/`J`, `open class` for generic SPI `where`-constraint stubs
    (`AppIntents__EntityDeferredPropertyValue`, etc.), `WidgetConfiguration`/
    `ControlWidgetConfiguration`/`ControlWidgetTemplate` `body: Never` + `@MainActor`
    `nonisolated` `async` protocol witnesses, `P.Index` → `Swift.Collection`, `NSObject`
    redundant `Equatable`/`Hashable` stripping, `Comparable` class `==`, private `Intents`
    (`INAppIntent`) stubbing, and `__C` protocol `where`-constraint detection (`CHSWidgetPersonality`).

### Remaining 9-framework breakdown (`647123d` `--all` sweep)

| Tier | Framework | TBD syms | Error lines | Primary blockers |
|---|---|---:|---:|---|
| 1 | `CreateMLComponents` | 5,165 | 25 + signal 6 | `23x` protocol conformance, `2x` constraint errors, 1 swiftc crash |
| 1 | `PaperKit` | 7,789 | 272 | `246x` `'Ref' is not a member type of generic struct 'Coherence.Capsule<...>'`, `10x` conformance, `9x` lookup ambiguity, `6x` redeclaration, `1x` missing type |
| 1 | `RealityFoundation` | 21,148 | 159 | `100x` `cannot specialize non-generic type`, `21x` conformance, `14x` missing member type, `9x` missing type, `1x` `Resource` self-inheritance |
| 1 | `RealityKit` | 867 | 36 | `24x` `no type named <X> in module 'RealityKit'` (blocked by `RealityFoundation`'s `-public-module-name RealityKit`), `10x` missing type |
| 2 | `AppKit` | 5,304 | 188 | `139x` missing types, `19x` module-definition mismatches (bridge header vs SDK `AppKit`), `12x` conformance, `3x` `@objc` syntax |
| 2 | `Foundation` | 13,342 | bridge.m | Fails early compiling `FoundationInterface_bridge.m` before Swift typechecking |
| 3 | `SwiftUI` | 21,107 | 641 + signal 6 | `369x` missing types (`SwiftUICore`/private), `128x` conformance, `34x` member type, `24x` renamed, `21x` `#NoUsage`, `20x` non-protocol inheritance |
| 3 | `AppIntents` | 18,444 | 3,526 | `1,877x` invalid redeclarations (`AppIntentsTypeSupport`/macros/overloads), `1,095x` missing types, `246x` member type, `120x` `Never` static properties |
| 3 | `SwiftUICore` | 171 | 2,826 | `@_originallyDefinedIn(module: "SwiftUI")` surface: `1,526x` non-generic specialization, `749x` conformance, `397x` missing types, `37x` parameter packs |

### Next-steps roadmap (`183 → 192/192`)

1. **Tier 1 (Batches 17–19, `183 → 187/192`):** Target `CreateMLComponents` (smallest error surface), `PaperKit` (single `Coherence.Capsule.Ref` root cause accounts for 246/272 errors), and `RealityFoundation` + `RealityKit`.
2. **Tier 2 (Batches 20–21, `187 → 189/192`):** Fix overlay/bridge-header handling for `AppKit` and `Foundation`.
3. **Tier 3 (Batches 22–24, `189 → 192/192`):** Tackle `SwiftUI`, `AppIntents`, and `SwiftUICore`, plus optional first-pass stub reduction for the 28 passing-but-uncurated frameworks.

---

## Previous status (2026-12-13, HEAD `02a6c34`)

**192 public frameworks, 101 PASS, 91 ERROR** (up from 80/112 on 2026-12-11, and 62/130 when
this plan was written). Curated suite: **96/96 PASS** (up from 75/75), **0 total first-pass
stubs**, **0 total final missing** (`Avg type coverage: 95.9%`, `Avg member coverage: 95.5%`).
Private regression suite: **9/9 PASS** (0 first-pass stubs). Unit tests: **52/52 PASS**.

*(Five additional passing 0-TBD-symbol overlays — `CoreAI`, `_CoreData_CloudKit`,
`_FoundationModels_SwiftUI`, `_SwiftData_CoreData`, `_UserNotifications_AppIntents` — remain
intentionally excluded from `CURATED` because they pass vacuously.)*

### Wins since `6d3db9b` (+21 frameworks in `CURATED`: 75 → 96)

1. **Batch 1 (`1fbbf1b` + `231c508`, +5 frameworks):**
   - `CoreAudioKit`, `DockKit`, `MatterSupport`, `_PassKit_SwiftUI`: extended
     `knownAPIFragments` (`AudioToolbox`, `Matter`, `Spatial`, `ModelIO`, `PassKit`,
     `CoreSpotlight`, `CoreData`, `MapKit`, `QuartzCore`, `CoreTelephony`, `AVFoundation`,
     `CoreGraphics`), added ObjC renames (`CMFormatDescriptionRef`, `SPRotation3D`/`SPVector3D`/
     `SPRotation3DFloat`/`SPPose3DFloat`/`SPPoint3DFloat`, `AVCaptureDeviceType`/
     `AVCaptureDevicePosition`), and added `"Spatial"` to `verify_public.py`'s `SYSTEM_MODULES`.
   - `ImmersiveMediaSupport` (2,666 syms, 6 → 0 first-pass stubs): added `class func`
     (`classDynamicMembers`), `get async` (`asyncGetterMembers`), `@MainActor` +
     `isolated deinit {}` (`hasIsolatedDeinit`), and `nonisolated` stdlib protocol witnesses
     (`Identifiable`, `CustomStringConvertible`, `CustomDebugStringConvertible`, `Hashable`,
     `Equatable`).
2. **Batch 2 (`364d55e`, +7 frameworks):**
   - `CoreHID` (3,728 syms, 100%/100%): `IOHID` → `IOKit.hid` fragment,
     `IOHIDUserDeviceRef` → `IOHIDUserDevice`, top-level framework lookup (`mod.split(".")[0]`)
     for submodule imports in `verify_public.py`, and `nonisolated` stdlib witnesses on `actor`s.
   - `MediaExtension`: skipped `//` comments in `scanReferencedTypes`, skipped dotted names in
     the undefined-type stub scan, added `NSNotificationName` to `systemTypes`.
   - `MediaIntelligence`: expanded `repeat ... <Param.` pack member accesses, qualified
     `Swift.Result<` when shadowed by nested `Result`.
   - `_FoundationModels_AppKit`, `_PermissionKit_SwiftUI`, `_SwiftData_SwiftUI`: added
     `Parser.externalTypeGenericInfo(module:typeName:)` reading real generic parameter names and
     `where` constraints from external SDK `.swiftinterface` files.
   - `_Translation_SwiftUI`: emitted bare `type.name` for `Translation` typealiases.
3. **Batch 3 (`825db03` + CI fix `02a6c34`, +9 frameworks):**
   - `DataDetection`: `NSDimension` → `Dimension` rename.
   - `WorkoutKit`: non-primitive enum raw types (e.g. `NSString`) emit explicit `: Hashable,
     RawRepresentable` + `public var rawValue` instead of placing the raw type in the sorted
     inheritance list.
   - `ShazamKit`, `VideoToolbox`: resolved flattened `stdlibTypeExtensions` paths in
     `markGenericRecursive` / `TypeNode.getGenericCount`, recorded stripped `__C.` nested
     generic paths, and guarded the bare `A`–`D` → `Any` replacement for generic `__C` nested
     types; also added `CFDictionaryRef`/`CFAllocatorRef` renames and `selfOwnedStubCandidates`.
   - `AudioToolbox`: excluded current-module-declared type names from `selfGuardedFragments` so
     `AVAudioChannelGroupSemantics` doesn't pull in `AVFoundation` → `AudioToolbox/AudioUnit.h`.
   - `IdentityLookup`, `CoreData`: auto-detected `NSManagedObject` subclasses (`#import
     <CoreData/CoreData.h>` + `override` on `init(entity:insertInto:)` and `NSObject` extension
     `init()`), and added cached `isDeclaredInOwnHeaders(_:)` for self-owned ClangImporter types
     declared in a framework's own `Headers/` (also unlocking `FileProvider` and
     `VideoSubscriberAccount` as bonuses).
   - Non-blocking advances: `\bPack` word-boundary + `replaceWordDot(defaultModule)` +
     `NSDataReadingOptions`/`URLSessionAuthChallengeDisposition` renames cleared all targeted
     errors in `BackgroundAssets` (now blocked only on private `ManagedBackgroundAssets`);
     existential composition parenthesizing + `\bPack` cleared all syntax errors in
     `SwiftUICore` (now blocked on `SwiftUICore` ↔ `AppKit` cycle); transitive private-dep
     resolution in `verify_public.py` cleared `FoundationModels`'s `missing required modules`
     (now blocked on `A.Element` / `Generable`).
   - CI fix (`02a6c34`): `TypeNode.isNoncopyablePropertyType(_:parser:)` suppresses `get async`
     on `~Copyable` property types (e.g. `CoreAIRuntime`'s `CVMutablePixelBuffer?`).

### Fresh 91-error bucket breakdown (`public_fw_baseline.json` at `02a6c34`)

| Bucket | Count | Examples |
|---|---:|---|
| `no type named 'X' in module 'Y'` | 30 | `_AppIntents_AppKit` (8), `_PermissionKit_AppKit` (14), `_Photos_AppIntents` (26), `_PhotosUI_WidgetKit` (31), `_SharedWithYou_AppIntents` (32), `BackgroundAssets` (352) |
| `cannot find type 'X' in scope` | 20 | `MediaToolbox` (59), `CompositorServices` (146), `_RealityKit_ComputeGraph` (155), `QuickLookThumbnailing` (181), `SharedWithYou` (222) |
| `type 'X' does not conform to protocol 'Y'` | 16 | `_Vision_FoundationModels` (74), `ExtensionKit` (245), `LinkPresentation` (306), `AppIntentsTypeSupport` (344), `Accessibility` (348) |
| Long tail | 9 | `_MapKit_SwiftUI` (788), `PencilKit` (1302), `MusicUnderstanding` (1828), `ActivityKit` (2438), `FoundationModels` (4089) |
| `circular dependency between modules` | 5 | `RelevanceKit` (71), `SwiftUICore` (171), `CoreTransferable` (225), `AVFAudio` (234), `DeveloperToolsSupport` (449) |
| `'X' is unavailable in macOS` | 5 | `_WebKit_SwiftUI` (95), `_AuthenticationServices_SwiftUI` (115), `_DeviceActivity_SwiftUI` (152), `FamilyControls` (724), `DeviceActivity` (1228) |
| Syntax errors | 4 | `ExtensionFoundation` (1434), `AppKit` (5304), `GroupActivities` (6207), `RealityFoundation` (21148) |
| `compile command failed due to signal 6` | 2 | `CreateMLComponents` (5165), `SwiftUI` (21107) |

### Suggested next steps (updated)

1. **Broader self-owned ClangImporter prefix/TBD detection (`cannot find type`, 20 frameworks):**
   Extend prefix discovery beyond camel-case initials (e.g. scanning `.tbd` / `Headers/` ObjC
   prefixes) to target `QuickLookThumbnailing` (`QL*`), `Cinematic` (`CN*`), `StickerKit`
   (`STK*`), `PhotosUI` (`PH*`), `PencilKit` (`PK*`), `WebKit` (`WK*`),
   `SensitiveContentAnalysis` (`SC*`), and `MediaToolbox` (`Fig*`).
2. **Stubbing types from unbuildable private modules (`no type named X in module Y`, 30 frameworks):**
   Route unbuildable private imports in `verify_public.py` (such as
   `ManagedBackgroundAssets`, `AssistantActionSuggestion`, `UIIntelligenceSupport`,
   `GeoServices`, `ChronoServices`, `Coherence`, `CloudCoreInternal`, `CopresenceCore`)
   through `--generate-stubs` instead of empty stub frameworks.
3. **Dedicated-session refactors:**
   - `CoreGraphics` / `CoreVideo` / `CoreMedia` / `ImageIO` self-generation (`defaultModule` threading).
   - Protocol conformance synthesis (16 frameworks) & platform-availability filtering (5 frameworks).
   - Compiler crash reduced repros (`CreateMLComponents`, `SwiftUI`) and large ecosystems (`AppIntents`, `RealityKit`, `FinanceKit`).

---

## Previous status (2026-12-11, HEAD `6d3db9b`)

**192 public frameworks, 80 PASS, 112 ERROR** (was 62/130 when this plan was written, 74/118 at
the 2026-12-09 re-baseline below). Curated suite: **75/75** (was 57). Wins since 12-09:
`MediaPlayer`, `_Intents_TipKit` (import fragments `NSImage`→AppKit, `INIntent`→Intents),
`ColorSync`, `NetworkExtension` (self-owned alias), `DiskImageKit`, `_LocalAuthentication_SwiftUI`
(undeclared owner-prefixed stubs). Verified by a full sweep against the pre-change baseline: no
PASS→ERROR flips and no first-pass-stub changes.

Remaining error shapes (112): `cannot find type` ~34, `no type named X in module Y` ~26, `does not
conform to protocol` ~16, `unavailable in macOS` 5, circular dependency 4, syntax residuals 4+,
compiler crashes (signal 6) 2, long tail.

### Fixed this round: a framework's own undeclared ObjC/C types (bucket 1b, self-owned subset)

An undeclared `__C` type (no declaration in the TBD, only seen inside another symbol's signature)
got a `__C_X` stub struct, but the bare `X` used by the rest of the generated code stayed
unresolved; only HealthKit had the bare-name alias. Now generalized (`Parser.isSelfOwnedObjCTypeName`
+ `selfOwnedAliasCandidates`, emitted in `main.swift`). Two guards were each found by a regression
run and are both required:

1. **Ownership rule uses the FULL initials, never a prefix of them.** First attempt accepted any
   prefix of the module's camel-case initials; `MetalPerformanceShadersGraph` ("MPSG") then claimed
   `MPS…`, which belongs to the real `MetalPerformanceShaders` framework, shadowing real types.
   Accepted prefixes are now: the module name (`ColorSyncProfileRef`), the full initials
   (`VT`, `NE`, `LA`), and the initials minus a trailing "Kit" word (`DiskImageKit` → `DI`).
2. **The alias is skipped when the ObjC bridge header already declares the name.** The bridge
   header carries hand-written per-framework declarations (e.g. `@interface MPSGraphNDXRuntime`),
   which already make the bare name resolve to a real ObjC class. Aliasing it replaced that class
   with an empty struct (+37 first-pass stubs on MPSGraph). The decision therefore lives in
   `main()` after `writeObjcBridgeFiles`, not in the parser.

A header-based test ("is the type in the framework's own headers?") does NOT distinguish these
cases: all of `MPSGraphExecutable`, `ColorSyncProfileRef`, `NEProviderStopReason` and
`VTRAWProcessingSessionRef` appear in their own headers.

### Fixed this round (2): the stub scan was silenced by a blanket system-module answer

Why `LAAuthenticator` / `DIImageHandle` never got any declaration: the "referenced but undefined
type" scan treats a type as defined if `isTypeDefinedInFramework(module:ns, ...)` is true for any
module the framework references, and that function returns `true` unconditionally for a fixed list
of system modules (Foundation, Dispatch, Metal, ...). Foundation is referenced almost everywhere,
so in practice no undefined type was ever stubbed. The shortcut is load-bearing (real Foundation
types can't be checked through their Swift interface), so it stays; it is skipped only for a type
that meets ALL of (`Parser.isUndeclaredOwnerPrefixedType`):

1. carries the owning framework's prefix (module name / full initials / initials minus "Kit");
2. is declared nowhere in the owner framework (headers, `.tbd`, `.swiftinterface` grep);
3. appears as `__C.<Name>` in some demangled symbol (`clangReferencedTypeNames`), i.e. was imported
   through ClangImporter.

Condition 3 exists because of a near-miss: without it `HealthKit`'s native `HKWorkoutMetricsDelegate`
(declared later by `postProcess`) got a second, ambiguous declaration and HealthKit flipped
PASS→ERROR. A node-in-`defaultModule` guard and a literal `So<len><name>` mangled-name match were
both tried first and both wrong: the former misses it, the latter can't see names Swift
word-substitutes (`DIImageHandle` is `So07DIImageE0C`). Matching the demangled text is robust.

Also: the self-owned bare-name alias no longer applies to overlay modules (`_X_Y`). Their owner is a
real imported framework, and the alias shadowed `LocalAuthentication.LAContext`.
`QuickLookThumbnailing` (`QLInlinePreviewMode`) is not claimed: its initials are `QLT`, not `QL`.

**Tooling gap found and fixed:** `verify_public.py --compare-baseline` only compared stub-count
deltas. A framework going from PASS to a compile ERROR has `-1` on both sides, so it printed "No
regressions" while HealthKit had flipped. It now reports `was PASS, now fails`. Earlier sweeps in
this doc were re-checked with an independent PASS→ERROR diff and showed no such flips.

### Fixed this round (3): four demangler-artifact syntax bugs (no framework flipped on its own)

Each emitted invalid Swift; fixing them moved the first error of the affected frameworks but none
reached PASS, because each has deeper problems (below). All have unit tests (30 -> 45 tests).

1. **`any AsyncSequence<...>` erasure** (CloudKit): `asyncSequenceGenericRegex` was
   `any (Swift\.)?AsyncSequence<[^>]+>`, which stops at the FIRST `>`, so a nested generic argument
   left `any AsyncSequence, Self.Failure == E>` behind. Now `Parser.eraseAsyncSequenceGenerics`,
   a depth-aware scan that ignores the `>` of `->`. (The generics are still erased, as before.)
2. **`(extensionType:` parameter label** (ExtensionFoundation): `replaceExtensionParensWithAny`
   matched `(extension` with no word boundary, so a label starting with `extension` was taken for
   the demangler's `(extension in M)` marker, dropping a parameter and adding a stray `)`. The next
   character must now not be an identifier character.
3. **`Synthesized.related decl 'e' for CKErrorCode`** (CloudKit): the demangler's text for the
   struct Clang synthesizes for an `NS_ERROR_ENUM`. By convention it is `XError` (`CKError`);
   `SwiftInterfaceGen.replaceSynthesizedErrorStructs`. Only names ending in `ErrorCode` are touched.
4. **Private discriminators** (GroupActivities): a file-private member demangles as
   `(name in _<32 hex>)` and was copied into the source as the property name.
   `stripPrivateDiscriminators` keeps the name; `dropDollarPrefixedMembers` removes single-line
   `var $name` declarations (a property wrapper's projected value; the `$` prefix is reserved and
   the real wrapped property is declared separately).

Debugging note for the next syntax bug: calling `Parser.simplifyType` from a scratch unit test on
the exact demangled string, then bisecting the input, found all four in minutes; reading the
pass pipeline did not.

What each of these frameworks is blocked on now:

- **CloudKit**: private `CloudCoreInternal` module types (`SessionID`, `AnySessionAcquiredInfo`,
  `PropertyDescribable`, ...), `APSConnection`, a missing `CKError` declaration (CloudKit's own
  overlay type), and `any Hashable.Type` in a protocol-constrained type.
- **ExtensionFoundation**: `LSApplicationRecord`, `LSExtensionPointRecord`, `RBSDomainAttribute`,
  `RBSProcessIdentity`, `NSExtension`, plus a separate `expected '(' in argument list`.
- **GroupActivities**: private `CopresenceCore` types (`PubSubTopic`, `Attachment`), `CKShare`
  forward-declared, `TUConversationActivitySessionContainer`, `SPPose3D`, `any Sendable.Type`.
- **`_GroupActivities_AppKit`**: `CPKPopover`.

Note: 7 frameworks already passed but were not in `CURATED`. Two have real symbols to check and
were added (`_AppIntents_HealthKit`, `_MediaPlayer_AppIntents`: 23 TBD symbols, 0 first-pass
stubs), taking the curated suite to 75. The other five (`CoreAI`, `_CoreData_CloudKit`,
`_FoundationModels_SwiftUI`, `_SwiftData_CoreData`, `_UserNotifications_AppIntents`) export 0 TBD
symbols, so they pass vacuously (type/member coverage is not even measured) and were left out on
purpose.

### Investigated and left alone

- **`SystemIntentValueConvertibleEntity` cluster** (`_Photos_AppIntents`, `_MediaIntents_AppIntents`,
  `_Contacts_AppIntents`, `_LinkPresentation_AppIntents`, `_GeoToolbox_AppIntents`): the real SDK
  interface has no `PHAssetEntity` at all, only `extension PHAsset: _SystemIntentValue`. The generator
  reconstructs an internal type from exported symbols, names a protocol absent from `AppIntents`'
  public interface, and also needs `InstanceDisplayRepresentable`/`Transferable` witnesses. Same
  `AppIntents` machinery gap as bucket 2; not a table fix.
- **`VideoToolbox`** (got past `VTRAWProcessingSessionRef`): now `cannot specialize non-generic type
  'VTRAWProcessingSessionRef.Parameter.Values'`, a generic nested type under an extended C type.
- **`DiskImageKit`**: fixed (see above), now PASS.
- **`MediaToolbox`**: `Fig…` types don't share a prefix with the module name, so the ownership rule
  can't claim them.
- **`SharedWithYou`**: `CKContainerSetupInfo` import added, but the type is private to CloudKit.
- **`QuickLookThumbnailing`** (`QLInlinePreviewMode`): same mechanism as the fixed cases, but its
  initials are `QLT` so the `QL` prefix isn't claimed. `_LocalAuthentication_SwiftUI` is fixed.
- **Bucket 6** (5 platform-unavailable frameworks) and **CoreGraphics/CoreVideo/CoreMedia
  self-generation**: unchanged, see the sections below.

### Suggested next steps

1. Private-module type gaps are now the dominant blocker across CloudKit, GroupActivities and
   ExtensionFoundation (`CloudCoreInternal`, `CopresenceCore`, `LS*`/`RBS*`): a shared way to stub
   types of private modules that are imported but not buildable would unlock several at once.
2. `VideoToolbox`'s generic nested type under an extended C type, and `QuickLookThumbnailing`
   (needs a better ownership signal than initials).
3. The two compiler crashes (`SwiftUI`, `CreateMLComponents`) need a reduced repro first.
4. The `AppIntents` family and bucket 6 are dedicated-session work.

## Status update (2026-12-09, re-baselined at HEAD after commit 9d1426e)

The original "130 remaining" snapshot below is stale -- several commits landed fixes for
buckets 1a, 2, 5, 7, and 9 without this doc being updated alongside them (`1d56b2d`, `5389667`,
`9e21deb`, `79231e3`, `182cc20`, `82fde59`, `0242e24`, `70f9eed`, `5ca53f7`, `ea25641`). A fresh
`python3 verify_public.py --all --jobs 6 --baseline` run now shows:

**192 total public frameworks discovered, 74 PASS, 118 ERROR** (curated suite separately grew
from 57 to 68 over the same period). Fresh bucket breakdown (normalized by error-message shape):

| Bucket | Count (was) | Notes |
|---|---|---|
| `cannot find type 'X' in scope` | 39 (41) | Barely moved -- see correction below |
| `no type named 'X' in module 'Y'` | 25 (12) | Grew: AppIntents/RealityKit-family frameworks that got past bucket 2's import fix hit deeper issues here, as bucket 2's note predicted |
| `type 'X' does not conform to protocol 'Y'` | 15 (13) | Case-by-case, unchanged in kind |
| `'X' is unavailable in macOS` | 5 (5) | Untouched -- still needs the one shared investigation bucket 6 describes |
| `circular dependency between modules` | 4 (4) | Unchanged, still permanently out of scope |
| `'X' is unavailable: ... forward-declared ...` | 3 (new) | Not seen in original sweep; needs its own triage |
| `compile command failed due to signal 6` | 2 (new) | **Compiler crashes**, not diagnostics -- `CreateMLComponents` (5165 syms), `SwiftUI` (21107 syms). Different class of problem than every other bucket; needs `-v`/reduced-repro investigation before any code fix is attempted |
| `consecutive declarations ... must be separated` / `expected 'X' separator` | 4 (new) | Likely a residual case of the same bare-signature-collapse family bucket 7 fixed, surfacing in a different shape; worth checking before treating as a new bug |
| `'X' has been renamed to 'Y'` | 2 (7) | Bucket 5 fix landed (`1d56b2d`) for the other 5; `WebKit` (NSURLResponse) and `_CoreSpotlight_FoundationModels` (dotted-nested rename) are the documented deeper leftovers |
| Long tail (1 each) | ~18 | Same shape as before, individual triage |

**Correction to bucket 1a below**: its "expected yield: ~5 frameworks" did not materialize for
the frameworks it specifically named. Re-checked against the fresh baseline: `CoreGraphics`,
`CoreMedia`, `CoreVideo`, `ColorSync`, `ImageIO` **still fail on the exact same error** (e.g.
`CoreGraphics` still says `cannot find type 'CGColorSpace' in scope`) even though the
self-import-exclusion fix (`0242e24`) landed and is working correctly (verified: these frameworks'
generated interfaces no longer contain a no-op self-import). The self-import was real but
cosmetic -- removing it couldn't have fixed these cases because the actual problem is bucket
1b's mechanism, not 1a's: these are self-owned ObjC/C types with no Swift-visible ABI symbol in
the framework's own `.tbd`, the same gap the `systemTypes` table (`Parser.swift`) already patches
for a different, smaller list of types. They should be re-triaged under bucket 1b, not 1a.

Priority order is otherwise still valid; re-run `--all --baseline` after each change as before.

## Bucket 1b investigation: CoreGraphics/CoreVideo/CoreMedia self-generation (attempted, reverted)

Root-caused why `CGColorSpace`/`CVAttachmentMode`/`CMSampleBuffer` fail specifically when
CoreGraphics/CoreVideo/CoreMedia generate **themselves** (not when some other framework
references them -- that path works correctly today). `SystemTypesSet.contains` (`Parser.swift`)
treats any `CG`/`CV`/`CM`-prefixed identifier as "a real system type, reachable via import" --
true when a *different* framework references it, but false for the owning framework itself
(there's no self-import, so the reference is never backed by any declaration). Confirmed via the
generated `CoreGraphicsInterface.swift`: no `CGColorSpace` struct/class is ever emitted, only a
`typealias __C_CGColorSpaceRef = CGColorSpace` pointing at a name nothing defines.

This turned out to be guarded by **two independent code paths**, not one:
1. The "referenced but undefined types" stub-scan (~Parser.swift:3538) -- the one that *should*
   fall through to generating a local stub struct, gated on `systemTypes.contains(type)`.
2. The Phase 4 flattening pass for `__C` module nested types (~Parser.swift:3470), which
   separately calls `isTypeDefinedInFramework(module: "__C", typeName:)` -- which for `__C` just
   re-delegates to the same `systemTypes.contains` check (`Parser.swift:2768-2769`), with the
   same blind spot.

Worse: (1) never even gets a chance to run for types like `CGColorSpaceRef`, because a third OR
clause (`modules["__C"]?.nestedTypes[type] != nil`) short-circuits first -- this is a real ObjC
type the underlying Clang module genuinely knows about, so that check is true regardless of which
framework is asking.

A real fix needs all three gates to agree "is this actually resolvable *for this specific
defaultModule*", not just "is this generically a known system-ish name" -- and `systemTypes`/
`isTypeDefinedInFramework` are both used throughout the codebase by many currently-passing
frameworks' legitimate CoreGraphics/CoreVideo/CoreMedia imports, so a narrow patch to one call
site (tried, then reverted -- it was a no-op here because of the nestedTypes short-circuit above,
but a broader patch risks regressing those passing cases). CoreMedia additionally has more of the
same issue stacked underneath (`CMTimeRoundingMethod`, `CMTimebaseRef` hit the identical gap one
error at a time) plus an unrelated `CVBufferRef`-vs-`CVBuffer` rename collision once past those.

**Conclusion**: this is a standalone, multi-site refactor (make the self-vs-external distinction
a first-class parameter threaded through `systemTypes.contains`/`isTypeDefinedInFramework`/the
Phase 4 flattening loop), not a quick table addition like the rest of bucket 1b. Needs its own
dedicated session with the full 9/9 + 67/67 regression gate run after each of the three sites is
touched, not bundled with the smaller self-owned-type cases below. `ColorSync` (`ColorSyncProfileRef`)
and `ImageIO` (`CGImagePropertyOrientation`, which is actually ImageIO's *own* type incorrectly
assumed to be CoreGraphics's) are separate, smaller-looking issues in the same bucket but with
different root causes -- not yet investigated.

## Context

`verify_public.py`'s curated suite grew from 19 to 57 frameworks (see
`docs/verify_public-fix-plan.md` and `TODO.md`) after a full `--all` sweep found 38 more
frameworks already passing with zero code changes. That same sweep discovered `192` public
Swift frameworks total (those with both a `.tbd` and a real `.swiftinterface`); **62 pass, 130
error out** (all at first-pass *compile*, not link — a different, earlier-stage failure than
the "first-pass stub" problem `README.md`'s "Confirmed-unfixable stub categories" section
covers).

This doc categorizes those 130 by actual root cause (via `python3 verify_public.py --all
--jobs 6 --baseline`, then grouping `public_fw_baseline.json`'s `error` field by normalized
message shape) and proposes a priority order. **Nothing here has been implemented yet** — this
is a planning document for deciding what to tackle and in what order, mirroring
`docs/verify_public-fix-plan.md`'s original "smallest fw by TBD-symbol-count first" working
pattern.

## Bucket breakdown (130 total)

| Bucket | Count | Fixability |
|---|---|---|
| `cannot find type 'X' in scope` | 41 | Mixed — see split below |
| `module 'X' is an implementation detail of 'Y'; import 'Y' instead` | 14 | Easy, mechanical |
| `type 'X' does not conform to protocol 'Y'` | 13 | Case-by-case (same pattern as existing curated-suite fixes) |
| `no type named 'X' in module 'Y'` | 12 | Case-by-case |
| `'X' has been renamed to 'Y'` | 7 | Easy, mechanical |
| `'X' is unavailable in macOS` | 5 | Case-by-case (likely platform-availability filtering gap) |
| `expected 'func' keyword in instance method declaration` (syntax) | 5 | Needs one shared root-cause investigation |
| `circular dependency between modules 'X' and 'Y'` | 4 | **Structurally unfixable** — same class as the already-documented AVFAudio↔AVFoundation case |
| `'X' may only be used on parameters` (e.g. `__owned`) | 3 | Small, mechanical (attribute misplacement in generated signature) |
| Long tail (18 distinct one-off errors, 1-2 each) | ~26 | Needs individual triage |

### Bucket 1: `cannot find type 'X' in scope` (41) — the biggest bucket, splits into two real sub-causes

Dumped all 41 missing type names + framework. Two distinct mechanisms, confirmed by reading
`resolveImports()` (`main.swift`):

**1a. A real, findable bug — self-import.** `resolveImports()`'s `knownAPIFragments` table
(main.swift, ~line 397) maps type-name fragments to frameworks and does
`imports.formUnion(mapping.frameworks)` **without excluding `currentModule`** — unlike the
`selfGuardedFragments` table right below it, which explicitly checks
`currentModule != mapping.framework`. Confirmed concretely for `CoreGraphics`: its own
generated interface literally contains `import CoreGraphics` (a no-op self-import) because its
own code references `CGImage`/`CGRect`/etc., which are in `knownAPIFragments`'s `CoreGraphics`
entry with no self-guard. Affects at least `CoreGraphics` (`CGColorSpaceRef`), and likely
`CoreMedia` (`CMSampleBuffer`), `CoreVideo` (`CVAttachmentMode`), `ColorSync`
(`ColorSyncProfileRef`), `ImageIO` (`CGImagePropertyOrientation`) — every framework whose own
name matches one of `knownAPIFragments`' target frameworks while its own code trips one of that
same entry's fragments.

- **Fix**: exclude `currentModule` from the final `imports` set once, at the end of
  `resolveImports()` (a single safety net covering `knownAPIFragments`, future tables, and any
  path that could produce a self-import — simpler and more robust than patching each table's
  loop individually).
- **Risk**: very low — purely subtractive (removes an invalid self-import that could never have
  resolved anyway), verify via the standard 9/9 + 57/57 gate.
- **Expected yield**: ~5 frameworks confirmed, possibly a couple more once retested.

**1b. Missing type→framework entries, OR a genuinely self-owned C/ObjC type with no
Swift-visible ABI symbol.** For the rest, the missing type's naming-convention prefix usually
tells you which: types like `AVCaptureSession`, `HKWorkoutActivityType`, `MKMapItem`, `PKPass`,
`PHAsset`/`PHPhotoLibrary`, `SCNScene`, `SKScene`, `NSPersistentContainer`, `CALayer`, `CGColor`,
`AUAudioUnit`/`AudioComponentDescription` are **real cross-framework types with a real Swift
import available** — extend `knownAPIFragments` (or `selfGuardedFragments` if the mapping's own
target framework could ever equal `currentModule` for some other test) with an entry mapping
each fragment to its owning framework (`AVFoundation`, `HealthKit`, `MapKit`, `PassKit`,
`Photos`, `SceneKit`, `SpriteKit`, `CoreData`, `QuartzCore`, `CoreGraphics`, `AudioToolbox`
respectively).

But several others are **self-owned**: the type's prefix matches the very framework under test
(`DataDetection`→`DDScannerResult`, `DiskImageKit`→`DIImageHandle`, `StickerKit`→
`STKStickerEffectType`, `NetworkExtension`→`NEProviderStopReason`, `CompositorServices`→
`SPPose3D`, `Cinematic`→`CNCinematicCapability`, `VideoToolbox`→`VTRAWProcessingSessionRef`,
`VideoSubscriberAccount`→`VSUserAccountType`). Importing yourself can't fix these — the type is
a real ObjC/C declaration in the framework's own underlying Clang module that never got a
Swift-visible ABI symbol in the `.tbd` (so the generator never saw it and never rendered a
stub), the same underlying gap the existing `systemTypes` set (`Parser.swift`) already patches
for a different, smaller list of types. Fix: add these to that same table (or a sibling one) so
they get a local stub struct instead of an unresolved bare reference — same mechanism, more
entries.

A couple (`USDKit`→`A`, `_FoundationModels_AppKit`→`A`) are **not** import-related at all — a
bare `A` failing to resolve is a generic-placeholder rendering bug, unrelated to this bucket's
theme despite matching the same error regex. Needs separate, standalone investigation once
reached.

- **Recommended order**: fix 1a first (cheap, mechanical, unlocks retesting 1b's self-owned
  subset cleanly). Then triage 1b smallest-`tbd_symbols`-first, same convention as
  `docs/verify_public-fix-plan.md`.

### Bucket 2: implementation-detail imports (14) — easy, mechanical

Example: `RealityKit` generates `import RealityFoundation`, and Swift itself says: `module
'RealityFoundation' is an implementation detail of 'RealityKit'; import 'RealityKit' instead`.
The compiler's own diagnostic names the exact substitution needed. Two viable fixes:
1. **Static table** (`RealityFoundation`→`RealityKit`, `AppIntentsTypeSupport`→`AppIntents`,
   etc.) built from these 14 examples, checked wherever `resolveImports()` would emit an
   import — same shape as the existing rename tables.
2. **Self-healing retry** (more general, no per-framework table to maintain): on a first-pass
   compile failure matching this exact message shape, parse out `(underlying, umbrella)` from
   the diagnostic itself, substitute the import, and retry once — the same "read the compiler's
   own diagnostic and mechanically fix" philosophy `selfAlignInterface()` already uses for
   missing-symbol forging, and Part 1's stub-import-cycle retry already uses for cross-module
   cycles.

Option 2 is more work up front but generalizes to *any* future implementation-detail-import
error without another manual table entry — worth doing if this class of error turns out to
recur (it's already 14/130, likely to keep showing up as more frameworks are added later).

**Status: implemented (option 1, static table) — fixes the import, but 0/14 flip to full PASS.**
Added `SwiftInterfaceGen.implementationDetailUmbrellas` (`main.swift`), used in both
`resolveImports()` (substitutes the import) and `applyObjCAndFoundationRenames()` (rewrites
dotted-qualified references like `AppIntentsTypeSupport.SomeType` to `AppIntents.SomeType` —
fixing only the import statement leaves those literal qualifiers unresolvable). Confirmed
correct and non-regressing (9/9 + 61/61), but every one of the 14 frameworks has *further*,
deeper issues once this specific error is cleared: the `AppIntents`-family frameworks hit real
generic/protocol-conformance gaps inside `AppIntents` itself (`_IntentValue`,
`TransientAppEntityConvertibleIntentValue`, `SystemIntentValueConvertibleEntity` — `AppIntents`
is an 18510-symbol framework with substantial generic machinery our generator doesn't fully
reconstruct), and the `RealityKit`-family frameworks hit self-owned private C types
(`__ComponentTypeRef`, `REComponentClassPtr`, etc.) plus missing `NSEvent`/SwiftUI `Scene`
imports. Both `AppIntents` and `RealityKit` look like they'd need dedicated, substantial
future investigation sessions of their own (bucket 3/4-shaped work, at a much larger scale than
the smaller frameworks already fixed) — not a quick follow-on to this bucket.

### Bucket 3 & 4: conformance gaps (13) / no-type-in-module (12) — case-by-case

Same shape as every curated-suite fix already in `docs/verify_public-fix-plan.md`'s per-fix
detail sections (e.g. `GameController`'s `GCAxisElementName` not conforming to
`GCPhysicalInputElementTypedName`, `MapKit`'s `GeoServices.NavigationWaypoint` not found). No
shared root cause found across the bucket — each needs the same "demangle the real ABI, compare
against the real `.swiftinterface`, fix in `Parser.swift`/`Model.swift`" methodology as every
prior fix. Recommend tackling smallest-`tbd_symbols`-first within this bucket, not as a batch.

### Bucket 5: renamed types (7) — easy, mechanical

`WebKit`'s `NSURLResponse` has been renamed to `URLResponse` is the exact same pattern already
handled for `NSBundle`→`Bundle`, `NSURLSession`→`URLSession`, etc. in
`applyObjCAndFoundationRenames`/`applyFinalTypeRenamesAndCleanup` (`main.swift`, post the recent
`postProcess()` decomposition). Just add the 7 missing pairs to those existing rename tables —
same risk profile as the existing entries (verified via the standard 9/9 + 57/57 gate).

### Bucket 6: platform-unavailable (5) — investigated, NOT a quick fix (correcting the "likely one shared fix" guess)

All 5 (`DeviceActivity`, `FamilyControls`, `_AuthenticationServices_SwiftUI`,
`_DeviceActivity_SwiftUI`, `_WebKit_SwiftUI`) hit `'X' is unavailable in macOS`. Root cause
confirmed: the generator has **no platform-availability filtering at all** (it only ever emits a
single blanket `@available(macOS 10.15, iOS 13.0, watchOS 6.0, tvOS 13.0, *)` baseline on every
declaration — not a real per-type filter). These 5 frameworks reference real cross-framework types
that are genuinely `@available(macOS, unavailable)` in their owning framework (confirmed for two:
`WebKit.WebPage.ImmersiveEnvironment`/`WKImmersiveEnvironment` are visionOS-only per WebKit's own
header `API_UNAVAILABLE(macos, ios)`; `ManagedSettings.WebDomain`/`Application` are
`@available(tvOS/watchOS, unavailable)`-style Screen Time types). `.tbd` files carry no
platform-availability metadata at all (ABI symbols are universal), so the generator has nothing to
read this from in the first place.

**Tried and confirmed a dead end**: `swiftc -disable-availability-checking` (both as a plain
driver flag and via `-Xfrontend`) does NOT suppress this — verified with a 4-line minimal repro.
That flag only disables deployment-target/"introduced in" version checks; an explicit
`@available(platform, unavailable)` marker is a hard, unconditional exclusion Swift enforces
regardless of any availability-checking flag. There is no compiler-flag shortcut here.

A real fix needs the generator itself to detect, for each cross-framework type reference, whether
the *real* owning framework's `.swiftinterface` marks that type `unavailable` on macOS (textually
scanning for an `@available(macOS, unavailable)`/`API_UNAVAILABLE(macos` pattern near the
declaration — same kind of textual lookup `isTypeDefinedInFramework` already does, but checking
availability instead of mere presence) and, if so, substitute a local stub type instead of the
real cross-module reference (the same "leak/missing type → local stub" fallback pattern used
throughout the codebase) rather than ever emitting the real unavailable-on-this-platform type
name. That's a new, nontrivial piece of machinery (not a table addition), and it would need
threading through every code path that currently assumes "found in `isTypeDefinedInFramework`" ==
"safe to reference directly" — overlapping with, and about as large as, the bucket 1b
self-generation investigation above. Deprioritizing in favor of smaller wins elsewhere in the
queue; revisit as part of a dedicated future "platform availability awareness" session, not folded
into the current table-addition-style bucket work.

### Bucket 7: syntax — `expected 'func' keyword in instance method declaration` (5) — FIXED (1/5 to full PASS, all 5 past this specific error)

Root cause confirmed: `simplifyType(..., isMethodSignature: true)` can collapse a method/init's
whole parameter list down to a bare type/modifier string with no `(...)` at all (e.g. an
unresolvable parameter type simplifies straight to `Any`, producing `Any async throws` instead
of `(_: Any) async throws`) — the two call sites (init and plain-method construction in
`Parser.swift`) then concatenate that directly after the member name/generics with no
separator, and `fixUnnamedParameters` silently no-ops when there's no `(` to find, rendering
`initAny async throws` / `makeConnection<A1, B1>Any throws`. Fixed with a new shared
`Parser.wrapBareSignatureInParensIfNeeded(_:)`, called at both sites: detects a missing leading
`(`, strips trailing `throws`/`async`/`rethrows` modifiers, wraps the remaining body as
`(_: body)`, then reattaches the modifiers after. A third instance of the *same* root cause
turned up inside `escapeClosures` itself (a closure type's own single unnamed parameter
simplifying to a bare type produces `Any -> AnyObject` instead of `(Any) -> AnyObject`, which
Swift rejects: "single argument function types require parentheses") — fixed the same way,
wrapping in parens at that call site too.

Fixed `NowPlaying` outright (added to `CURATED`). `ExtensionKit`, `WidgetKit`, and `FinanceKit`
all got past this exact error into unrelated deeper issues (`ExtensionKit`: a real
`AppExtensionScene.Body` associated-type-conformance gap; `WidgetKit`: a missing type in
`ChronoServices`; `FinanceKit`: several further issues including a `'sending' must be placed
after specifier '__owned'` ordering bug and missing transitive private-dependency stubs, the
same shape `FoundationModels` hit in bucket 9) — separate future work, not part of this fix.
`ExtensionFoundation` hit a distinct, still-unresolved unmatched-paren artifact one level up
from the fixed closure-parameter case (`register(_ arg1: @escaping (Any) -> AnyObject) -> ())`
— an extra trailing `)` from some other pre-existing rendering path, not chased further given
the framework's small size (1434 symbols).

### Bucket 8: circular dependency (4) — do not attempt

`AVFAudio`↔`AVFoundation`, `CoreTransferable`, `DeveloperToolsSupport`, `RelevanceKit`. Same
structural class as the already-known-unfixable case: two frameworks each declare `import` of
the other from the generator's perspective, with no way to break the cycle without changing
which one is generated first system-wide (out of scope for a per-framework fix). Leave these
out of the curated suite permanently, same as the existing precedent.

### Bucket 9: attribute placement — `'__owned' may only be used on parameters` (3) — FIXED (1/3 to full PASS)

Root cause confirmed in `Parser.escapeClosures` (`Parser.swift`, ~line 4140): when parsing a
demangled function-type signature like `__owned nonisolated(nonsending) (Transcript.ToolCall)
async throws -> ()`, the code correctly locates the parameter-list parens but captures
everything before them (`__owned nonisolated(nonsending) `) verbatim into a local `attrs`
string, then re-emits it unchanged right next to a synthesized `@escaping ` prefix — producing
`@escaping __owned nonisolated(nonsending) (...)`, which Swift rejects on two counts (`__owned`
and `nonisolated(...)` both describe the *enclosing parameter's* calling convention/isolation,
not valid attributes on a bare closure type). Fixed by stripping both token shapes
(`__owned`/`__shared`/`consuming`/`borrowing`/`inout`, and `nonisolated`/`nonisolated(...)`) from
`attrs` in a loop (either can appear, in either order) right after it's captured.

Fixed `SpatialPreview` outright (added to `CURATED`). `FoundationModels` and
`_CoreSpotlight_FoundationModels` both got past this error into unrelated deeper issues
(`FoundationModels`: missing transitive private-dependency stubs — `GenerativeFunctionsFoundation`
itself needs `AppleIntelligenceReporting`/`FeatureFlags` stubbed, which `verify_public.py`'s
single-level import-stubbing doesn't reach; `_CoreSpotlight_FoundationModels`: a dotted-nested-type
rename `CSSearchQuerySourceOptions` → `CSSearchQueryContext.SourceOptions`, a different shape than
the flat renames bucket 5 already covers, plus a real `Sendable`/associated-type-inference gap) —
separate future work items, not part of this fix.

### Long tail (~26 frameworks, 18 distinct one-off error shapes)

No shared pattern found — actor-isolation conformance, duplicate declarations, parameter-pack
self-reference, primary-associated-type constraint errors, etc. Each needs individual triage
when reached; not worth pre-planning further since they're one-off by definition.

## Recommended priority order

1. **Bucket 1a** (self-import bug fix) — cheap, mechanical, one root cause, immediately
   verifiable, unlocks re-triaging the rest of bucket 1 cleanly.
2. **Bucket 5** (renamed types) — same existing table-extension pattern, near-zero risk.
3. **Bucket 2** (implementation-detail imports) — decide table-vs-retry approach first (see
   above), then apply; second-biggest bucket after 1.
4. **Bucket 1b** (remaining "cannot find type") — triage smallest-`tbd_symbols`-first, splitting
   each into "add cross-framework import" vs. "add self-owned stub type" as encountered.
5. **Buckets 7 & 9** (syntax / attribute-placement) — small counts but likely single shared
   fixes each; good effort-to-yield ratio once bucket 1a/5/2 are done.
6. **Buckets 3, 4, 6** (conformance gaps / no-type-in-module / platform-unavailable) — case-by-
   case, same established methodology as every prior curated-suite fix; tackle smallest-first.
7. **Long tail** — individual triage as time allows.
8. **Bucket 8** (circular dependency) — do not attempt; document as permanently out of scope,
   same as the existing precedent.

Re-run `python3 verify_public.py --all --jobs 6 --baseline` after each bucket to confirm the
expected frameworks flip to PASS and no regression appears elsewhere in the 192, before folding
newly-passing ones into `CURATED`.
