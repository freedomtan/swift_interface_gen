# Fix the dependency-stub-generation limitation (empty-skeleton stubs)

## Context

Stages A/B/C below (import-inference tightening, state-swapped re-parse enrichment, transitive
rescan) already landed on this branch and are committed (`16c80a1`, `5f69093`, `de6faf1`,
`7043b13`, `264809e`, `77dc403`, `55835ea`, `e0d8795`) — `run_regression_tests.py` is 9/9 and
`verify_public.py` is 18/18 at HEAD. But TokenGenerationCore's own first-pass stub count is
currently 2173 (confirmed via a fresh `orchestrate.py TokenGenerationCore ... --keep-stubs` run
today), not the ~800 the Stage-B commit message projected — a real regression introduced by a
later commit in the B/C sequence, still unidentified. Investigating this count directly (not
re-running the earlier stages) surfaced a **new, distinct root cause**, not covered by the
original A/B/C/D staging, which this plan now targets as Stage E.

**New finding — Stage E's target.** `TokenGeneration` (a dependency of TokenGenerationCore) is a
private framework with **no `.swiftinterface` anywhere in the SDK** — ABI (`.tbd`) only. When
`generateAll()` first renders TokenGenerationCore's OWN primary interface
(`TokenGenerationCoreInterface.swift`, produced by the plain `swift-interface-gen <tbd>` call in
`orchestrate.py`'s step 4, *before* `--generate-stubs` ever runs), `Parser.swift`'s
`generateAll()` Phase 2 (type-extension emission, ~line 2880) evaluates:
```swift
if isExternalAvailable && moduleName != "Swift" && moduleName != "__C" &&
   !isTypeDefinedInFramework(module: moduleName, typeName: type.name) {
    continue   // <- Parser.swift:2946-2949
}
```
`isTypeDefinedInFramework(module:typeName:)` (Parser.swift:2426) can only confirm a type is real
by reading a `.swiftinterface` file already on disk (`getFrameworkInterfaceContent`) — for
`TokenGeneration` that means our OWN generated stub under `LocalFrameworks/`, which doesn't exist
yet at this point in the pipeline (dependency stubs are built later, by `orchestrate.py`'s
`build_framework`, after this interface is already written to disk). So the check returns
`false` even though `type.kind` is already confidently known as `struct`/`class`/`enum` from real
ABI parsing (a `VMn`/`CMn`/`OMn`-suffixed nominal-type-descriptor symbol appears in
TokenGenerationCore's own `.tbd` for every affected type, since TokenGenerationCore extends them).
The `continue` skips extension emission and — critically — never inserts the type's flattened
name into `definedTypes`. `generateAll()`'s Phase 4 (~Parser.swift:3032) then re-checks the same
`isTypeDefinedInFramework` (same false result) and falls back to an empty, disconnected
`public struct TokenGeneration_<Name>: Hashable, Codable, Sendable {}` — permanently discarding
the real member data already sitting in `type.extensionMembers`.

Once that flattened placeholder is baked into `TokenGenerationCoreInterface.swift`, the type is
referenced only via its flattened underscore name (`TokenGeneration_PromptCompletionEventPromptModeration`),
never as dotted `TokenGeneration.PromptCompletionEventPromptModeration` text — so the dependency-
stub enrichment pass (Stage B/C, which discovers what to enrich by scanning for dotted
`Module.Type` references) never has a reason to enrich that type in the `TokenGeneration` stub
either. Confirmed by direct measurement: of TokenGenerationCore's 2173 missing symbols, 2148
(99%) demangle to something under `TokenGeneration.*`; of the 78 distinct `TokenGeneration` types
those symbols touch, 45 are entirely absent from the generated `TokenGeneration` stub
(`tmp_stubs_TokenGenerationCore/TokenGeneration.swift`) — every one of those 45 has a matching
`public struct TokenGeneration_<Name>: Hashable, Codable, Sendable {}` flattened placeholder in
`TokenGenerationCoreInterface.swift`. The remaining ~30 types (e.g. `Prompt`, `SamplingParameters`,
`ModelInformation`) DO get real Stage-B enrichment (confirmed: real member bodies present in the
stub) but still leak a smaller number of missing symbols each — a distinct, smaller residual gap
not addressed by this stage.

This is a real, previously-undocumented gap distinct from the `processedModules` accepted-gap
already noted in Stage B's commit — it's a chicken-and-egg ordering problem (extension emission
happens before any dependency stub exists on disk), not a re-parse/state-swap issue.

## Branch

Already on `dependency-stub-member-enrichment` (current HEAD `e0d8795`) — no new branch needed. Stage E lands as one more commit on this same branch.

## Standard verification ("FULL VERIFY", reused every stage)

```bash
rm -rf LocalFrameworks tmp_stubs_* tmp_stubs_merged
python3 run_regression_tests.py     # must stay 9/9 PASS
python3 verify_public.py            # must stay 18/18 PASS
```

Run `run_regression_tests.py` immediately before `verify_public.py` without wiping `LocalFrameworks` in between — `verify_public.py` depends on frameworks (e.g. `FeatureFlags`) that `run_regression_tests.py` builds along the way; wiping between them causes a spurious HealthKit failure (confirmed this session).

For stages touching TokenGenerationCore specifically, also capture its stub count:
```bash
rm -rf LocalFrameworks tmp_stubs_* tmp_stubs_merged
python3 orchestrate.py TokenGenerationCore test_TokenGenerationCore.swift --keep-stubs 2>&1 | grep "Generated .* stubs in stubs_TokenGenerationCore"
```

Every stage ends with exactly one commit (after FULL VERIFY passes), message style matching this repo's convention (`fix:`/`feat: <area> -- <what> (<framework> N -> M first-pass stubs)`), body noting before/after counts.

## Stage 0 — Baseline (done)

Confirmed today at HEAD `e0d8795`: `run_regression_tests.py` 9/9, `verify_public.py` 18/18 (total
first-pass stubs across the 18 public frameworks: 5968), TokenGenerationCore first-pass stubs:
**2173**. This is the baseline Stage E's fix is measured against.

## Stages A–D — already landed (history, no action needed)

Stages A/B/C from the original plan are committed on this branch (`16c80a1` import-inference
tightening, `5f69093` state-swapped re-parse enrichment + fixes, `de6faf1`/`7043b13`/`264809e`/
`77dc403`/`55835ea`/`e0d8795` further fixes). Stage D (graceful degradation) was not needed in
practice — no unresolved-reference placeholders are currently required; skip it unless Stage E's
verification surfaces a genuine residual gap. The sections below are kept for reference only.

## Stage A — Land known-safe import-inference fixes standalone (no enrichment yet)

Tightens an existing heuristic (main.swift's "scan for `Qualifier.Identifier`, emit `import Qualifier`" block, ~main.swift:4060-4089) so it doesn't misfire once real member bodies (Stage B) start appearing. Safe to land first since it only reduces false positives.

1. **Exclude self-declared nested type names.** Before running the qualifier regex, collect every type name the stub itself declares at any nesting depth (regex over `fileContent` for `public (?:struct|enum|class|protocol) `?name`?`, matching the backtick-escaped form too per `StubNode.generateSwift`'s escaping at main.swift:3554). Exclude those names from `extraImports`. Fixes bug: nested paths like `Prompt.Delimiter` or `Prompt.MediaCollectionAttachment.AudioSamples` getting misread as module names (`import AudioSamples`).
2. **Mirror bare system-type imports.** Real signatures can reference bare (unqualified) system types the dotted-qualifier regex never catches. Add explicit word-bounded checks mirroring `resolveImports`'s mapping table (main.swift:203-250): at minimum `IOSurface`→`import IOSurface`, `CVPixelBuffer`/`CVBuffer`→`import CoreVideo`, `CMTime`→`import CoreMedia`. Apply uniformly, no allowlist.
3. **Exclude generic placeholders from the qualifier regex.** Exclude matches of the form `^[A-Z][0-9]*$` (bare `A`, `A1`, etc. — the placeholder convention used throughout, e.g. `StubNode`'s `["A","B","C","D","E","F"]` at main.swift:3497) from being treated as module names. Fixes the `A.Type` false-positive seen when enriching `GenerativeFunctionsFoundation`.

**Verify**: FULL VERIFY, plus diff every generated `tmp_stubs_*/*.swift`'s import lines before/after across all 9+18 targets — only import lines should change, never members/types. If anything else changes, halt before Stage B.

**Commit**: `fix: generator -- tighten dependency-stub import inference (exclude self-declared nested types, mirror bare system-framework names, exclude generic placeholders)`.

## Stage B — Core enrichment mechanism, all modules, no allowlist

The main change. May not be independently green (see risk note) — if so, develop B and C together rather than force a broken intermediate commit; tell the user rather than silently reintroducing an allowlist.

1. **Parse the dependency's own `.tbd` under its own module identity.** In `generateStubs()`'s existing per-dependency `.tbd`-loading loop (main.swift:3869-3902), immediately after the existing `parser.discoverNominalTypes(...)` call, additionally run `processSymbols` against that dependency's own symbols with `primaryTargetModule` AND `defaultModule` (both — `generateCode()` reads `defaultModule` pervasively, not `primaryTargetModule`) temporarily repointed at the dependency's own name, then restored:
   ```swift
   let savedPrimaryTarget = parser.primaryTargetModule
   let savedDefaultModule = parser.defaultModule
   let savedPrecomputeModule = parser.currentPrecomputeModule
   parser.primaryTargetModule = mod
   parser.defaultModule = mod
   processSymbols(depSymbols, parser: parser, module: mod, depth: 1)
   parser.primaryTargetModule = savedPrimaryTarget
   parser.defaultModule = savedDefaultModule
   parser.currentPrecomputeModule = savedPrecomputeModule
   ```
   Reuse the already-extracted `depSymbols`, don't re-extract. **Known gap to accept for this stage**: `processSymbols` returns immediately if `parser.processedModules.contains(module)` — any dependency already processed once (e.g. via reexported-library handling at main.swift:53) under the wrong `primaryTargetModule` will silently skip re-parsing here and fall back to empty-skeleton. Document this as an accepted limitation; don't force a re-parse (removing from `processedModules`) unless verification shows it's actually needed, since re-parsing risks double-populating accumulating parser state not designed for multiple passes over one module.

2. **Render real members instead of the empty skeleton where available.** In the per-type emission loop (main.swift:4056-4058), for each top-level `StubNode`, look up the enriched `TypeNode` via `parser.findTypeNode(module: mod, path: [t.name])`; if it has real members, render via `realNode.generateCode(indent: "", parser: parser)` (with `defaultModule` swapped to `mod` around the call, restored after) instead of `t.generateSwift(depth: 0)`. Before writing this, confirm whether `generateCode()` already self-recurses into nested types — if so nested enrichment falls out for free; if not, add a parallel walk over `t.nested`/`realNode.nestedTypes`. Start with `topLevelTypes` only; defer protocol real-member enrichment as a follow-up unless testing shows it's needed.

3. **Filter circular self-references.** A real member's signature can reference the target module itself (e.g. `TokenGeneration.Prompt.renderPromptModules(...) -> [TokenGenerationCore.PromptModule]` — genuinely circular, since this stub compiles standalone before the target exists). Post-filter `generateCode()`'s output: drop any single-line member (lines starting with `public func `/`public static func `/`public var `/`public let `/`public init`/`public subscript`/`public typealias `/`case `) whose line contains `"\(currentModule)."`. Verify first whether `generateCode()` ever wraps a signature across multiple lines — if so this naive per-line filter needs to become depth-aware instead.

**Verify**: FULL VERIFY. Expect a large TokenGenerationCore stub-count drop (not necessarily all the way, given the `processedModules` gap and legitimate member removal from the circular filter). Check `verify_public.py`'s first-pass-stub counts specifically, not just PASS/FAIL, across all 18 — a first-pass regression can hide behind the assembly-stub safety net. Some NEW compile failures are expected here (this is bug #4 — cascading gaps into a third dependency's own incomplete stub) — that's Stage C's job, not a reason to add an allowlist back.

**Commit**: `feat: generator -- enrich dependency stubs with real members via state-swapped re-parse (TokenGenerationCore N -> M first-pass stubs)`, noting the `processedModules` gap as a documented limitation.

## Stage C — Extend the rescan loop for cascading cross-dependency gaps

The genuinely novel part. Once Stage B enriches dependency X with real members, X's signatures can reference a protocol/type in a third module Y that Y's own (still-shallow) stub never declared — because nothing in the *original* scan chain ever needed it. `orchestrate.py`'s existing rescan loop (`build_framework`, orchestrate.py:332-368, capped at `max_rescan_passes = 6`) already solves a structurally similar problem (a type missing entirely because a dependency stub didn't exist on disk yet) but explicitly does NOT help here, because it only re-scans the *target's own* interface text each pass — which never changes and never mentions Y.

1. **Extend `--generate-stubs`'s own scan to a transitive closure within one invocation.** After each dependency's enriched `fileContent` (Stage B's output) is assembled, run the same `pathPattern` regex (main.swift:3648) over THAT text too, feeding newly-discovered third-module references into the existing `externalTypes`/`queue` worklist (main.swift:3730-3779, already BFS-shaped). This is the primary fix — relying only on orchestrate.py noticing a rebuilt stub on disk in a later cross-process pass doesn't work, since the target's own interface text (what triggers rescans today) never changes.
2. **Add an explicit depth cap** (e.g. `maxTransitiveDepth = 10`) to the now-transitive BFS, mirroring `max_rescan_passes`'s philosophy — today's BFS has no cap because it only ever walked a bounded conformance chain. This is a judgment call on the exact number; anything beyond the cap falls through to Stage D.
3. **Make orchestrate.py's rescan "richer" comparison declaration-aware**, reusing `_split_top_level_decls`/`_merge_stub_sources` (orchestrate.py:565-619, already used by `build_framework_stub`) in the loop's own comparison (orchestrate.py:361) instead of the current crude `len(new) > len(old)` — rebuild if the new scan's declaration set is a strict superset, or any shared declaration's body grew.

**Open judgment calls to flag when reviewing this stage's implementation** (not pre-decided): whether the transitive scan should be scoped to only members that survive Stage B's filters (to avoid over-eager discovery ballooning build time/surface) versus scanning raw enriched text; whether 10 is the right depth cap; whether `max_rescan_passes` needs retuning now that more resolution happens within a single pass.

**Verify**: FULL VERIFY, plus time the full run before/after to catch build-time regressions from expanded discovery. Confirm the original bug #4 repro (`TokenGeneration` → `GenerativeFunctionsFoundation` → `ChatLanguageModelResponseStringStreamString`, and the deeper `Generable` gap) either fully resolves or falls through cleanly to Stage D without breaking the build.

**Commit**: `feat: generator/orchestrate -- extend stub scanning to transitively discover cross-dependency type gaps (TokenGenerationCore N -> M first-pass stubs)`.

## Stage D — Graceful degradation for residual unresolved gaps

When Stage C's cap is hit, or a reference has no real ground truth anywhere (e.g. `Generable` — confirmed this session to be undeclared in any `.tbd` or stub), fall back to today's empty-skeleton behavior for just that one type/protocol rather than failing the whole build.

1. Wherever Stage B/C is about to emit a reference that can't be resolved via `findTypeNode` in any discovered module and isn't a known system/Swift/Foundation type, synthesize a minimal placeholder using the existing `StubNode` empty-skeleton machinery (main.swift:3481-3575) — reuse it, don't build a second placeholder path.
2. Emit a greppable marker comment above each placeholder (e.g. `// GRACEFUL-DEGRADATION: <Module>.<Type> unresolved after transitive discovery`) so residual gaps stay auditable.
3. Log a per-build stderr summary of every degradation placeholder emitted, alongside `generateStubs()`'s existing diagnostics (main.swift:3905/4094/4123).

Note for whoever reviews this stage: a placeholder makes the dependency graph compile, but any real caller exercising that protocol's actual requirements through the conformance will still fail at runtime if it matters — this stage caps the blast radius of "build fails entirely" down to "this one type/protocol is a skeleton," it does not achieve full correctness for that residual case.

**Verify**: FULL VERIFY, plus confirm the `Generable` repro now builds end-to-end via a placeholder, the marker appears only for genuinely-residual cases (a large marker count would mean Stage C regressed or its cap is too low), and TokenGenerationCore's final stub count is attributable only to documented Stage D placeholders — no silent empty-skeleton slipping back in unmarked.

**Commit**: `feat: generator -- add graceful-degradation fallback for unresolvable cross-dependency references (TokenGenerationCore N -> M first-pass stubs)`.

## Stage E — Fix Phase 2/4's `.swiftinterface`-only "is this type real" check (NEW, this is the active work)

**Goal**: let `generateAll()`'s extension-emission (Phase 2) and typealias-vs-stub fallback
(Phase 4) trust a type's ABI-confirmed `kind` (struct/class/enum, set from a real nominal-type-
descriptor symbol) as sufficient proof the type is real, instead of requiring
`isTypeDefinedInFramework` to find a `.swiftinterface` on disk — which can never exist yet for a
private, ABI-only framework like `TokenGeneration` at the point TokenGenerationCore's own primary
interface is first generated.

1. **Add a "kind-confirmed" bypass at both gate sites.** In `Parser.swift`:
   - Phase 2, ~line 2946-2949: change
     ```swift
     if isExternalAvailable && moduleName != "Swift" && moduleName != "__C" &&
        !isTypeDefinedInFramework(module: moduleName, typeName: type.name) {
         continue
     }
     ```
     to also allow through when `kindIsKnown` (already computed just above, line 2925, from real
     ABI parsing) is true — i.e. skip the `continue` if `kindIsKnown || isTypeDefinedInFramework(...)`.
     A `VMn`/`CMn`/`OMn`-suffixed nominal-type-descriptor symbol is exactly as strong a proof the
     type is real as a `.swiftinterface` declaration; requiring both is stricter than the actual
     risk (emitting a bogus extension on something that turns out to be a protocol) that this
     gate was written to guard against — that specific risk is already handled by the separate
     `kindIsKnown` gate a few lines above (2925-2936), which restricts an UNKNOWN-kind type to
     read-only-property-only extensions.
   - Phase 4, ~line 3032: same bypass — change
     `isTypeDefinedInFramework(module: moduleName, typeName: type.name)` to
     `type.kind == "struct" || type.kind == "class" || type.kind == "enum" || isTypeDefinedInFramework(...)`
     so the typealias branch (`public typealias TokenGeneration_X = TokenGeneration.X`) is chosen
     instead of the empty-stub-struct fallback whenever kind is ABI-confirmed.
2. **Do not touch the third call site** (~line 3115, inside the unresolved-bare-type-reference
   scan) — that's a different check (whether a bare identifier used elsewhere resolves to some
   known module), not part of this flattening bug, and changing it isn't needed to fix
   TokenGenerationCore's gap.
3. **Do not touch `isTypeDefinedInFramework` itself** — its `.swiftinterface`-reading behavior is
   still correct and needed for the case it was designed for (confirming a type when kind is
   NOT yet known, e.g. a bare reference with no nominal-type-descriptor symbol visible in the
   current target's own `.tbd`). Stage E only widens the two call sites' gating condition, it
   doesn't change what the function itself does.

**Why this doesn't reintroduce the risk `isTypeDefinedInFramework`'s `.swiftinterface` requirement
was added for**: that comment (Parser.swift:2940-2945) worries about a module with only a `.tbd`
whose type "can't be confirmed real" — but if `kind` is already `struct`/`class`/`enum` from a
literal ABI nominal-type-descriptor symbol, the type unambiguously exists and has that shape;
there's nothing left to "confirm" via a `.swiftinterface`. The case the original guard is actually
needed for — kind still `"unknown"` — is untouched by this change.

**Verify**: FULL VERIFY (`rm -rf LocalFrameworks tmp_stubs_* tmp_stubs_merged`, then
`run_regression_tests.py` immediately followed by `verify_public.py`, no wipe between). Must stay
9/9 and 18/18. Capture TokenGenerationCore's first-pass stub count before/after via
`orchestrate.py TokenGenerationCore test_TokenGenerationCore.swift --keep-stubs 2>&1 | grep "Generated .* stubs in stubs_TokenGenerationCore"`
— expect a large drop from 2173 (the 45 entirely-missing types account for the bulk of the 2148
TokenGeneration-attributed symbols). Also spot-check that `TokenGeneration_PromptCompletionEventPromptModeration`
and a couple of the other 44 previously-flattened names become real `public typealias
TokenGeneration_X = TokenGeneration.X` lines in the regenerated `TokenGenerationCoreInterface.swift`,
and that the corresponding type in `tmp_stubs_TokenGenerationCore/TokenGeneration.swift` now has
real enriched members (not an empty skeleton) rather than just becoming a typealias to nothing.
If this widening causes new compile failures elsewhere in the 9+18 suite (a module where
`kindIsKnown` is true but the type genuinely isn't safe to extend as a bare struct — e.g. it's
actually a resilient/frozen-layout mismatch), investigate that specific case before considering
broadening vs. narrowing the bypass (e.g. scoping it to non-`__C` modules only, if `__C` types
turn out to need the stricter check) — don't paper over a new failure by re-adding a per-module
allowlist.

**Commit**: `fix: generator -- trust ABI-confirmed type kind over .swiftinterface presence in dependency-typealias/extension gating (TokenGenerationCore 2173 -> M first-pass stubs)`.

## Critical files

- `SwiftInterfaceGen/Sources/SwiftInterfaceGen/Parser.swift` — **Stage E's actual edits**:
  `generateAll()` Phase 2 gate (~line 2946-2949) and Phase 4 gate (~line 3032), both currently
  calling `isTypeDefinedInFramework(module:typeName:)`; `kindIsKnown` (~line 2925) is the value to
  reuse; `isTypeDefinedInFramework` itself (~line 2426) is read-only reference, not edited.
- `SwiftInterfaceGen/Sources/SwiftInterfaceGen/main.swift` — reference only for this stage
  (`processSymbols` 285-357, `StubNode`/`generateStubs()` 3481-4125, import-inference heuristics
  ~4060-4126) — no changes expected here for Stage E specifically.
- `SwiftInterfaceGen/Sources/SwiftInterfaceGen/Model.swift` — `TypeNode.generateCode()` (503+),
  reference only.
- `orchestrate.py` — reference only; `TARGET_FRAMEWORKS` (7-22) untouched.
- `run_regression_tests.py`, `verify_public.py` — verification harnesses only, no code changes.

## Stage dependency summary

Stages 0/A/B/C already landed (history). Stage D skipped as unneeded so far. **Stage E is done**
— committed as `94fe0ff`. Landed as: the two `Parser.swift` gate widenings described above, plus
a new `TypeNode.kindConfirmedFromABI` flag (rather than a bare `kind == struct/class/enum` check)
to avoid false-triggering on `generateAll()`'s later "default every still-unknown type to struct"
pass, plus a fix for a second bug the enrichment surfaced (`generateExtensions` re-declaring the
same retroactive conformance on more than one extension block → "redundant conformance" compile
errors). Verified: `run_regression_tests.py` 9/9, `verify_public.py` 18/18 (5968 first-pass stubs,
unchanged from baseline), TokenGenerationCore first-pass stubs **2173 → 1724**. No stage
reintroduces a per-module allowlist.

## Status: Stage E complete. Stage F identified (not yet implemented) — dominant remaining cause

Re-ran the same demangle/attribution analysis against the new 1724 baseline. Finding: **1694 of
1724 (98%)** are explained by a single, distinct root cause, unrelated to Stage E's flattening bug.

**Root cause**: ~78 types (`SamplingParameters`, `Prompt`, `PromptCompletion`, `CloudGuardrailsEnvelope`,
`CompletePromptRequest`, and ~74 others) have been **moved from `TokenGeneration` to
`TokenGenerationCore`** at the real ABI level — almost certainly via Apple's own
`@_originallyDefinedIn(module: "TokenGeneration", ...)` on these types. Confirmed by direct `.tbd`
inspection:
- `TokenGenerationCore.tbd`'s own document contains ~2961 standalone (non-`$ld$previous$`) symbols
  whose mangled module name is `TokenGeneration` (e.g.
  `_$s15TokenGeneration18SamplingParametersV11temperatureSdSgvg`) — these are TokenGenerationCore's
  own REAL current-ABI exports, not compatibility shims.
- `TokenGeneration.framework`'s own `.tbd` does NOT define these same symbols standalone — they
  appear there ONLY inside `$ld$previous$/.../TokenGeneration$$N$1.0$27.0$_$s...$` strings, i.e.
  the linker's auto-generated "this symbol used to live here" back-deployment compat record for
  an `@_originallyDefinedIn`-moved type.
- Our generator currently has no code path that recognizes this: dependency-stub enrichment
  (Stage B/C/E) always treats a `TokenGeneration.X` reference as belonging to the `TokenGeneration`
  dependency stub, satisfied via `-undefined dynamic_lookup` at runtime against
  `TokenGeneration.framework` — correct for symbols TokenGeneration still genuinely owns, but
  wrong for these 78 moved types, whose real ABI home is now TokenGenerationCore's OWN compiled
  binary. The existing `originallyDefinedInExtensions` mechanism (Parser.swift) only handles
  individual EXTENSION members added to an otherwise-externally-owned type — it has no equivalent
  for an entire TYPE's ownership having moved.

**Also found (unrelated, smaller, not yet fixed)**: 45 of 1724 missing symbols trace to
`renderEnrichedType`'s circular-module member filter (main.swift, `SWIFT_INTERFACE_GEN_BUILDING_TARGETS`)
being too broad — it drops ANY member-line mentioning a module currently on orchestrate.py's build
call stack (e.g. `PromptKit`, swept in because it's part of the same detected import cycle as
`TokenGeneration`↔`GenerativeModels`↔`ModelCatalog`), even for members that reference that module
in a way that isn't actually circular (e.g. `TokenGeneration.CountTokensRequest.promptRequest:
PromptKit.PromptRequest` — dropping this property entirely rather than, say, only stripping the
type from an inheritance clause). Confirmed via direct trace with a temporary debug print (since
reverted) that `promptRequest` IS correctly parsed into `node.members` during the state-swapped
re-parse; it's `renderEnrichedType`'s post-render circular filter that removes it afterward.

**Stage F would need** (not yet designed in detail — flagging the shape, not prescribing it):
1. A way to detect, per dependency type, whether its real ABI home is actually the CURRENT target
   (TokenGenerationCore) rather than the nominal dependency module (TokenGeneration) — likely by
   checking whether the type's own non-`$ld$previous$` symbols appear in the target's OWN `.tbd`
   document at all, similar to how `originallyDefinedInExtensions` already distinguishes
   `ownTbdSymbols.contains(mangled)` for individual members.
2. For such a type, render it as if it were a REAL top-level type of the current target itself
   (not a dependency-stub reference) — likely reusing `generateAll()`'s own Phase-1 type-emission
   path rather than the dependency-stub `renderEnrichedType` path, since the type now needs to be
   part of TokenGenerationCore's own compiled binary, with a real `@_originallyDefinedIn` back-
   deployment attribute matching the SDK's own convention (Apple's tbd already tells us the exact
   `macOS 10.15`-style version to use per symbol prefix, same shape the existing
   `originallyDefinedInExtensions` codegen at Model.swift already emits for individual members).
3. Verify this doesn't just shift the flattening bug in reverse — i.e. that references FROM
   TokenGeneration's OWN remaining types (the ones NOT moved) to one of these moved types still
   resolve correctly once the moved type is TokenGenerationCore's own, not TokenGeneration's.

Given the size (would explain ~98% of TokenGenerationCore's remaining first-pass stubs) and the
fact it's a materially different problem shape than Stage E (whole-type ABI-ownership migration,
not a codegen gate bug), this warrants its own planning pass before implementation — not a quick
follow-on edit.

## Status: Stage F complete — TokenGenerationCore now at 0 first-pass stubs

Landed across five commits on this branch: `c402e18`, `9b92fd7`, `baf0e53`, `f845b21`, `72fb0aa`.
Together they implement (and go beyond) Stage F's proposed shape:

- `movedFromModule` detection (already present via Stage E/prior work) was widened to fire for
  **any** kind including `protocol`, and for nested types independently of their enclosing type
  (e.g. `RecursiveSchema.Options` can move separately from `RecursiveSchema`) — `c402e18`.
- A moved **protocol's own requirement** (as opposed to a default-implementation extension member)
  is now routed into `node.members` instead of being misclassified as an external extension —
  `c402e18`.
- `exports.txt` filtering, silgen static-addressor/property-descriptor synthesis, and generic-
  placeholder/operator-emission fixes closed most of the remaining gap — `9b92fd7`, `baf0e53`,
  `f845b21`.
- The actual mechanism this plan's Stage F called for — treating a moved type's real ABI
  witnesses as the type's OWN members rather than dependency-stub extension content — landed in
  `72fb0aa`, but via a simpler design than originally sketched above: rather than adding a new
  render path, `TypeNode.generateCode()` now merges `originallyDefinedInExtensions[movedFromModule]`
  directly into `members` before rendering, so the type's real `init(from:)`/`encode(to:)`/etc.
  witnesses are part of its own declaration body. This sidesteps the more invasive "detect real
  ABI home, reuse Phase-1 emission" design entirely. Companion fixes in the same commit: generic
  `OptionSet`/`SetAlgebra` `rawValue` synthesis (previously enum-only, now also covers struct
  `OptionSet` types like `RecursiveSchema.Options`), and excluding `init(from:)` from extension
  blocks on struct/enum types (Swift disallows designated initializers in extensions on value
  types — was producing "designated initializer cannot be declared in an extension" errors once
  the merge above started routing more real inits through the extension-rendering path too).

**Verified**: FULL VERIFY — `run_regression_tests.py` 9/9, `verify_public.py` 18/18 (0 errors, 0
missing symbols, 5849 total first-pass stubs across the 18 public frameworks). TokenGenerationCore
first-pass stubs: **2173 → 0** (via `orchestrate.py TokenGenerationCore test_TokenGenerationCore.swift
--keep-stubs`, `Generated 0 stubs in stubs_TokenGenerationCore.s`).

No further stage needed for TokenGenerationCore specifically — this plan is complete.
