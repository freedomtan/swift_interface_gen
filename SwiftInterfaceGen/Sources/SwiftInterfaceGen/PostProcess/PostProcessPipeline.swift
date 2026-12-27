import Foundation

extension SwiftInterfaceGen {
    static func postProcess(_ code: String, parser: Parser) -> String {
        var c = code
        c = Self.shieldAndNormalizeModulePrefixes(c, parser: parser)
        c = Self.simplifyModuleShadowedSameNameTypes(c, parser: parser)
        c = Self.applyGenericSyntaxCleanupPassOne(c)
        c = c.replacingOccurrences(of: "SwiftUI.TupleView<(repeat Any)>", with: "SwiftUI.EmptyView")
        c = c.replacingOccurrences(of: "SwiftUI.TupleView<(repeat each Any)>", with: "SwiftUI.EmptyView")
        c = c.replacingOccurrences(of: "TupleView<(repeat Any)>", with: "EmptyView")
        c = c.replacingOccurrences(of: "TupleView<(repeat each Any)>", with: "EmptyView")
        c = Self.applyObjCAndFoundationRenames(c, parser: parser)
        c = c.replacingOccurrences(of: #"\.Protocol(?![A-Za-z0-9_])"#, with: ".`Protocol`", options: .regularExpression)
        c = Self.applyPropertyWrapperAndCollectionFixups(c)
        c = Self.stripInvalidAnyGenericArguments(c)
        c = Self.applyMiscDeclarationFixups(c, parser: parser)
        c = Self.applyDiscoveredGenericPlaceholders(c, parser: parser)
        c = Self.deduplicateIdenticalMemberLines(c)
        c = c.components(separatedBy: "\n").map { line in
            let isTopLevel = !line.hasPrefix(" ") && !line.hasPrefix("\t")
            guard isTopLevel, line.hasPrefix("public func "), line.contains("<") else { return line }
            return line.removingUnusedMethodGenericParams()
        }.joined(separator: "\n")
        c = Self.applyFinalTypeRenamesAndCleanup(c, parser: parser)
        c = Self.markActorParameterClassesUncheckedSendable(c)
        c = Self.markActorPropertiesSatisfyingNonisolatedRequirements(c)

        // EncodedImages is an Objective-C protocol (`id<EncodedImages>`) that never gets a Swift
        // declaration of its own -- stub one out when not provided via an ObjC bridge header.
        if parser.defaultModule != "TokenGenerationInference", c.containsWord("EncodedImages"), !c.contains("protocol EncodedImages") {
            c += "\npublic protocol EncodedImages {}\n"
        }

        c = Self.postProcessMiscFrameworksEarly(c, parser: parser)

        if parser.defaultModule == "SoundAnalysis" {
            c = Self.postProcessSoundAnalysis(c, parser: parser)
        }

        if parser.defaultModule == "TabularData" {
            c = Self.postProcessTabularData(c, parser: parser)
        }

        if parser.defaultModule == "StoreKit" {
            c = Self.postProcessStoreKit(c, parser: parser)
        }

        if parser.defaultModule == "Vision" {
            c = Self.postProcessVision(c, parser: parser)
        }

        if parser.defaultModule == "Combine" {
            c = Self.postProcessCombine(c, parser: parser)
        }

        if parser.defaultModule == "Foundation" {
            c = Self.postProcessFoundation(c, parser: parser)
        }

        if parser.defaultModule == "SwiftUI" {
            c = Self.postProcessSwiftUI(c, parser: parser)
        }

        if parser.defaultModule == "AppIntents" {
            c = Self.postProcessAppIntents(c, parser: parser)
        }

        if parser.defaultModule == "SwiftUICore" {
            c = Self.postProcessSwiftUICore(c, parser: parser)
        }

        if parser.defaultModule == "HealthKit" {
            c = Self.postProcessHealthKitPart1(c, parser: parser)
        }

        if parser.defaultModule == "IdentityDocumentServices" {
            c = Self.postProcessIdentityDocumentServices(c, parser: parser)
        }

        // Fix: AttributeScopes.ConfidenceAttribute/TimeRangeAttribute conform to
        // AttributedStringKey (`associatedtype Value: Hashable`), which resolves to Double/
        // CMTimeRange respectively in the real module — never visible from the ABI since these
        // are plain typealiases with no symbol of their own.
        if parser.defaultModule == "Speech" {
            c = Self.postProcessSpeech(c, parser: parser)
        }

        if parser.defaultModule == "Charts" {
            c = Self.postProcessCharts(c, parser: parser)
        }

        // Fix: Network framework has many internal protocol conformances (NetworkProtocolOptions,
        // BottomProtocolHandler, LowerProtocolHandler, OutboundDatagramHandler, etc.) that require
        // associated types our stubs cannot satisfy. Strip these conformances from inheritance lists.
        // Also strip `where Self: ~Copyable` protocol extension constraints which are invalid
        // in Swift 6 standard compilation (Copyable is the default).
        if parser.defaultModule == "Network" {
            c = Self.postProcessNetworkPart1(c, parser: parser)
        }

        // Fix: MetricKit `AverageStatistics<A>` and `Histogram<A>` require `A: Unit`
        // (they wrap Measurement<A> which has that constraint). The generic structs are
        // emitted without the constraint because it's not visible from the TBD alone.
        if parser.defaultModule == "MetricKit" {
            c = Self.postProcessMetricKit(c, parser: parser)
        }

        c = Self.synthesizeAttributeScopeAccessors(c)

        if parser.defaultModule == "Translation" {
            c = Self.postProcessTranslationPart1(c, parser: parser)
        }

        // Fix: SwiftData's DefaultHistoryDelete<A>/DefaultHistoryInsert<A>/DefaultHistoryUpdate<A>
        // conform to HistoryDelete/HistoryInsert/HistoryUpdate via their own generic parameter
        // (associatedtype Model: PersistentModel), matching the real module's
        // `where Model : PersistentModel` constraint. The ABI doesn't reveal this bound, so add
        // it explicitly and provide the associated-type alias the same way TipKit's RuleInput fix
        // does for Event<A>/Parameter<A>.
        if parser.defaultModule == "SwiftData" {
            c = Self.postProcessSwiftDataPart1(c, parser: parser)
        }

        // Note: UnsafeArrayPointer/UnsafeMutableArrayPointer family are kept generic —
        // their ABI exports use <A> throughout (properties, subscripts, inits).
        // The pMV property descriptor stubs are handled by the assembly stub mechanism.

        c = Self.resolveConstrainedExistentialSameTypeMarkers(c)

        c = Self.resolvePersistentModelBackingDataTypes(c, defaultModule: parser.defaultModule, beforeStrip: true)

        // Fix: `any Protocol<X == Y, ...>` — constrained existential with same-type constraints
        // inside `<>` is not valid Swift. Strip the `<...>` clause entirely since we can't express
        // the constraint without primary associated type syntax.
        // Pattern: `any Identifier<...==...>` where the <...> contains `==`.
        let beforeExistentialStripLines = c.components(separatedBy: "\n")
        c = c.stripConstrainedExistentialGenerics()

        // Re-run removingUnusedMethodGenericParams() only on lines actually modified by
        // stripConstrainedExistentialGenerics() (and not referencing ~Copyable), then omit
        // newly-colliding duplicate func headers within the same brace block.
        do {
            var rawLines = c.components(separatedBy: "\n")
            var modifiedIndices = Set<Int>()
            for idx in 0..<rawLines.count {
                let line = rawLines[idx]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if idx < beforeExistentialStripLines.count,
                   rawLines[idx] != beforeExistentialStripLines[idx],
                   !line.contains("~Copyable"),
                   trimmed.hasPrefix("public func ") && trimmed.contains("<") {
                    let updated = line.removingUnusedMethodGenericParams()
                    if updated != line {
                        rawLines[idx] = updated
                        modifiedIndices.insert(idx)
                    }
                }
            }
            if !modifiedIndices.isEmpty {
            var dedupedLines = [String]()
            dedupedLines.reserveCapacity(rawLines.count)
            var lineScopeId = [Int](repeating: 0, count: rawLines.count)
            var nextScopeId = 1
            var scopeStack: [Int] = [0]
            var scopeUnmodifiedHeaders: [Int: Set<String>] = [0: []]
            var scopeModifiedHeaders: [Int: Set<String>] = [0: []]
            for idx in 0..<rawLines.count {
                let line = rawLines[idx]
                let curScope = scopeStack[scopeStack.count - 1]
                lineScopeId[idx] = curScope
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("public func ") {
                    let header = (trimmed.components(separatedBy: "{").first ?? trimmed)
                        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces)
                    if !modifiedIndices.contains(idx) {
                        scopeUnmodifiedHeaders[curScope, default: []].insert(header)
                    }
                }
                var opens = 0
                var closes = 0
                for ch in line {
                    if ch == "{" { opens += 1 }
                    else if ch == "}" { closes += 1 }
                }
                if opens > closes {
                    for _ in 0..<(opens - closes) {
                        scopeStack.append(nextScopeId)
                        scopeUnmodifiedHeaders[nextScopeId] = []
                        scopeModifiedHeaders[nextScopeId] = []
                        nextScopeId += 1
                    }
                } else if closes > opens {
                    for _ in 0..<(closes - opens) {
                        if scopeStack.count > 1 {
                            scopeStack.removeLast()
                        }
                    }
                }
            }
            for idx in 0..<rawLines.count {
                let line = rawLines[idx]
                if modifiedIndices.contains(idx) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    let header = (trimmed.components(separatedBy: "{").first ?? trimmed)
                        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces)
                    let sid = lineScopeId[idx]
                    if scopeUnmodifiedHeaders[sid]?.contains(header) == true ||
                       scopeModifiedHeaders[sid]?.insert(header).inserted == false {
                        continue
                    }
                }
                dedupedLines.append(line)
            }
            c = dedupedLines.joined(separator: "\n")
            }
        }

        c = Self.resolvePersistentModelBackingDataTypes(c, defaultModule: parser.defaultModule, beforeStrip: false)

        if parser.defaultModule == "SwiftData" {
            c = Self.postProcessSwiftDataPart2(c, parser: parser)
        }

        if parser.defaultModule == "TipKit" {
            c = Self.postProcessTipKit(c, parser: parser)
        }

        if parser.defaultModule == "CreateML" {
            c = Self.postProcessCreateML(c, parser: parser)
        }

        if parser.defaultModule == "CoreML" {
            c = Self.postProcessCoreML(c, parser: parser)
        }

        if parser.defaultModule == "AppleIntelligenceReporting" {
            c = Self.postProcessAppleIntelligenceReporting(c, parser: parser)
        }

        c = Self.synthesizeUndeclaredSPITypeStubs(c, parser: parser)
        if parser.defaultModule == "TokenGenerationInference" {
            // `_EncodedEmbeddingData` is bridged via TokenGenerationInferenceInterface_bridge.h;
            // drop the auto-generated Swift SPI struct so it doesn't shadow `__C._EncodedEmbeddingData`.
            c = c.replacingOccurrences(of: "public struct _EncodedEmbeddingData: Hashable, Sendable {}\n", with: "")
        }
        if parser.defaultModule == "Translation" {
            c = Self.postProcessTranslationPart2(c, parser: parser)
        }
        if parser.defaultModule == "Foundation" {
            c = Self.postProcessFoundation(c, parser: parser)
        }

        if parser.defaultModule == "SwiftUI" {
            c = Self.postProcessSwiftUI(c, parser: parser)
        }

        if parser.defaultModule == "AppIntents" {
            c = Self.postProcessAppIntents(c, parser: parser)
        }

        if parser.defaultModule == "SwiftUICore" {
            c = Self.postProcessSwiftUICore(c, parser: parser)
        }

        if parser.defaultModule == "HealthKit" {
            c = Self.postProcessHealthKitPart2(c, parser: parser)
        }

        c = Self.postProcessMiscFrameworksLate(c, parser: parser)

        let sentinelResult = Self.synthesizeDefaultProtocolSentinels(c)
        c = sentinelResult.code
        let sentinelSource = sentinelResult.source

        c += "\n\npublic func dummyDefaultValue<T>() -> T { fatalError() }\n"
        c += "\n"
        c += "public struct GenericA: Hashable, Codable, Sendable {}\n"
        c += "public struct GenericB: Hashable, Codable, Sendable {}\n"
        c += "public struct GenericC: Hashable, Codable, Sendable {}\n"
        c += "public struct GenericD: Hashable, Codable, Sendable {}\n"
        c += "public struct A1: Hashable, Codable, Sendable {}\n"
        c += "public struct B1: Hashable, Codable, Sendable {}\n"
        c += "public struct C1: Hashable, Codable, Sendable {}\n"
        c += "public struct D1: Hashable, Codable, Sendable {}\n"
        if parser.defaultModule == "ModelCatalog" {
            c = Self.postProcessModelCatalog(c, parser: parser)
        }

        if parser.defaultModule == "CoreAIRuntime" {
            c = Self.postProcessCoreAIRuntime(c, parser: parser)
        }

        if parser.defaultModule == "InternalSwiftProtobuf" {
            c = Self.postProcessInternalSwiftProtobuf(c, parser: parser)
        }

        if parser.defaultModule == "MetalPerformanceShadersGraph" {
            c = Self.postProcessMetalPerformanceShadersGraph(c, parser: parser)
        }

        if parser.defaultModule == "PromptKit" {
            c = Self.postProcessPromptKit(c, parser: parser)
        }

        if parser.defaultModule == "Network" {
            c = Self.postProcessNetworkPart2(c, parser: parser)
        }
        c = Self.deduplicateFallbackTypealiases(c)
        // Sentinel structs go AFTER all generic helpers so Phase A (stripped at the marker)
        // still sees GenericA/B/etc. but not the protocol-conforming sentinels.
        if !sentinelSource.isEmpty {
            var finalSentinelSource = sentinelSource
            if parser.defaultModule == "ModelCatalogRuntime" {
                finalSentinelSource = finalSentinelSource.replacingOccurrences(
                    of: "    public typealias Content = Swift.Int",
                    with: "    public typealias Content = RequestedUseCase"
                )
            }
            c += "\n// --- Protocol Default Sentinels (dylib-only, stripped for module emit) ---\n"
            c += finalSentinelSource
        }
        c = c.fixResultAndEmptyFailureTypes()
        c = c.removePrivateObjCTypeReferences()
        // Restore shielded system types
        c = c.replacingOccurrences(of: "___FOUNDATION_SHIELDED_FormatStyle___", with: "Foundation.FormatStyle")
        c = c.replacingOccurrences(of: "___SWIFT_SHIELDED_Slice___", with: "Swift.Slice")
        
        c = c.replacingOccurrences(of: "Darwin.POSIXErrorCode", with: "POSIXErrorCode")
        
        // Remove duplicate top-level free function declarations that arise when overlapping
        // `where Any: Protocol` constraints are stripped, leaving identical signatures.
        // Only targets non-indented lines (top-level scope) to avoid removing indented methods.
        let declLines = c.components(separatedBy: "\n")
        var seenDecls = Set<String>()
        var cleanedLines = [String]()
        for line in declLines {
            let isTopLevel = !line.hasPrefix(" ") && !line.hasPrefix("\t")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isTopLevel && (trimmed.hasPrefix("public func ") || trimmed.hasPrefix("open func ")) {
                let normalized = trimmed.replacingOccurrences(of: " ", with: "")
                if seenDecls.contains(normalized) {
                    continue
                }
                seenDecls.insert(normalized)
            }
            cleanedLines.append(line)
        }
        c = cleanedLines.joined(separator: "\n")

        // A closure-typed parameter whose type is itself a function returning a function
        // (e.g. `(A) throws -> B` returned from another closure, as in resolver-wrapping
        // functions like CoreAIRuntime.wrapCoreAIResolver/wrapCoreAIOwnedResolver) gets
        // `@escaping` added twice by Parser.escapeClosures: once by the outer
        // isTopLevelParameter branch, and again by the inner enclosing-parens branch for
        // the same parameter, since the recursion has no way to know the prefix was
        // already applied one level up. Global, module-agnostic collapse — first spotted
        // and fixed only for Network's nw_storage_* C-wrapper functions (see the
        // Network-specific block above), generalized here since the same generator
        // recursion bug reproduces in other frameworks (e.g. CoreAIRuntime) too. Placed
        // last so it runs after any module-specific `@escaping @escaping @convention(block)`
        // handling that expects to see the un-collapsed pattern.
        c = c.replacingOccurrences(of: "@escaping @escaping ", with: "@escaping ")

        // Symbol-forging fallback (see README.md's "Confirmed-unfixable stub
        // categories" for the full investigation record): for a handful of
        // frameworks, the remaining first-pass stubs are all confirmed structurally
        // blocked -- associated-type-protocol / retroactive-conformance witness
        // tables that plain swiftc never externally links, opaque-return-type
        // descriptors, toolchain mangling/accessor-kind skew, unguessable hidden
        // protocol requirements, and platform/module-resolution mismatches -- none
        // reproducible by ANY source-level declaration shape (confirmed via minimal
        // repros for each category). Rather than hand-listing every such symbol per
        // framework, selfAlignInterface() compiles this code, diffs the result against
        // the real expected export set, and appends one @_silgen_name-tagged dummy
        // public func per symbol still missing -- driven with --self-align by
        // verify_public.py, off by default for private-framework generation.
        if parser.selfAlignEnabled {
            c = selfAlignInterface(code: c, parser: parser, tbdPath: parser.tbdPath, rawCode: code)
        }

        return c
    }

    /// Rewrites `Mod.Mod` -> `Mod` for imported modules whose top-level type shares the
    /// module's own name (e.g. `ShaderGraph.ShaderGraph`), since in Swift `Mod.Mod` fails
    /// with `'Mod' is not a member type of struct 'Mod.Mod'`.
    static func simplifyModuleShadowedSameNameTypes(_ code: String, parser: Parser) -> String {
        let skippedMods: Set<String> = ["Swift", "Foundation", "ObjectiveC", "__C", parser.defaultModule]
        var candidateMods = Set(parser.modules.keys)
        candidateMods.formUnion(parser.referencedModules)
        candidateMods.formUnion(parser.discoveredNamespaces)
        for line in code.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("import ") {
                let mod = String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                if !mod.isEmpty { candidateMods.insert(mod) }
            }
        }
        let shadowedMods = candidateMods.sorted().filter { mod in
            !skippedMods.contains(mod) &&
            parser.modules[parser.defaultModule]?.nestedTypes[mod] == nil
        }
        guard !shadowedMods.isEmpty else { return code }
        var regexes: [(mod: String, regex: NSRegularExpression)] = []
        for mod in shadowedMods {
            let em = NSRegularExpression.escapedPattern(for: mod)
            if let r = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_.])\(em)\\.\(em)(?![A-Za-z0-9_])", options: []) {
                regexes.append((mod, r))
            }
        }
        guard !regexes.isEmpty else { return code }
        var rewrittenMods = Set<String>()
        var lines = code.components(separatedBy: "\n").map { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("import ") || trimmed.hasPrefix("@_exported ") {
                return line
            }
            var updated = line
            for (mod, r) in regexes {
                let ns = updated as NSString
                let next = r.stringByReplacingMatches(in: updated, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: mod)
                if next != updated {
                    rewrittenMods.insert(mod)
                    updated = next
                }
            }
            return updated
        }
        var stubRefs = [String: Set<String>]()
        for mod in rewrittenMods.sorted() {
            let em = NSRegularExpression.escapedPattern(for: mod)
            guard let refReg = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_.])\(em)\\.((?!\(em)(?![A-Za-z0-9_]))[A-Za-z_][A-Za-z0-9_.]*)", options: []) else { continue }
            var modStubs = Set<String>()
            lines = lines.map { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("import ") || trimmed.hasPrefix("@_exported ") {
                    return line
                }
                let ns = line as NSString
                let matches = refReg.matches(in: line, options: [], range: NSRange(location: 0, length: ns.length))
                guard !matches.isEmpty else { return line }
                var updated = line
                for m in matches.reversed() {
                    guard let wholeRange = Range(m.range, in: updated),
                          let restRange = Range(m.range(at: 1), in: updated) else { continue }
                    let rest = String(updated[restRange])
                    let firstSeg = rest.components(separatedBy: ".").first ?? rest
                    if parser.modules[parser.defaultModule]?.nestedTypes[firstSeg] == nil {
                        modStubs.insert("\(mod).\(rest)")
                        updated.replaceSubrange(wholeRange, with: rest)
                    }
                }
                return updated
            }
            if !modStubs.isEmpty {
                stubRefs[mod] = modStubs
            }
        }
        for mod in rewrittenMods.sorted() {
            let tbdKind = resolveDependencyTypeKinds(moduleName: mod, sdkRoot: ConfigManager.sdkRoot)[mod] ?? "struct"
            let importKind = ["class", "enum", "protocol", "struct"].contains(tbdKind) ? tbdKind : "struct"
            let importStmt = "import \(importKind) \(mod).\(mod)"
            var insertAt = 0
            if !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == importStmt }) {
                if let idx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "import \(mod)" }) {
                    lines.insert(importStmt, at: idx + 1)
                    insertAt = idx + 2
                } else {
                    lines.insert(importStmt, at: 0)
                    insertAt = 1
                }
            } else if let idx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == importStmt }) {
                insertAt = idx + 1
            }
            if let refs = stubRefs[mod] {
                for ref in refs.sorted().reversed() {
                    lines.insert("// @stub-type: \(ref)", at: insertAt)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func shieldAndNormalizeModulePrefixes(_ code: String, parser: Parser) -> String {
        var c = code
        // Shield conflict-prone system types from prefix-stripping in postProcess
        c = c.replacingOccurrences(of: "Foundation.FormatStyle", with: "___FOUNDATION_SHIELDED_FormatStyle___")
        c = c.replacingOccurrences(of: "Swift.Slice", with: "___SWIFT_SHIELDED_Slice___")

        // Remove DistributedActorSystemError from conformances. Order matters: the
        // ": X, Rest" case must run before the "X, " / ", X" cases below, otherwise a leading
        // conformance (": Distributed.DistributedActorSystemError, Swift.Error") loses only the
        // type name and leaves a dangling ": , Swift.Error" (invalid — "expected type").
        c = c.replacingOccurrences(of: ": Distributed.DistributedActorSystemError, ", with: ": ")
        c = c.replacingOccurrences(of: ", Distributed.DistributedActorSystemError", with: "")
        c = c.replacingOccurrences(of: ": Distributed.DistributedActorSystemError", with: ":")

        c = c.replacingOccurrences(of: "OS_dispatch_queue", with: "DispatchQueue")
        // Remove redundant current module prefix to avoid self-referencing, and ObjectiveC.
        c = c.replaceWordDot(parser.defaultModule, with: "")
        c = c.replacingOccurrences(of: "ObjectiveC.", with: "")

        // Handle Foundation and Swift more carefully to avoid "typealias NSCoder = NSCoder"
        c = c.replacingOccurrences(of: ": Foundation.", with: ": ___FOUNDATION___")
        c = c.replacingOccurrences(of: "-> Foundation.", with: "-> ___FOUNDATION___")
        c = c.replacingOccurrences(of: "Array<Foundation.", with: "Array<___FOUNDATION___")
        c = c.replacingOccurrences(of: "Optional<Foundation.", with: "Optional<___FOUNDATION___")
        c = c.replacingOccurrences(of: "= Foundation.", with: "= ___FOUNDATION___")

        c = c.replaceWordDot("Foundation", with: "")
        c = c.replacingOccurrences(of: "___FOUNDATION___", with: "Foundation.")

        var standardShadowedTypes = ["Float", "Double", "Int", "String", "Bool", "Error"].filter { parser.discoveredConcreteTypes.contains($0) }
        // Decoder/Encoder are always shielded since generated code always references them by
        // full name. Sequence is shielded too: Combine declares its own nested type also named
        // "Sequence" (Publishers.Sequence), which shadows Swift.Sequence — without shielding,
        // the blanket `Swift.` prefix strip below turns a `Swift.Sequence` constraint bound into
        // a bare, self-referential `Sequence` bound.
        standardShadowedTypes.append(contentsOf: ["Decoder", "Encoder", "Sequence", "Result", "Clock"])
        for type in standardShadowedTypes {
            c = c.replacingOccurrences(of: "Swift.\(type)", with: "___SWIFT_SHIELDED_\(type)___")
        }

        c = c.replaceWordDot("Swift", with: "")

        for type in standardShadowedTypes {
            c = c.replacingOccurrences(of: "___SWIFT_SHIELDED_\(type)___", with: "Swift.\(type)")
        }

        // Handle AnySequence
        c = c.replaceWordWithoutGeneric("AnySequence", with: "AnySequence<Any>")
        return c
    }

    static func applyGenericSyntaxCleanupPassOne(_ code: String) -> String {
        var c = code
        // Fix prefix/postfix operators
        c = c.fixPrefixAndPostfixOperators()

        // Clean up invalid generic method declarations or erasures (only if followed by '(')
        c = c.stripAnyGenericApplicationBeforeParen()

        // Fix: `<Any: P>`, `<each Any>`, `<Self: P>` generic-parameter-NAME clauses on
        // func/init/subscript/associatedtype declarations (Any/Self are Swift keywords and
        // cannot name a generic parameter). Line-scoped to declarations only.
        c = c.removeInvalidAnyGenericClauses()

        // Fix: `associatedtype Result<Any, Error>` — associated types can't be generic.
        // Strip the `<...>` clause after the associatedtype name.
        if let regex = try? NSRegularExpression(
            pattern: "(associatedtype\\s+[A-Za-z_][A-Za-z0-9_]*)<[^>]*>", options: []) {
            c = regex.stringByReplacingMatches(
                in: c, range: NSRange(c.startIndex..<c.endIndex, in: c), withTemplate: "$1")
        }

        // Fix: Category B — `Predicate<Pack {` / `<Pack{...}>` parameter pack truncation.
        // Swift parameter packs produce `Pack{T...}` in the demangled output which we can't
        // fully reconstruct; replace with `Any` as an existential fallback.
        // `Pack{...}` may appear at any position inside a generic arg list, e.g.:
        //   `Predicate<Pack{A}>` → `Predicate<Any>`
        //   `Configuration<A, Pack{repeat B}>` → `Configuration<A, Any>`
        if let regex = try? NSRegularExpression(
            pattern: "\\bPack\\s*\\{[^}]*\\}", options: []) {
            c = regex.stringByReplacingMatches(
                in: c, range: NSRange(c.startIndex..<c.endIndex, in: c), withTemplate: "Any")
        }
        // Truncated form `<Pack ` or `<Pack\n` (trailing brace is actually the getter body):
        // replace `TypeName<Pack ` with `TypeName<Any> ` on each line
        var packLines = c.components(separatedBy: "\n")
        packLines = packLines.map { line in
            guard line.contains("<Pack") else { return line }
            if let r = line.range(of: "<Pack") {
                let suffix = line[r.upperBound...]
                if suffix.hasPrefix("{") || suffix.hasPrefix(" {") || suffix.hasPrefix("\n") || suffix.isEmpty {
                    return line.replacingCharacters(in: r, with: "<Any>")
                }
            }
            return line
        }
        c = packLines.joined(separator: "\n")

        // Fix: `throws (Any)` / `throws(Any)` -> `throws (any Swift.Error)`
        if let throwsAnyRegex = try? NSRegularExpression(pattern: #"\bthrows\s*\(\s*Any\s*\)"#, options: []) {
            c = throwsAnyRegex.stringByReplacingMatches(
                in: c, range: NSRange(c.startIndex..<c.endIndex, in: c), withTemplate: "throws (any Swift.Error)")
        }

        // Fix: misplaced `@Sendable` on a function name (`func accept@Sendable(`)
        if let sendableNameRegex = try? NSRegularExpression(pattern: #"(\bfunc\s+[A-Za-z_`][A-Za-z0-9_`]*)@Sendable\("#, options: []) {
            c = sendableNameRegex.stringByReplacingMatches(
                in: c, range: NSRange(c.startIndex..<c.endIndex, in: c), withTemplate: "$1(")
        }

        // Fix: parenthesize unparenthesized protocol compositions before `.Type` / `.Protocol`
        if let compTypeRegex = try? NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9_.(])([A-Za-z_][A-Za-z0-9_.]*(?:\s*&\s*[A-Za-z_][A-Za-z0-9_.]*)+)\.(Type|Protocol)\b"#,
            options: []) {
            c = compTypeRegex.stringByReplacingMatches(
                in: c, range: NSRange(c.startIndex..<c.endIndex, in: c), withTemplate: "($1).$2")
        }

        return c
    }

    // A real `actor` conforming to a protocol whose requirements take a plain (non-Sendable)
    // class parameter compiles fine in the real framework (the real class is presumably
    // thread-safe in a way its TBD conformance list never states), but Swift 6 strict
    // concurrency rejects our mock reproduction outright: "non-Sendable parameter type ... cannot
    // be sent ... into actor-isolated implementation". Confirmed via TokenGenerationInference's
    // CacheExpertExpertCache/FileBackedExpertCache actors (both : IFPExpertCache), whose
    // terminate(denseBufferHandle:)/load(denseBuffer:...) requirements take the plain classes
    // DenseBufferHandle/DenseBuffer. Since every method body here is a mock (fatalError() or a
    // trivial default), there's no real concurrency to protect against -- scan every `actor`
    // body for bare class-name references and mark the matching class declarations
    // `@unchecked Sendable` wherever they aren't already, rather than hand-patching each
    // occurrence as it's discovered.
    static func markActorParameterClassesUncheckedSendable(_ code: String) -> String {
        guard let actorRegex = try? NSRegularExpression(pattern: "\\bactor \\w+(?:<[^>]*>)?(?::[^{]+)? \\{") else { return code }
        let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)
        var actorBodies = ""
        for m in actorRegex.matches(in: code, options: [], range: nsRange) {
            guard let headerRange = Range(m.range, in: code) else { continue }
            var depth = 1
            var idx = headerRange.upperBound
            while idx < code.endIndex {
                if code[idx] == "{" { depth += 1 }
                else if code[idx] == "}" {
                    depth -= 1
                    if depth == 0 { break }
                }
                idx = code.index(after: idx)
            }
            actorBodies += code[headerRange.upperBound..<idx]
        }
        guard !actorBodies.isEmpty else { return code }

        guard let classRegex = try? NSRegularExpression(pattern: "((?:@_fixed_layout )?public (?:class|struct) (\\w+)(?:<[^>]*>)?)(: [^{\\n]+)? \\{") else { return code }
        var result = code
        let resultRange = NSRange(result.startIndex..<result.endIndex, in: result)
        for m in classRegex.matches(in: result, options: [], range: resultRange).reversed() {
            guard let nameRange = Range(m.range(at: 2), in: result) else { continue }
            let className = String(result[nameRange])
            guard actorBodies.containsWord(className) else { continue }
            let inheritanceRange = m.range(at: 3)
            if inheritanceRange.location == NSNotFound {
                guard let headerRange = Range(m.range(at: 1), in: result) else { continue }
                result.insert(contentsOf: ": @unchecked Sendable", at: headerRange.upperBound)
            } else if let inheritRange = Range(inheritanceRange, in: result), !result[inheritRange].contains("Sendable") {
                result.insert(contentsOf: ", @unchecked Sendable", at: inheritRange.upperBound)
            }
        }
        return result
    }

    // An actor's stored/computed properties are isolated by default. If the actor conforms to a
    // protocol whose matching property requirement is a plain `{ get }` (no `async`), that
    // requirement is nonisolated -- so the conformance itself crosses actor isolation unless the
    // conforming property is explicitly marked `nonisolated` [#ConformanceIsolation].
    static func markActorPropertiesSatisfyingNonisolatedRequirements(_ code: String) -> String {
        guard let actorRegex = try? NSRegularExpression(pattern: "\\bactor (\\w+)(?:<[^>]*>)?: ([^{\\n]+) \\{") else { return code }
        var result = code

        func bodyRange(after headerEnd: String.Index, in s: String) -> Range<String.Index>? {
            var depth = 1
            var idx = headerEnd
            while idx < s.endIndex {
                if s[idx] == "{" { depth += 1 }
                else if s[idx] == "}" {
                    depth -= 1
                    if depth == 0 { return headerEnd..<idx }
                }
                idx = s.index(after: idx)
            }
            return nil
        }

        // Walk actors back-to-front so each replaceSubrange leaves not-yet-visited ranges untouched.
        let nsRange = NSRange(result.startIndex..<result.endIndex, in: result)
        for actorMatch in actorRegex.matches(in: result, options: [], range: nsRange).reversed() {
            guard let headerRange = Range(actorMatch.range, in: result),
                  let conformanceRange = Range(actorMatch.range(at: 2), in: result),
                  let actorBody = bodyRange(after: headerRange.upperBound, in: result) else { continue }
            let conformances = result[conformanceRange].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            var nonisolatedPropertyNames = Set<String>()
            for proto in conformances {
                guard let protoRegex = try? NSRegularExpression(pattern: "\\bprotocol \(NSRegularExpression.escapedPattern(for: proto))(?:<[^>]*>)?(?::[^{\\n]+)? \\{") else { continue }
                let fullRange = NSRange(result.startIndex..<result.endIndex, in: result)
                guard let protoMatch = protoRegex.firstMatch(in: result, options: [], range: fullRange),
                      let protoHeaderRange = Range(protoMatch.range, in: result),
                      let protoBody = bodyRange(after: protoHeaderRange.upperBound, in: result) else { continue }
                let body = result[protoBody]
                guard let propRegex = try? NSRegularExpression(pattern: "\\bvar (\\w+): [^{\\n]+ \\{ get \\}") else { continue }
                let bodyNSRange = NSRange(body.startIndex..<body.endIndex, in: body)
                for pm in propRegex.matches(in: String(body), options: [], range: bodyNSRange) {
                    guard let nameRange = Range(pm.range(at: 1), in: body) else { continue }
                    nonisolatedPropertyNames.insert(String(body[nameRange]))
                }
            }
            guard !nonisolatedPropertyNames.isEmpty else { continue }
            let bodyText = result[actorBody]
            guard let implRegex = try? NSRegularExpression(pattern: "(?<!nonisolated )public (?:final )?var (\\w+):[^{\\n]+ \\{ get \\{") else { continue }
            let bodyNSRange = NSRange(bodyText.startIndex..<bodyText.endIndex, in: bodyText)
            var newBody = String(bodyText)
            for m in implRegex.matches(in: String(bodyText), options: [], range: bodyNSRange).reversed() {
                guard let nameRange = Range(m.range(at: 1), in: bodyText), nonisolatedPropertyNames.contains(String(bodyText[nameRange])),
                      let wholeRange = Range(m.range, in: newBody) else { continue }
                newBody.insert(contentsOf: "nonisolated ", at: wholeRange.lowerBound)
            }
            result.replaceSubrange(actorBody, with: newBody)
        }
        return result
    }

    static func applyObjCAndFoundationRenames(_ code: String, parser: Parser) -> String {
        var c = code
        // Rewrite dotted-qualified references to an implementation-detail module's umbrella
        // (see Self.implementationDetailUmbrellas) -- substituting the import alone leaves
        // literal `AppIntentsTypeSupport.SomeType`-style references unresolvable.
        for (detail, umbrella) in Self.implementationDetailUmbrellas where umbrella != parser.defaultModule {
            c = c.replacingOccurrences(of: "\(detail).", with: "\(umbrella).")
        }
        // Fix: ObjC→Swift type renames.
        c = c.replaceWord("CTFontRef", with: "CTFont")
        c = c.replaceWord("NSByteCountFormatter", with: "ByteCountFormatter")
        c = c.replaceWord("SPRect3D", with: "Rect3D")
        c = c.replaceWord("SPAffineTransform3D", with: "AffineTransform3D")
        c = c.replacingOccurrences(of: "NSBundle", with: "Bundle")
        c = c.replacingOccurrences(of: "OS_os_log", with: "OSLog")
        c = c.replacingOccurrences(of: "NSUnitConverter", with: "UnitConverter")
        c = c.replacingOccurrences(of: "NSProgress", with: "Progress")
        c = c.replaceWord("NSComparisonResult", with: "ComparisonResult")
        c = c.replaceWord("NSFileProtectionType", with: "FileProtectionType")
        c = c.replaceWord("NSNotificationName", with: "NSNotification.Name")
        c = c.replaceWord("NSUndoManager", with: "UndoManager")
        c = c.replaceWord("NSValueTransformer", with: "ValueTransformer")
        c = c.replaceWord("SecKeyRef", with: "SecKey")
        c = c.replaceWord("SecAccessControlRef", with: "SecAccessControl")
        c = c.replaceWord("SecCertificateRef", with: "SecCertificate")
        c = c.replaceWord("SecCodeRef", with: "SecCode")
        c = c.replaceWord("SecIdentityRef", with: "SecIdentity")
        c = c.replaceWord("SecStaticCodeRef", with: "SecStaticCode")
        c = c.replaceWord("SecTaskRef", with: "SecTask")
        c = c.replaceWord("SecTrustRef", with: "SecTrust")
        c = c.replaceWord("CGContextRef", with: "CGContext")
        c = c.replaceWord("NSFileHandle", with: "FileHandle")
        c = c.replaceWord("NSFileWrapper", with: "FileWrapper")
        c = c.replaceWord("NSURLResponse", with: "URLResponse")
        c = c.replaceWord("NSURLAuthenticationChallenge", with: "URLAuthenticationChallenge")
        c = c.replaceWord("CP_OBJECT_cp_layer_renderer", with: "LayerRenderer")
        if parser.modules[parser.defaultModule]?.nestedTypes["CP_OBJECT_cp_layer_renderer"]?.isObjcBridged == true,
           c.containsWord("LayerRenderer"),
           !c.contains("typealias LayerRenderer") {
            c += "\npublic typealias LayerRenderer = CP_OBJECT_cp_layer_renderer\n"
        }
        c = c.replaceWord("NSFileAttributeKey", with: "FileAttributeKey")
        c = c.replaceWord("CVPixelBufferPoolRef", with: "CVPixelBufferPool")
        c = c.replaceWord("CGImageSourceRef", with: "CGImageSource")
        c = c.replaceWord("CGImageMetadataRef", with: "CGImageMetadata")
        c = c.replaceWord("CGDataProviderRef", with: "CGDataProvider")
        c = c.replaceWord("CGImageDestinationRef", with: "CGImageDestination")
        c = c.replaceWord("CFDataRef", with: "CFData")
        c = c.replaceWord("CFUUIDRef", with: "CFUUID")
        c = c.replaceWord("ASAuthorizationControllerRequestOptions", with: "ASAuthorizationController.RequestOptions")
        if parser.defaultModule != "AuthenticationServices" {
            c = c.replaceWord("ASWebAuthenticationSessionCallback", with: "ASWebAuthenticationSession.Callback")
        }
        c = c.replaceWord("CFAttributedStringRef", with: "CFAttributedString")
        c = c.replaceWord("NSAttributedStringKey", with: "NSAttributedString.Key")
        c = c.replaceWord("CFUserNotificationRef", with: "CFUserNotification")
        c = c.replaceWord("OS_os_activity", with: "AnyObject")
        c = c.replacingOccurrences(of: "sending __owned ", with: "__owned sending ")
        c = c.replaceWord("NSHTTPURLResponse", with: "HTTPURLResponse")
        c = c.replaceWord("NSNotificationCenter", with: "NotificationCenter")
        c = c.replaceWord("NSDistributedNotificationCenter", with: "DistributedNotificationCenter")
        c = c.replaceWord("NSLocaleLanguageDirection", with: "NSLocale.LanguageDirection")
        if parser.defaultModule != "Security" {
            c = c.replaceWord("SecPolicyRef", with: "SecPolicy")
        }
        if (parser.referencedModules.contains("Spatial") || parser.discoveredNamespaces.contains("Spatial") || c.containsWord("SPVector3D") || c.containsWord("SPPose3D") || c.containsWord("SPPoint3D") || c.containsWord("SPAxis") || c.containsWord("SPProjectiveTransform3D") || c.containsWord("ProjectiveTransform3D")) && parser.defaultModule != "Spatial" && parser.defaultModule != "Charts" {
            c = c.replaceWord("SPAngle", with: "Angle2D")
            c = c.replaceWord("SPAxis", with: "Axis3D")
        }
        // NSXPCConnectionOptions was obsoleted in Swift 3 -- the ABI-visible C enum name still
        // demangles to the bare ObjC name, but the current SDK only exposes it nested as
        // NSXPCConnection.Options.
        c = c.replaceWord("NSXPCConnectionOptions", with: "NSXPCConnection.Options")
        c = Self.replaceSynthesizedErrorStructs(c)
        if let cMod = parser.modules["__C"] {
            for type in cMod.nestedTypes.values.sorted(by: { $0.name < $1.name }) where type.name.hasSuffix("ErrorCode") && type.name.count > 9 {
                let errorName = String(type.name.dropLast(4))
                let escapedErr = NSRegularExpression.escapedPattern(for: errorName)
                if parser.isSelfOwnedObjCTypeName(errorName) &&
                   c.range(of: "\\b(?:struct|class|enum|protocol|typealias)\\s+\(escapedErr)\\b", options: .regularExpression) == nil &&
                   c.containsWord(errorName) {
                    c += "\npublic struct \(errorName): Swift.Error, Hashable, Sendable {}\n"
                }
            }
        }
        c = Self.stripPrivateDiscriminators(c)
        c = Self.dropDollarPrefixedMembers(c)
        // CSSearchQuerySourceOptions was renamed/nested into CSSearchQueryContext.SourceOptions,
        // but the ABI-visible symbol still demangles to the old flat name.
        c = c.replaceWord("CSSearchQuerySourceOptions", with: "CSSearchQueryContext.SourceOptions")
        c = c.replaceWord("NSFileManager", with: "FileManager")

        // Fix: CryptoKit's HKDF is actually generic (`struct HKDF<H> where H: HashFunction`),
        // but no ABI symbol ever applies a generic argument directly to the type itself (only
        // indirectly, via `extract`'s return type `HashedAuthenticationCode<H>`), so our
        // generic-parameter discovery pass never marks it generic. `extract`'s two overloads
        // reference the never-declared bare `HashedAuthenticationCode<GenericA>`/
        // `HashedAuthenticationCode<A>` — one wrongly reusing the method's own DataProtocol
        // placeholder, the other referencing an undeclared struct-scope `A`. Make HKDF generic
        // and fix both `extract` overloads to return `HashedAuthenticationCode` parameterized by
        // HKDF's own generic parameter, matching the real module.
        if parser.defaultModule == "CryptoKit" {
            c = Self.postProcessCryptoKit(c, parser: parser)
        }

        // Fix: CryptoKit's Digest/MessageAuthenticationCode `==<A1>(_ arg1: Any, _ arg2: A1)`
        // is a mis-demangled `==<A1>(Self, A1)` — the demangler's first parameter loses its
        // Self-typed identity and gets simplified down to the generic-placeholder fallback
        // `Any`, but a `==` overload defined in a protocol extension must have at least one
        // parameter of the exact type `Self`.
        c = c.replacingOccurrences(
            of: "public static func ==<A1>(_ arg1: Any, _ arg2: A1) -> Swift.Bool where A1: DataProtocol { fatalError() }",
            with: "public static func ==<A1>(_ arg1: Self, _ arg2: A1) -> Swift.Bool where A1: DataProtocol { fatalError() }")
        c = c.replaceWord("NSDecimal", with: "Decimal")
        c = c.replaceWord("CGImageRef", with: "CGImage")
        c = c.replaceWord("CGMutablePathRef", with: "CGMutablePath")
        c = c.replaceWord("CGPathRef", with: "CGPath")
        c = c.replaceWord("CGColorRef", with: "CGColor")
        c = c.replaceWord("CGColorSpaceRef", with: "CGColorSpace")
        c = c.replaceWord("CGRenderingBufferProviderRef", with: "CGRenderingBufferProvider")
        c = c.replaceWord("CGPDFStructureElementRef", with: "CGPDFStructureElement")
        c = c.replaceWord("CGLayerRef", with: "CGLayer")
        c = c.replaceWord("CGEventRef", with: "CGEvent")
        c = c.replaceWord("CFStringRef", with: "CFString")
        c = c.replaceWord("CFArrayRef", with: "CFArray")
        c = c.replaceWord("CFBooleanRef", with: "CFBoolean")
        c = c.replaceWord("CFDateRef", with: "CFDate")
        c = c.replaceWord("CFNumberRef", with: "CFNumber")
        c = c.replaceWord("CFSetRef", with: "CFSet")
        c = c.replaceWord("CFURLRef", with: "CFURL")
        c = c.replaceWord("NSTimer", with: "Timer")
        c = c.replaceWord("NSRunLoop", with: "RunLoop")
        c = c.replaceWord("OS_dispatch_source_timer", with: "DispatchSourceTimer")
        c = c.replaceWord("CMFormatDescriptionRef", with: "CMFormatDescription")
        c = c.replaceWord("CMBlockBufferRef", with: "CMBlockBuffer")
        c = c.replaceWord("CMSampleBufferRef", with: "CMSampleBuffer")
        c = c.replaceWord("CMBufferQueueRef", with: "CMBufferQueue")
        c = c.replaceWord("CMClockRef", with: "CMClock")
        c = c.replaceWord("CMTimebaseRef", with: "CMTimebase")
        c = c.replaceWord("CMSimpleQueueRef", with: "CMSimpleQueue")
        if parser.defaultModule == "CoreMedia" {
            c = c.replaceWord("CMTagCategory", with: "__CMTagCategory")
            c = c.replaceWord("CMTagCollectionRef", with: "__CMTagCollection")
            c = c.replaceWord("CMTaggedBufferGroupRef", with: "__CMTaggedBufferGroup")
            if c.containsWord("CVRawAttachmentBearer") && !c.contains("protocol CVRawAttachmentBearer") {
                c += "\npublic protocol CVRawAttachmentBearer {}\n"
            }
        }
        if parser.defaultModule == "CoreGraphics" {
            c = c.replacingOccurrences(of: "public struct CGFloat: NearlyEquatable {", with: "extension CoreFoundation.CGFloat: NearlyEquatable {")
            if c.containsWord("CGRegionRef") && c.range(of: #"\b(?:struct|class|enum|protocol|typealias)\s+CGRegionRef\b"#, options: .regularExpression) == nil {
                c += "\npublic typealias CGRegionRef = OpaquePointer\n"
            }
        }
        c = c.replaceWord("SPRotation3D", with: "Rotation3D")
        c = c.replaceWord("SPVector3D", with: "Vector3D")
        c = c.replaceWord("SPRotation3DFloat", with: "Rotation3DFloat")
        c = c.replaceWord("SPPose3DFloat", with: "Pose3DFloat")
        c = c.replaceWord("SPPoint3DFloat", with: "Point3DFloat")
        c = c.replaceWord("SPProjectiveTransform3D", with: "ProjectiveTransform3D")
        c = c.replaceWord("SPProjectiveTransform3DFloat", with: "ProjectiveTransform3DFloat")
        c = c.replaceWord("AVCaptureDeviceType", with: "AVCaptureDevice.DeviceType")
        c = c.replaceWord("AVCaptureDevicePosition", with: "AVCaptureDevice.Position")
        c = c.replaceWord("IOHIDUserDeviceRef", with: "IOHIDUserDevice")
        c = c.replaceWord("NSDimension", with: "Dimension")
        c = c.replaceWord("CFDictionaryRef", with: "CFDictionary")
        c = c.replaceWord("CFAllocatorRef", with: "CFAllocator")
        c = c.replaceWord("NSDataReadingOptions", with: "NSData.ReadingOptions")
        c = c.replaceWord("URLSessionAuthChallengeDisposition", with: "URLSession.AuthChallengeDisposition")
        c = c.replaceWord("NSURLSessionAuthChallengeDisposition", with: "URLSession.AuthChallengeDisposition")
        c = c.replaceWord("NSURLCredential", with: "URLCredential")
        c = c.replaceWord("NSURLProtectionSpace", with: "URLProtectionSpace")
        c = c.replaceWord("NSOperation", with: "Operation")
        c = c.replaceWord("NSControlSize", with: "NSControl.ControlSize")
        c = c.replaceWord("NSImageSymbolScale", with: "NSImage.SymbolScale")
        c = c.replaceWord("NSFontWeight", with: "NSFont.Weight")
        c = c.replaceWord("NSEventModifierFlags", with: "NSEvent.ModifierFlags")
        c = c.replaceWord("NSWindowButton", with: "NSWindow.ButtonType")
        c = c.replaceWord("NSTableViewAnimationOptions", with: "NSTableView.AnimationOptions")
        c = c.replaceWord("NSAccessibilityAttributeName", with: "NSAccessibility.Attribute")
        c = c.replaceWord("NSGestureRecognizerState", with: "NSGestureRecognizer.State")
        c = c.replaceWord("NSFontCollectionActionTypeKey", with: "NSFontCollection.ActionTypeKey")
        c = c.replaceWord("NSFontCollectionVisibility", with: "NSFontCollection.Visibility")
        c = c.replaceWord("NSPopoverCloseReasonValue", with: "NSPopover.CloseReason")
        if let dottedAliasReg = try? NSRegularExpression(pattern: #"(?m)^public typealias [A-Za-z_][A-Za-z0-9_]*\.[A-Za-z0-9_.]+ = .*\n?"#, options: []) {
            let ns = c as NSString
            c = dottedAliasReg.stringByReplacingMatches(in: c, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "")
        }
        c = c.replaceWord("SPPose3D", with: "Pose3D")
        c = c.replaceWord("SPRay3D", with: "Ray3D")
        c = c.replaceWord("CFErrorRef", with: "CFError")
        c = c.replaceWord("CVBufferRef", with: "CVBuffer")
        // NSUnit* subclasses were renamed to Unit* in Swift; remove any locally-emitted
        // stub declarations for them BEFORE renaming (they shadow Foundation's real Unit subclasses).
        for nsUnitType in ["NSUnit", "NSUnitAcceleration", "NSUnitAngle", "NSUnitArea", "NSUnitConcentrationMass",
                           "NSUnitDispersion", "NSUnitDuration", "NSUnitElectricCharge", "NSUnitElectricCurrent",
                           "NSUnitElectricPotentialDifference", "NSUnitElectricResistance", "NSUnitEnergy",
                           "NSUnitFrequency", "NSUnitFuelEfficiency", "NSUnitIlluminance", "NSUnitInformationStorage",
                           "NSUnitLength", "NSUnitMass", "NSUnitPower", "NSUnitPressure", "NSUnitSpeed",
                           "NSUnitTemperature", "NSUnitVolume"] {
            c = c.replacingOccurrences(of: "public class \(nsUnitType):", with: "// Foundation type: \(nsUnitType):")
            c = c.replacingOccurrences(of: "public struct \(nsUnitType):", with: "// Foundation type: \(nsUnitType):")
        }

        // NSUnit* subclasses were renamed to Unit* in Swift. NSUnit itself (the base class,
        // e.g. Measurement<NSUnit>'s generic argument) renames to bare "Unit" — must run AFTER
        // the specific NSUnit<Dimension> renames above/below so "NSUnitLength" isn't partially
        // matched and renamed to "UnitLength" via the "NSUnit"->"Unit" rule first.
        for (old, new) in [
            ("NSUnitAcceleration", "UnitAcceleration"), ("NSUnitAngle", "UnitAngle"),
            ("NSUnitArea", "UnitArea"), ("NSUnitConcentrationMass", "UnitConcentrationMass"),
            ("NSUnitDispersion", "UnitDispersion"), ("NSUnitDuration", "UnitDuration"),
            ("NSUnitElectricCharge", "UnitElectricCharge"), ("NSUnitElectricCurrent", "UnitElectricCurrent"),
            ("NSUnitElectricPotentialDifference", "UnitElectricPotentialDifference"),
            ("NSUnitElectricResistance", "UnitElectricResistance"), ("NSUnitEnergy", "UnitEnergy"),
            ("NSUnitFrequency", "UnitFrequency"), ("NSUnitFuelEfficiency", "UnitFuelEfficiency"),
            ("NSUnitIlluminance", "UnitIlluminance"), ("NSUnitInformationStorage", "UnitInformationStorage"),
            ("NSUnitLength", "UnitLength"), ("NSUnitMass", "UnitMass"), ("NSUnitPower", "UnitPower"),
            ("NSUnitPressure", "UnitPressure"), ("NSUnitSpeed", "UnitSpeed"),
            ("NSUnitTemperature", "UnitTemperature"), ("NSUnitVolume", "UnitVolume"),
            ("NSUnit", "Unit"),
        ] as [(String, String)] {
            c = c.replaceWord(old, with: new)
        }
        return c
    }

    static func applyPropertyWrapperAndCollectionFixups(_ code: String) -> String {
        var c = code
        // Fix: `var $foo` — `$` prefix is reserved for projected values of property wrappers.
        // The real symbol is the projected value (e.g. Published<T>.Publisher). Rename to avoid
        // the reserved-name error while still emitting the symbol.
        c = c.replacingOccurrences(of: " var $", with: " var _proj_")

        // Fix: `struct [A]: Protocol` — an extension on Array<A> was emitted as a struct.
        // Drop these lines; the conformance is provided by the real framework at runtime.
        c = c.stripBogusArrayExtensionStructs()

        // Fix: `TypeName<A><A, A1>` double-generic — method-level generic was appended alongside
        // a struct-level generic. Merge consecutive `<X><Y>` into `<X>` (keep only the first).
        var mergeChanged = true
        while mergeChanged {
            mergeChanged = false
            var searchIdx = c.startIndex
            while let ltRange = c.range(of: "><", range: searchIdx..<c.endIndex) {
                // Found `><` — check if both sides are generic brackets
                // Find the opening `<` for the first bracket
                var depth = 0
                var firstOpen: String.Index? = nil
                var scanBack = ltRange.lowerBound
                while scanBack >= c.startIndex {
                    if c[scanBack] == ">" { depth += 1 }
                    else if c[scanBack] == "<" {
                        depth -= 1
                        if depth == 0 { firstOpen = scanBack; break }
                    }
                    if scanBack == c.startIndex { break }
                    scanBack = c.index(before: scanBack)
                }
                // Find the closing `>` for the second bracket
                depth = 0
                var secondClose: String.Index? = nil
                var scanFwd = c.index(before: ltRange.upperBound)  // the `<`
                while scanFwd < c.endIndex {
                    if c[scanFwd] == "<" { depth += 1 }
                    else if c[scanFwd] == ">" { depth -= 1; if depth == 0 { secondClose = scanFwd; break } }
                    scanFwd = c.index(after: scanFwd)
                }
                if let fo = firstOpen, let sc = secondClose {
                    // Check: the char before firstOpen is a valid type-name char
                    var isTypeGeneric = false
                    if fo > c.startIndex {
                        let prev = c[c.index(before: fo)]
                        isTypeGeneric = prev.isLetter || prev.isNumber || prev == "_"
                    }
                    if isTypeGeneric {
                        // Remove the second `<...>` bracket: from the `<` to `>` (inclusive)
                        // ltRange = range of `><` — upperBound-1 is the `<` of second bracket
                        let secondOpen = c.index(before: ltRange.upperBound)
                        c.removeSubrange(secondOpen...sc)
                        mergeChanged = true
                        break
                    }
                }
                searchIdx = ltRange.upperBound
            }
        }
        return c
    }

    static func stripInvalidAnyGenericArguments(_ code: String) -> String {
        var c = code
        // Fix `Any<T>` — `Any` followed by generic args is invalid, strip the generic.
        // Use depth-aware loop to correctly handle nested generics like `Any<Any<T>>`.
        var anyGenChanged = true
        while anyGenChanged {
            anyGenChanged = false
            var anySearch = c.startIndex
            while let anyRange = c.range(of: "Any<", range: anySearch..<c.endIndex) {
                // Check word boundary before `Any`
                var isWordBefore = false
                if anyRange.lowerBound > c.startIndex {
                    let prev = c[c.index(before: anyRange.lowerBound)]
                    isWordBefore = prev.isLetter || prev.isNumber || prev == "_"
                }
                if isWordBefore { anySearch = anyRange.upperBound; continue }
                // Find matching `>` by depth
                let lt = c.index(before: anyRange.upperBound)  // position of `<`
                var depth = 0; var j = lt; var gt: String.Index? = nil
                while j < c.endIndex {
                    if c[j] == "<" { depth += 1 }
                    else if c[j] == ">" { depth -= 1; if depth == 0 { gt = j; break } }
                    j = c.index(after: j)
                }
                if let g = gt {
                    c.replaceSubrange(lt...g, with: "")  // strip `<...>` leaving just `Any`
                    anyGenChanged = true
                    anySearch = anyRange.lowerBound
                } else {
                    anySearch = anyRange.upperBound
                }
            }
        }
        return c
    }

    static func applyMiscDeclarationFixups(_ code: String, parser: Parser) -> String {
        var c = code
        // Fix: Category J — IndexingIterator needs IteratorProtocol conformance so that
        // `Sequence` conformances using `makeIterator() -> IndexingIterator<T>` type-check.
        // Use `Any` element type since this is a stub (the real type is T.Element).
        c = c.replacingOccurrences(
            of: "public struct IndexingIterator<T>: Hashable, Codable, Sendable {}",
            with: "public struct IndexingIterator<T>: IteratorProtocol { public typealias Element = Any; public mutating func next() -> Any? { nil } }")

        // Fix: `func init(` — `init` cannot be used as a function name; render as initializer.
        c = c.replacingOccurrences(of: "func init(", with: "init(")
        c = c.replacingOccurrences(of: "func init?(", with: "init?(")
        c = c.replacingOccurrences(of: "func init!(", with: "init!(")

        // Fix: subscript `{ get set }` in extension context — extensions need implementation
        // bodies, not protocol-style accessor declarations. This is applied line-by-line,
        // checking that we're NOT inside a `protocol` declaration (only inside extensions/structs).
        c = c.fixSubscriptGetSetInExtensions()

        // Fix: `where Any == ConcreteType` — same-type constraints with `Any` on LHS are invalid.
        // Remove `, Any == <anything>` and `Any == <anything>,` from where clauses safely.
        c = c.removeAnyConstraintsFromWhereClause()

        // Strip invalid/duplicate `extension RawRepresentableWrapper where ...` blocks
        c = c.stripRawRepresentableWrapperExtensions()

        // Fix: `where T: any Protocol` — `any` in conformance constraints is invalid;
        // remove `any` from constraint positions in where clauses.
        if let regex = try? NSRegularExpression(pattern: "(where\\s[^{]*?:\\s*)any\\s+", options: []) {
            var replaced = true
            while replaced {
                let before = c
                c = regex.stringByReplacingMatches(
                    in: c, range: NSRange(c.startIndex..<c.endIndex, in: c), withTemplate: "$1")
                replaced = c.count != before.count
            }
        }

        // Fix stray double-`>>` before `(` in subscript/func generic clause:
        // `subscript<A1>>(` → `subscript<A1>(` (extra `>` from stripped second param).
        c = c.replacingOccurrences(of: ">>(", with: ">(")

        // Replace `any Self` inside protocol bodies with `any <ProtocolName>`.
        // The demangler produces `[any Self]` for some protocol requirements, but conforming
        // types implement them with the explicit protocol name (e.g. `[any AppleIntelligenceError]`).
        c = c.replaceAnySelfInProtocolBodies()

        // Strip invalid 'any' prefixes from concrete types
        let protocolShortNames = Set(parser.discoveredProtocols.map { $0.components(separatedBy: ".").last ?? $0 })
        c = c.stripInvalidAnyPrefixes(concreteTypes: parser.discoveredConcreteTypes, protocolNames: protocolShortNames)

        // Fix Optional fallbacks
        c = c.replacingOccurrences(of: "(Optional,", with: "(Optional<Any>,")
        c = c.replacingOccurrences(of: "(Optional, ", with: "(Optional<Any>, ")
        c = c.replacingOccurrences(of: "(Optional ,", with: "(Optional<Any>,")
        c = c.replacingOccurrences(of: "Optional,", with: "Optional<Any>,")
        c = c.replacingOccurrences(of: "Optional)", with: "Optional<Any>)")
        return c
    }

    static func applyDiscoveredGenericPlaceholders(_ code: String, parser: Parser) -> String {
        var c = code
        // Add generic placeholders for dynamically discovered generic types (types only!)
        var flatGenerics = [String: Int]()
        var shortGenerics = [String: Int]()
        for (t, count) in parser.discoveredGenerics {
            let shortName = t.components(separatedBy: ".").last!
            if parser.discoveredProtocols.contains(t) ||
               parser.discoveredProtocols.contains(where: { $0.hasSuffix("." + t) }) ||
               parser.discoveredProtocols.contains(shortName) ||
               parser.discoveredProtocols.contains(where: { $0.hasSuffix("." + shortName) }) ||
               shortName.hasSuffix("_P") {
                continue
            }
            guard let firstChar = shortName.first, firstChar.isUppercase else { continue } // Only types!

            let isNonGenericConcrete = parser.isConcreteTypeNonGeneric(shortName: shortName)
            if !isNonGenericConcrete {
                let flatName = t.replacingOccurrences(of: ".", with: "_")
                flatGenerics[flatName] = max(flatGenerics[flatName] ?? 0, count)
            }

            let components = t.components(separatedBy: ".")
            if components.count <= 2 {
                if !isNonGenericConcrete {
                    shortGenerics[shortName] = max(shortGenerics[shortName] ?? 0, count)
                }
            }
        }

        c = c.applyDiscoveredGenerics(flatGenerics: flatGenerics, shortGenerics: shortGenerics)

        // Re-apply: applyDiscoveredGenerics may have re-added `<Any, Error>` to associatedtype.
        // Strip generic clauses from associatedtype declarations (associatedtypes can't be generic).
        if let regex = try? NSRegularExpression(
            pattern: "(associatedtype\\s+[A-Za-z_][A-Za-z0-9_]*)<[^>]*>", options: []) {
            c = regex.stringByReplacingMatches(
                in: c, range: NSRange(c.startIndex..<c.endIndex, in: c), withTemplate: "$1")
        }
        // Fix: `Self.Result<Any, Error>` — applyDiscoveredGenerics adds `<Any, Error>` to `Result`
        // in use-site positions like `Self.Result<Any, Error>`. Associated types can't be specialized.
        if let regex = try? NSRegularExpression(
            pattern: "Self\\.([A-Z][A-Za-z0-9_]*)<[^>]*>", options: []) {
            c = regex.stringByReplacingMatches(
                in: c, range: NSRange(c.startIndex..<c.endIndex, in: c), withTemplate: "Self.$1")
        }
        // Also re-apply removeInvalidAnyGenericClauses for any new `<Any:>` that may appear.
        c = c.removeInvalidAnyGenericClauses()

        // Deduplicate identical subscript declarations within the same brace scope
        // (e.g. after generic placeholder erasure turns overloads into identical Any.Type headers).
        do {
            var scopeSubscripts: [Set<String>] = [Set<String>()]
            var dedupedLines = [String]()
            let rawLines = c.components(separatedBy: "\n")
            dedupedLines.reserveCapacity(rawLines.count)
            for line in rawLines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                var skipLine = false
                if trimmed.hasPrefix("public subscript") || trimmed.hasPrefix("public static subscript") || trimmed.hasPrefix("open subscript") {
                    let header = (trimmed.components(separatedBy: "{").first ?? trimmed)
                        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces)
                    if !scopeSubscripts[scopeSubscripts.count - 1].insert(header).inserted {
                        skipLine = true
                    }
                }
                if !skipLine {
                    dedupedLines.append(line)
                }
                var opens = 0
                var closes = 0
                for ch in line {
                    if ch == "{" { opens += 1 }
                    else if ch == "}" { closes += 1 }
                }
                if opens > closes {
                    for _ in 0..<(opens - closes) {
                        scopeSubscripts.append(Set<String>())
                    }
                } else if closes > opens {
                    for _ in 0..<(closes - opens) {
                        if scopeSubscripts.count > 1 {
                            scopeSubscripts.removeLast()
                        }
                    }
                }
            }
            c = dedupedLines.joined(separator: "\n")
        }

        // Clean up invalid generic typealiases
        c = c.stripGenericFromTypealias()

        // Strip invalid generic arguments on AnyObject (e.g. AnyObject<A, B> -> AnyObject).
        if let anyObjReg = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])AnyObject<[^<>]+>"#, options: []) {
            for _ in 0..<4 {
                let ns = c as NSString
                let next = anyObjReg.stringByReplacingMatches(in: c, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "AnyObject")
                if next == c { break }
                c = next
            }
        }

        // Replace self-referential `public typealias Foo = Foo` with an empty stub struct.
        if let selfAliasReg = try? NSRegularExpression(pattern: #"(?m)^public typealias ([A-Za-z_][A-Za-z0-9_]*) = \1$"#, options: []) {
            let ns = c as NSString
            c = selfAliasReg.stringByReplacingMatches(in: c, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "public struct $1: Hashable, Codable, Sendable {}")
        }

        // Clean up protocols that were mistakenly made generic
        c = c.stripGenericFromProtocol()
        return c
    }

    static func applyFinalTypeRenamesAndCleanup(_ code: String, parser: Parser) -> String {
        var c = code
        if !parser.defaultModule.isEmpty {
            c = c.replacingOccurrences(of: "___SHIELDED_\(parser.defaultModule)___", with: parser.defaultModule)
        }

        // De-genericise types whose real binary exports use non-generic ABI mangling.
        for (typeName, placeholders) in [
            ("Tensor",           ["A", "Any", "T"]),
            ("TensorRequirements", ["A", "Any", "T"]),
        ] as [(String, [String])] {
            for p in ["A", "T"] {
                c = c.replacingOccurrences(of: "struct \(typeName)<\(p)>", with: "struct \(typeName)")
                c = c.replacingOccurrences(of: "class \(typeName)<\(p)>",  with: "class \(typeName)")
            }
            for placeholder in placeholders {
                c = c.replacingOccurrences(of: "\(typeName)<\(placeholder)>", with: typeName)
            }
        }

        c = c.replacingOccurrences(of: "AVAudioSessionCategoryOptions", with: "AVAudioSession.CategoryOptions")
        c = c.replacingOccurrences(of: "AVAudioSessionCategory", with: "AVAudioSession.Category")
        c = c.replacingOccurrences(of: "AVAudioSessionMode", with: "AVAudioSession.Mode")
        c = c.replacingOccurrences(of: "NSUserDefaults", with: "UserDefaults")
        c = c.replacingOccurrences(of: "public typealias __C_NSVisualEffectBlendingMode = NSVisualEffectBlendingMode", with: "")
        c = c.replacingOccurrences(of: "public typealias __C_NSVisualEffectMaterial = NSVisualEffectMaterial", with: "")
        c = c.replacingOccurrences(of: "NSVisualEffectBlendingMode", with: "NSVisualEffectView.BlendingMode")
        c = c.replacingOccurrences(of: "NSVisualEffectMaterial", with: "NSVisualEffectView.Material")
        c = c.replacingOccurrences(of: "public typealias __C_NSCollectionViewItemHighlightState = NSCollectionViewItemHighlightState", with: "")
        c = c.replacingOccurrences(of: "public typealias __C_NSCollectionViewScrollDirection = NSCollectionViewScrollDirection", with: "")
        c = c.replacingOccurrences(of: "NSCollectionViewItemHighlightState", with: "NSCollectionViewItem.HighlightState")
        c = c.replacingOccurrences(of: "NSCollectionViewScrollDirection", with: "NSCollectionView.ScrollDirection")
        c = c.replacingOccurrences(of: "public typealias __C_NSURLSessionTask = NSURLSessionTask", with: "")
        c = c.replacingOccurrences(of: "public typealias __C_NSURLSessionTaskMetrics = NSURLSessionTaskMetrics", with: "")
        c = c.replacingOccurrences(of: "public typealias __C_NSURLSessionConfiguration = NSURLSessionConfiguration", with: "")
        c = c.replacingOccurrences(of: "public typealias __C_NSURLSession = NSURLSession", with: "")
        c = c.replacingOccurrences(of: "NSURLSessionTaskMetrics", with: "URLSessionTaskMetrics")
        c = c.replacingOccurrences(of: "NSURLSessionTask", with: "URLSessionTask")
        c = c.replacingOccurrences(of: "NSURLSessionConfiguration", with: "URLSessionConfiguration")
        c = c.replacingOccurrences(of: "NSURLSession", with: "URLSession")

        // Clean up invalid declarations with dots in name like `public struct __C_NSVisualEffectView.BlendingMode`
        c = c.replacingOccurrences(of: "public\\s+(?:struct|class|enum|typealias)\\s+__C_[A-Za-z0-9_]+\\.[^\n]+\n?", with: "", options: .regularExpression)
        if parser.defaultModule != "Translation" {
            // ApplicationServices (re-exported via SwiftUI/AppKit) defines `class Translation`,
            // shadowing the `Translation.` module qualifier on `Translation.TranslationSession`.
            c = c.replacingOccurrences(of: "Translation.TranslationSession", with: "TranslationSession")
        }
        return c
    }

    static func synthesizeAttributeScopeAccessors(_ code: String) -> String {
        var c = code
        // Fix (general, not module-gated): every module that adds its own `XAttributes:
        // AttributeScope` conformer inside `extension AttributeScopes { ... }` (the standard
        // AttributedString custom-scope pattern -- Translation's TranslationAttributes, Speech's
        // SpeechAttributes, etc.) also needs two more members the generator never renders at all:
        // a scope-accessor property on AttributeScopes itself (e.g. `var translation:
        // TranslationAttributes.Type`) and a `AttributeDynamicLookup.subscript(dynamicMember:)`
        // overload keyed to that scope type, both confirmed via a minimal repro to produce exact
        // matches to the real mangled symbols. The scope-accessor's name is derived by dropping
        // the "Attributes" suffix and lowercasing the first letter, matching the real ABI's own
        // naming (confirmed for Translation: "TranslationAttributes" -> "translation").
        if !c.contains("public enum AttributeScopes"),
           let scopeRegex = try? NSRegularExpression(
            pattern: "public struct (\\w+)Attributes: (?:Foundation\\.)?AttributeScope\\b", options: []) {
            let nsRange = NSRange(c.startIndex..<c.endIndex, in: c)
            var scopeNames = [String]()
            for m in scopeRegex.matches(in: c, options: [], range: nsRange) {
                if let r = Range(m.range(at: 1), in: c) {
                    scopeNames.append(String(c[r]))
                }
            }
            for base in Set(scopeNames) {
                let typeName = "\(base)Attributes"
                let accessorName = base.prefix(1).lowercased() + base.dropFirst()
                c += """

extension AttributeScopes {
    public var \(accessorName): AttributeScopes.\(typeName).Type { AttributeScopes.\(typeName).self }
}
extension AttributeDynamicLookup {
    public subscript<A: AttributedStringKey>(dynamicMember keyPath: KeyPath<AttributeScopes.\(typeName), A>) -> A {
        self[A.self]
    }
}

"""
            }
        }
        return c
    }

    // The demangler prints the struct Clang synthesizes for an NS_ERROR_ENUM(Domain, XErrorCode) as
    // "Synthesized.related decl 'e' for XErrorCode" (optionally behind a "__C_"/"__C." prefix), which is
    // not Swift syntax. By the NS_ERROR_ENUM naming convention that struct is `XError` (CloudKit's
    // CKErrorCode -> CKError).
    static func replaceSynthesizedErrorStructs(_ code: String) -> String {
        let marker = "Synthesized.related decl 'e' for "
        var c = code
        var searchFrom = c.startIndex
        while let r = c.range(of: marker, range: searchFrom..<c.endIndex) {
            var end = r.upperBound
            while end < c.endIndex, c[end].isLetter || c[end].isNumber || c[end] == "_" { end = c.index(after: end) }
            let enumName = String(c[r.upperBound..<end])
            guard enumName.hasSuffix("ErrorCode") else { searchFrom = end; continue }
            var start = r.lowerBound
            for prefix in ["__C_", "__C."] where c[..<start].hasSuffix(prefix) {
                start = c.index(start, offsetBy: -prefix.count)
                break
            }
            let replacement = String(enumName.dropLast("Code".count))
            c.replaceSubrange(start..<end, with: replacement)
            searchFrom = c.index(start, offsetBy: replacement.count, limitedBy: c.endIndex) ?? c.endIndex
        }
        return c
    }

    // A file-private/private member's name is demangled as "(name in _<32 uppercase hex>)" (the
    // private discriminator), e.g. GroupActivities' "(subscribingCancellables in _EFAC6F...)", which
    // is not a valid identifier. Keep just the name.
    static func stripPrivateDiscriminators(_ code: String) -> String {
        guard code.contains(" in _") else { return code }
        let chars = Array(code)
        var out = ""
        var i = 0
        func isIdent(_ ch: Character) -> Bool { ch.isLetter || ch.isNumber || ch == "_" || ch == "$" }
        func isHex(_ ch: Character) -> Bool { ("0"..."9").contains(ch) || ("A"..."F").contains(ch) }
        while i < chars.count {
            if chars[i] == "(" {
                var j = i + 1
                while j < chars.count, isIdent(chars[j]) { j += 1 }
                let name = String(chars[(i + 1)..<j])
                let tail = Array(" in _")
                if !name.isEmpty, j + tail.count + 9 <= chars.count, Array(chars[j..<(j + tail.count)]) == tail {
                    var k = j + tail.count
                    let hexStart = k
                    while k < chars.count, isHex(chars[k]) { k += 1 }
                    if (8...32).contains(k - hexStart), k < chars.count, chars[k] == ")" {
                        out += name
                        i = k + 1
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    // A property wrapper's projected value (`$topic`) is synthesized by the compiler; a declaration
    // named with the reserved `$` prefix can never compile, and the real wrapped property is
    // declared separately. Drops single-line `var $name ... { ... }` declarations.
    static func deduplicateFallbackTypealiases(_ code: String) -> String {
        let lines = code.components(separatedBy: "\n")
        var toRemove = Set<Int>()
        var scopeStack: [[String: [(index: Int, rhs: String)]]] = [[:]]

        func resolveScope(_ scope: [String: [(index: Int, rhs: String)]]) {
            for (_, entries) in scope where entries.count > 1 {
                let nonFallbacks = entries.filter { $0.rhs != "Any" && $0.rhs != "Bool" }
                if let keeper = nonFallbacks.first {
                    for entry in entries where entry.index != keeper.index {
                        toRemove.insert(entry.index)
                    }
                } else {
                    for entry in entries.dropFirst() {
                        toRemove.insert(entry.index)
                    }
                }
            }
        }

        let aliasRegex = try? NSRegularExpression(pattern: #"^\s*public typealias ([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+)$"#)
        for (idx, line) in lines.enumerated() {
            if let aliasRegex {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                if let m = aliasRegex.firstMatch(in: line, range: nsRange),
                   let nameRange = Range(m.range(at: 1), in: line),
                   let rhsRange = Range(m.range(at: 2), in: line) {
                    let name = String(line[nameRange])
                    let rhs = String(line[rhsRange]).trimmingCharacters(in: .whitespaces)
                    scopeStack[scopeStack.count - 1][name, default: []].append((idx, rhs))
                }
            }
            var openCount = 0
            var closeCount = 0
            for ch in line {
                if ch == "{" { openCount += 1 }
                else if ch == "}" { closeCount += 1 }
            }
            if openCount > closeCount {
                for _ in 0..<(openCount - closeCount) {
                    scopeStack.append([:])
                }
            } else if closeCount > openCount {
                for _ in 0..<(closeCount - openCount) where scopeStack.count > 1 {
                    resolveScope(scopeStack.removeLast())
                }
            }
        }
        while !scopeStack.isEmpty {
            resolveScope(scopeStack.removeLast())
        }
        guard !toRemove.isEmpty else { return code }
        return lines.enumerated().compactMap { toRemove.contains($0.offset) ? nil : $0.element }.joined(separator: "\n")
    }

    static func dropDollarPrefixedMembers(_ code: String) -> String {
        guard code.contains("var $") else { return code }
        var kept = [Substring]()
        for line in code.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.drop(while: { $0 == " " })
            let isDollarVar = t.contains(" var $") || t.hasPrefix("var $")
            let balanced = line.filter { $0 == "{" }.count == line.filter { $0 == "}" }.count
            if isDollarVar && balanced { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    static func resolveConstrainedExistentialSameTypeMarkers(_ code: String) -> String {
        var c = code
        // Fix constrained existential simplification artifacts: `any Mod.Source<Self.Stream>`
        // originates from `any Source<Self.Stream == A>` (a constrained existential where the
        // protocol's associated type `Stream` equals the generic param `A`). `Source<A>` IS
        // declared with a primary associated type (see IntelligencePlatformLibrary's
        // "public protocol Source<A> { associatedtype A }" stub/.swiftinterface), so the
        // constraint reconstructs validly as `any Source<A>` when the enclosing member's own
        // generic parameter is literally named "A" (true for every known use site — see
        // BiomeEventReporter.lazySource<A>). Parser.swift's simplifyType preserves that as the
        // "___SAME_TYPE_A___" marker instead of erasing it outright; resolve it here.
        //
        // The enclosing generic parameter is usually declared on the type's own header line
        // (e.g. "class lazySource<A> where A: ... {"), not on the member line carrying the
        // marker (e.g. "public var source: (any Source<___SAME_TYPE_A___>)? { ... }") — a
        // same-line-only scan never sees it and always falls back to "Any", silently erasing
        // the constraint. Track the innermost enclosing generic type's parameter name via a
        // brace-depth scope stack instead of scanning each marker line in isolation.
        var postProcessedLines = [String]()
        var genericScopeStack: [(name: String, depth: Int)] = []
        var braceDepth = 0
        let genericHeaderRegex = try? NSRegularExpression(
            pattern: #"\b(?:class|struct|enum)\s+\w+<([^>]+)>"#, options: [])
        for line in c.components(separatedBy: "\n") {
            if line.contains("___SAME_TYPE_A___") {
                let hasGenericA = line.contains("<A>") || line.contains("<A,") || line.contains(", A>") || line.contains(", A,") || line.contains("where A")
                    || genericScopeStack.contains(where: { $0.name == "A" })
                let replacement = hasGenericA ? "A" : "Any"
                postProcessedLines.append(line.replacingOccurrences(of: "___SAME_TYPE_A___", with: replacement))
            } else {
                postProcessedLines.append(line)
            }

            let openCount = line.filter { $0 == "{" }.count
            let closeCount = line.filter { $0 == "}" }.count
            braceDepth += openCount
            if openCount > 0, let regex = genericHeaderRegex,
               let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let paramsRange = Range(match.range(at: 1), in: line) {
                for param in line[paramsRange].split(separator: ",") {
                    let name = param.split(separator: ":").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                    if !name.isEmpty {
                        genericScopeStack.append((name: name, depth: braceDepth))
                    }
                }
            }
            braceDepth -= closeCount
            while let last = genericScopeStack.last, braceDepth < last.depth {
                genericScopeStack.removeLast()
            }
        }
        c = postProcessedLines.joined(separator: "\n")

        // Outside a protocol body, `Self.Stream` (with no preserved same-type marker — the
        // constraint was already destroyed by an earlier `== String>`/generic-placeholder pass)
        // is not meaningful – replace with `Any` so the class compiles.
        if let regex = try? NSRegularExpression(
            pattern: #"(any\s+\S+Source)<Self\.Stream\s*>"#, options: []) {
            let matches = regex.matches(in: c, range: NSRange(c.startIndex..., in: c))
            for m in matches.reversed() {
                if let r = Range(m.range, in: c),
                   let gr = Range(m.range(at: 1), in: c) {
                    let prefix = String(c[gr])
                    c.replaceSubrange(r, with: "\(prefix)<Any>")
                }
            }
        }
        return c
    }

    static func resolvePersistentModelBackingDataTypes(_ code: String, defaultModule: String, beforeStrip: Bool) -> String {
        guard defaultModule != "SwiftData" else { return code }
        if beforeStrip {
            return code.replacingOccurrences(
                of: #"\b(any\s+(?:SwiftData\.)?BackingData)<(?:Self|[A-Z][0-9]?)\.Model\s*==\s*([A-Za-z_][A-Za-z0-9_.]*)>"#,
                with: "$1<$2>",
                options: .regularExpression
            )
        }
        guard let bareBackingDataRegex = try? NSRegularExpression(
            pattern: #"\b((?:backingData|persistentBackingData):\s*any\s+(?:SwiftData\.)?BackingData)(?![<A-Za-z0-9_])"#,
            options: []
        ), let typeDeclRegex = try? NSRegularExpression(
            pattern: #"\b(class|struct|enum|actor|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)"#,
            options: []
        ) else {
            return code
        }
        var typeScopeStack: [(name: String, depth: Int)] = []
        var braceDepth = 0
        var out = [String]()
        for line in code.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            var currentLine = line
            if let currentType = typeScopeStack.last?.name {
                let nsRange = NSRange(currentLine.startIndex..<currentLine.endIndex, in: currentLine)
                currentLine = bareBackingDataRegex.stringByReplacingMatches(
                    in: currentLine,
                    options: [],
                    range: nsRange,
                    withTemplate: "$1<\(currentType)>"
                )
            }
            out.append(currentLine)

            let openCount = trimmed.filter { $0 == "{" }.count
            let closeCount = trimmed.filter { $0 == "}" }.count
            braceDepth += openCount
            if openCount > 0,
               !trimmed.hasPrefix("extension "),
               !trimmed.hasPrefix("public extension "),
               let match = typeDeclRegex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)),
               let kindRange = Range(match.range(at: 1), in: trimmed),
               let nameRange = Range(match.range(at: 2), in: trimmed) {
                let kind = String(trimmed[kindRange])
                let typeName = kind == "protocol" ? "Self" : String(trimmed[nameRange])
                typeScopeStack.append((name: typeName, depth: braceDepth))
            }
            braceDepth -= closeCount
            while let last = typeScopeStack.last, braceDepth < last.depth {
                typeScopeStack.removeLast()
            }
        }
        return out.joined(separator: "\n")
    }

    static func deduplicateIdenticalMemberLines(_ code: String) -> String {
        var seenByScope: [Set<String>] = [Set<String>()]
        var out = [String]()
        for line in code.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let openCount = trimmed.filter { $0 == "{" }.count
            let closeCount = trimmed.filter { $0 == "}" }.count
            let isOneLineMember = openCount == 1 && closeCount == 1 &&
                trimmed.hasPrefix("public ") &&
                (trimmed.contains(" func ") || trimmed.contains(" init(") || trimmed.contains(" init?(") || trimmed.contains(" init<"))
            if isOneLineMember {
                let topIdx = seenByScope.count - 1
                if seenByScope[topIdx].contains(trimmed) {
                    continue
                }
                seenByScope[topIdx].insert(trimmed)
                out.append(line)
                continue
            }
            out.append(line)
            for ch in trimmed {
                if ch == "{" {
                    seenByScope.append(Set<String>())
                } else if ch == "}" && seenByScope.count > 1 {
                    seenByScope.removeLast()
                }
            }
        }
        return out.joined(separator: "\n")
    }

    static func synthesizeUndeclaredSPITypeStubs(_ code: String, parser: Parser? = nil) -> String {
        var c = code
        // Final cleanup of redundant newlines
        let lines = c.components(separatedBy: "\n")
        var newLines = [String]()
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            newLines.append(line)
        }
        c = newLines.joined(separator: "\n")
        // Emit empty stubs for undeclared underscore-prefixed types referenced in signatures.
        // These are SPI/internal types (e.g. `_AxisContentOutputs` in Charts) that appear as
        // parameter or return types but whose definitions aren't in the public TBD.
        var declaredTypes: Set<String> = [
            "_ObjectiveCBridgeable",
            "_SwiftNewtypeWrapper",
            "_HasCustomAnyHashableRepresentation",
            "_StringProcessing",
            "_Concurrency",
            "_ExpressibleByColorLiteral",
            "_ExpressibleByImageLiteral",
            "_ExpressibleByFileReferenceLiteral",
        ]
        let declPattern = "(?:(?:public|open)\\s+(?:struct|class|enum|actor|protocol|typealias|func)|typealias|extension)\\s+(_{1,2}[A-Za-z][A-Za-z0-9_]*)"
        if let declRegex = try? NSRegularExpression(pattern: declPattern, options: []) {
            let nsRange = NSRange(c.startIndex..<c.endIndex, in: c)
            for m in declRegex.matches(in: c, options: [], range: nsRange) {
                if let r = Range(m.range(at: 1), in: c) { declaredTypes.insert(String(c[r])) }
            }
        }
        if let parser = parser {
            declaredTypes.formUnion(parser.referencedModules)
            declaredTypes.formUnion(parser.discoveredNamespaces)
        }
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("import ") {
                declaredTypes.insert(String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces))
            } else if t.hasPrefix("@_exported import ") {
                declaredTypes.insert(String(t.dropFirst(18)).trimmingCharacters(in: .whitespaces))
            }
        }
        var underscoreStubs = ""
        // Referenced with a generic argument (e.g. "_ScaleRangeOutputs<CGFloat>",
        // "_PrimitivePlottableKind<Self>") vs. bare — some undeclared SPI types are generic in
        // the real module even though no declaration site tells us so; detect this from a
        // trailing "<...>" at any use site so the stub's arity matches every reference.
        let refPattern = "\\b(_{1,2}[A-Z][A-Za-z0-9_]+)\\b(<[^>{]*>)?"
        if let refRegex = try? NSRegularExpression(pattern: refPattern, options: []) {
            let nsRange = NSRange(c.startIndex..<c.endIndex, in: c)
            var seen = Set<String>()
            var isGenericRef = Set<String>()
            for m in refRegex.matches(in: c, options: [], range: nsRange) {
                if let r = Range(m.range(at: 1), in: c) {
                    let t = String(c[r])
                    if !t.hasPrefix("__C_") && !declaredTypes.contains(t) {
                        seen.insert(t)
                        if m.range(at: 2).location != NSNotFound {
                            isGenericRef.insert(t)
                        }
                    }
                }
            }
            let protocolSPIStubs: Set<String> = [
                "_CustomPlaygroundQuickLookable",
                "_VariadicView_Root",
                "_VariadicView_UnaryViewRoot",
                "_VariadicView_ViewRoot",
                "_VariadicView_AnyImplicitRoot",
                "_VariadicView_ImplicitRoot",
                "_Test",
            ]
            for t in seen {
                if isGenericRef.contains(t) {
                    underscoreStubs += "public struct \(t)<A>: Hashable, Sendable {}\n"
                } else if protocolSPIStubs.contains(t) {
                    underscoreStubs += "public protocol \(t) {}\n"
                } else {
                    underscoreStubs += "public struct \(t): Hashable, Sendable {}\n"
                }
            }
        }
        if !underscoreStubs.isEmpty {
            c += "\n// --- Auto-generated stubs for undeclared SPI types ---\n"
            c += underscoreStubs
        }
        return c
    }

    static func synthesizeDefaultProtocolSentinels(_ code: String) -> (code: String, source: String) {
        var c = code
        // Emit sentinel structs for any protocol existential defaults (_Default_ProtocolName)
        // so that "= _Default_Foo()" compiles and produces a stable fA_ symbol.
        let defaultSentinelPattern = "_Default_([A-Za-z_][A-Za-z0-9_]*)\\(\\)"
        var sentinelProtocols = [String]()
        var searchRange = c.startIndex..<c.endIndex
        while let matchRange = c.range(of: defaultSentinelPattern, options: .regularExpression, range: searchRange) {
            let matched = String(c[matchRange])
            // Extract protocol name between _Default_ and ()
            if let start = matched.range(of: "_Default_")?.upperBound,
               let end = matched.range(of: "()")?.lowerBound {
                let proto = String(matched[start..<end])
                if !sentinelProtocols.contains(proto) {
                    sentinelProtocols.append(proto)
                }
            }
            searchRange = matchRange.upperBound..<c.endIndex
        }
        // Build the sentinel struct source — placed after the generic helpers so Phase A still
        // sees GenericA/etc., but stripped at the sentinel marker for module emit.
        var sentinelSource = ""
        for proto in sentinelProtocols {
            // Remove any previously generated bare stub for this name (e.g. from unknown-type scan)
            let barePattern = "public struct _Default_\(proto):[^\n]*\n?"
            c = c.replacingOccurrences(of: barePattern, with: "", options: .regularExpression)
            // Scan the generated code for this protocol's requirements and synthesise stubs.
            var members = [String]()
            if let protoRange = c.range(of: "public protocol \(proto)") {
                // Find the opening brace
                if let braceStart = c[protoRange.upperBound...].firstIndex(of: "{") {
                    var depth = 1
                    var idx = c.index(after: braceStart)
                    var bodyLines = [String]()
                    while idx < c.endIndex && depth > 0 {
                        if c[idx] == "{" { depth += 1 }
                        else if c[idx] == "}" { depth -= 1; if depth == 0 { break } }
                        else if c[idx] == "\n" {
                            let lineStart = c.index(after: idx)
                            if let lineEnd = c[lineStart...].firstIndex(of: "\n") {
                                bodyLines.append(String(c[lineStart..<lineEnd]))
                            }
                        }
                        idx = c.index(after: idx)
                    }
                    for line in bodyLines {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        if trimmed.hasPrefix("associatedtype ") {
                            // No real witness is recoverable from the ABI -- Swift.Int
                            // satisfies every constraint this generator ever emits here
                            // (Hashable/Equatable/Sendable/Comparable/Codable).
                            let rest = trimmed.dropFirst("associatedtype ".count)
                            let name = rest.components(separatedBy: ":").first?.trimmingCharacters(in: .whitespaces) ?? String(rest)
                            members.append("    public typealias \(name) = Swift.Int")
                        } else if trimmed.hasPrefix("var ") {
                            // e.g. "var foo: Type { get }" → emit computed property stub
                            if let colonIdx = trimmed.firstIndex(of: ":") {
                                let varName = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4)..<colonIdx]).trimmingCharacters(in: .whitespaces)
                                var typePart = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                                if let braceIdx = typePart.firstIndex(of: "{") {
                                    typePart = String(typePart[..<braceIdx]).trimmingCharacters(in: .whitespaces)
                                }
                                members.append("    public var \(varName): \(typePart) { get { fatalError() } }")
                            }
                        } else if trimmed.hasPrefix("func ") {
                            // e.g. "func now() -> Date" → emit method stub
                            let sig = trimmed.hasPrefix("func ") ? String(trimmed.dropFirst(5)) : trimmed
                            members.append("    public func \(sig) { fatalError() }")
                        }
                    }
                }
            }
            let body = members.isEmpty ? "" : "\n" + members.joined(separator: "\n") + "\n"
            sentinelSource += "\npublic struct _Default_\(proto): \(proto == "Sendable" ? "Sendable" : "\(proto), @unchecked Sendable") { public init() {}\(body)}\n"
        }
        return (code: c, source: sentinelSource)
    }
}
