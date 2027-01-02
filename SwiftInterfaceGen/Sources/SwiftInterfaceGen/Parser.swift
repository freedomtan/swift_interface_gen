import Foundation

class Parser {
    var modules: [String: TypeNode] = [:]
    var defaultModule: String = ""
    var primaryTargetModule: String = ""
    // Real path to the .tbd this run was invoked with, and whether --self-align was passed —
    // used by selfAlignInterface() at the end of postProcess() to compile-and-diff the generated
    // code against the real dylib symbol set instead of relying on hand-written @_silgen_name lists.
    var tbdPath: String = ""
    var selfAlignEnabled: Bool = false
    let swiftKeywords: Set<String> = [
        "associatedtype", "class", "deinit", "enum", "extension", "fileprivate",
        "func", "import", "init", "inout", "internal", "let", "open", "operator",
        "private", "protocol", "public", "reinit", "static", "struct", "subscript",
        "typealias", "var", "break", "case", "continue", "default", "defer",
        "do", "else", "fallthrough", "for", "guard", "if", "in", "is", "repeat",
        "return", "switch", "where", "while", "as", "Any", "AnyObject", "catch",
        "false", "is", "nil", "rethrows", "super", "self", "Self", "throw", "throws",
        "true", "try", "Type", "Protocol", "Array", "Dictionary", "Set", "String", "Int", "Bool", "Double", "Float", "AnyHashable"
    ]

    var discoveredGenerics = [String: Int]() // [DottedType: Count]
    // Precise pair-keyed record of a nested type's OWN generic-ness, populated only from a
    // literal "Outer<...>.Inner<...>" chained-application text match (see precompute()) — keyed
    // on "OuterShortName.InnerShortName" so it never collides with an unrelated type elsewhere
    // that happens to share the same bare inner short name (e.g. HealthKit has both a genuinely
    // generic Foo.Iterator<X> and a non-generic Bar.Iterator with zero own params — a bare-name
    // fallback keyed only on "Iterator" can't distinguish them; this can).
    var discoveredNestedGenericPairs = [String: Int]() // ["Outer.Inner": count]
    // Nodes seen via a bare "nominal type descriptor for X" symbol with no other context —
    // candidates for the Hashable/Codable/Sendable default-conformance fallback, applied only
    // if the node still has zero real conformances once all symbols have been parsed.
    var needsDefaultConformanceFallback: [ObjectIdentifier: TypeNode] = [:]
    var discoveredProtocols = Set<String>() // [DottedType]
    var discoveredNamespaces = Set<String>()
    var discoveredConcreteTypes = Set<String>()
    // [InternalNodeName: (ExtendedTypeModule, StdlibTypeName, DisplayName)] — types like
    // "Publisher" that are declared inside a "(extension in <currentModule>)" on some other
    // module's type (e.g. Swift.Optional, or TokenGeneration.Prompt / PromptKit.Prompt). The
    // internal node name is disambiguated per (module, type) pair (e.g. both Optional and
    // Result gain a same-named "Publisher", and unrelated modules can each have their own
    // same-named "Prompt") so it never collides in the nestedTypes dictionary; DisplayName is
    // the real bare name to render at emission time.
    // Populated by discoverNominalTypes; used by generateAll to emit
    // `extension <Module>.<StdlibType> { struct <DisplayName> { ... } }` instead of a plain
    // top-level declaration, and by findOrCreateType to route a member's parent type to the
    // same node.
    var stdlibTypeExtensions = [String: (module: String, stdlibType: String, displayName: String)]()
    // Full dotted paths (e.g. "TokenGeneration.Prompt.RenderedPromptFragment") of types the
    // CURRENT module declares via extension on another module's type — these are emitted as
    // part of the current module's own output (see stdlibTypeExtensions above), so they must
    // NOT be re-declared as stub members of that other module when generating dependency stubs
    // (main.swift's generateStubs), which would create a genuine ambiguous-lookup conflict
    // between the real stub and our own extension-injected declaration.
    var selfDeclaredExternalExtensionPaths = Set<String>()
    // Real name of a primary-associated-type protocol's associated type (e.g. "Source" -> "Stream"),
    // recovered from "any Source<Self.Stream == A>" constrained-existential usages by
    // simplifyType before that text is erased/marker-replaced. --generate-stubs (main.swift) needs
    // this because the stub's "associatedtype A" placeholder must be renamed to the real name —
    // otherwise the stub's mangled ABI symbol never matches the real framework's.
    var primaryAssociatedTypeNames = [String: String]()
    var processedModules = Set<String>()
    var currentPrecomputeModule = "ModelCatalog"
    var frameworkInterfaceCache: [String: String] = [:]
    var namespaceFrameworkCache: [String: Bool] = [:]
    var frameworkDefinedTypesCache: [String: Set<String>] = [:]
    // isModuleAvailable() does up to ~11 FileManager.fileExists() filesystem stats per call and
    // is invoked from deep inside simplifyType() for every module-qualified type reference in
    // every member signature -- profiling showed it as the single hottest function in the parser
    // (second only to simplifyType itself) for dependency-heavy modules. A module's on-disk
    // availability cannot change within one process's lifetime, so this is a plain memoization,
    // not a cross-invocation cache -- none of the soundness issues that sank the cross-process
    // dependency-parse cache attempts apply here.
    var moduleAvailabilityCache: [String: Bool] = [:]

    // simplifyType() is called for every type reference in every member signature -- profiling
    // showed it as the single hottest function in the parser. `String.replacingOccurrences(...,
    // options: .regularExpression)` compiles its pattern from scratch on every call; these three
    // patterns are compile-time constants (never depend on any runtime data), so precompiling
    // them once at process startup instead of thousands of times is a pure, local win with no
    // cross-call state-sharing risk at all -- unlike the reverted Part 2 attempts, this doesn't
    // change what gets computed, only how many times the regex engine re-parses the same pattern.
    // Replaces every `any [Swift.]AsyncSequence<...>` with `any AsyncSequence`, matching the closing
    // `>` by nesting depth (and ignoring the `>` of `->`) so a nested generic argument such as
    // `any AsyncSequence<Self.Element == Ready<Int>, Self.Failure == E>` is erased whole.
    static func eraseAsyncSequenceGenerics(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        let heads = [Array("any Swift.AsyncSequence<"), Array("any AsyncSequence<")]
        while i < chars.count {
            if chars[i] == "a", let head = heads.first(where: { i + $0.count <= chars.count && Array(chars[i..<(i + $0.count)]) == $0 }),
               i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_") {
                var depth = 1
                var j = i + head.count
                while j < chars.count, depth > 0 {
                    if chars[j] == "<" { depth += 1 }
                    else if chars[j] == ">" && !(j > 0 && chars[j - 1] == "-") { depth -= 1 }
                    j += 1
                }
                if depth == 0 {
                    out += "any AsyncSequence"
                    i = j
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }
    static let extensionInPrefixRegex = try! NSRegularExpression(pattern: "\\(extension in [^)]+\\):")
    static let protoQualifiedAssocTypeRegex: NSRegularExpression = {
        let protoPattern = "(?:BinaryFloatingPoint|RawRepresentable|Collection|Publisher|Subscriber|Sequence|RangeExpression|Scheduler|MLTensorScalar|MLTensorRangeExpression|MutableCollection|RandomAccessCollection|BidirectionalCollection|Numeric|Equatable|Hashable|Comparable|Identifiable|Codable|Decodable|Encodable|Sendable|Error)"
        return try! NSRegularExpression(pattern: "\\b(Self|[A-Z][0-9]?)((?:\\.[A-Za-z0-9_]+)*)\\.\(protoPattern)\\.([A-Za-z0-9_]+)\\b")
    }()

    struct SystemTypesSet {
        let base: Set<String>
        func contains(_ member: String) -> Bool {
            if base.contains(member) { return true }
            if member == "InlineArray" { return true }
            if member.hasPrefix("MTL") { return true }
            if member.hasPrefix("CV") { return true }
            if member.hasPrefix("CG") { return true }
            if member.hasPrefix("CM") { return true }
            return false
        }
    }
    
    let systemTypes = SystemTypesSet(base: [
        "Bool", "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64",
        "Double", "Float", "Float16", "CGFloat", "Void", "Any", "Self", "Set", "Array", "Dictionary",
        "Optional", "URL", "Data", "Hasher", "Error", "Decoder", "Encoder", "Never",
        // Range types require Comparable constraints — never alias with <Any>
        "Range", "ClosedRange", "PartialRangeFrom", "PartialRangeThrough", "PartialRangeUpTo",
        "UnsafeRawBufferPointer", "UnsafeMutableRawBufferPointer",
        "UnsafeMutableRawPointer", "UnsafeRawPointer",
        "UnsafePointer", "UnsafeMutablePointer",
        "UnsafeBufferPointer", "UnsafeMutableBufferPointer",
        "URLResponse",
        "URLSession", "HTTPURLResponse", "String", "Character", "ClosedRange", "Range", "Selector",
        "NSObject", "Sendable", "Equatable", "Hashable", "Codable", "Decodable", "Encodable", "Identifiable", "BitwiseCopyable", "Copyable", "Escapable",
        "AnyObject", "Comparable", "Sequence", "IteratorProtocol", "CaseIterable", "RawRepresentable", "RangeExpression",
        "Result", "KeyValuePairs", "Locale", "TimeZone", "Calendar", "Notification", "NotificationCenter", "NSNotificationName",
        "Bundle", "RunLoop", "ProcessInfo", "Process", "LanguageCode", "StaticString",
        "AnySequence", "FloatingPointRoundingRule", "Task", "Mutex", "CustomStringConvertible", "CustomDebugStringConvertible", "CodingKey",
        "ExpressibleByExtendedGraphemeClusterLiteral", "ExpressibleByStringLiteral", "ExpressibleByUnicodeScalarLiteral",
        "ExpressibleByIntegerLiteral", "ExpressibleByFloatLiteral", "ExpressibleByBooleanLiteral",
        "ExpressibleByNilLiteral", "ExpressibleByArrayLiteral", "ExpressibleByDictionaryLiteral",
        "LocalizedError", "CustomNSError", "Logger", "NSXPCConnection", "NSXPCInterface", "Protocol", "NSCopying",
        "Swift", "Foundation", "CoreFoundation", "Metal", "IOSurface", "CoreGraphics", "CoreVideo", "CoreMedia", "CoreImage", "CoreML", "Dispatch", "os", "ObjectiveC", "Synchronization",
        "Strideable", "AdditiveArithmetic", "BinaryFloatingPoint", "FloatingPoint", "FloatingPointSign", "Numeric", "SignedNumeric", "BinaryInteger", "FixedWidthInteger", "SignedInteger", "UnsignedInteger",
        "MTLDevice", "MTLBuffer", "MTLTexture", "IOSurfaceRef", "CVBufferRef", "CVBuffer",
        "Span", "MutableSpan", "RawSpan", "MutableRawSpan",
        // Additional System Types to prevent shadowing and matching issues:
        "NSNumber", "NSCoder", "Date", "DispatchQueue", "URLComponents", "UUID", "NSZone", "AnyHashable", "UTType", "Decimal", "IndexSet", "URLRequest", "URLSessionTask", "OS_dispatch_queue",
        "AsyncStream", "AsyncThrowingStream",
        "NSCoding", "NSSecureCoding", "NSObjectProtocol",
        "OptionSet", "SetAlgebra",
        // Additional Standard Swift Library and Foundation Types/Protocols:
        "Collection", "BidirectionalCollection", "RandomAccessCollection", "MutableCollection", "RangeReplaceableCollection",
        "AsyncSequence", "AsyncIteratorProtocol",
        "CVarArg",
        "LosslessStringConvertible",
        "TextOutputStream", "TextOutputStreamable",
        "ExpressibleByStringInterpolation", "StringInterpolationProtocol",
        "CommandLine",
        "Mirror", "MirrorPath", "CustomReflectable",
        "KeyPath", "WritableKeyPath", "ReferenceWritableKeyPath", "PartialKeyPath", "AnyKeyPath",
        "Unicode", "UnicodeScalar", "UTF8", "UTF16", "UTF32",
        "EmptyCollection", "Repeated", "Slice", "Zip2Sequence",
        "ObjectIdentifier",
        "NSMutableCopying",
        "URLQueryItem",
        "Measurement", "Unit", "Dimension",
        "Operation", "OperationQueue",
        "Thread", "Timer",
        "CharacterSet",
        "JSONEncoder", "JSONDecoder", "PropertyListEncoder", "PropertyListDecoder",
        "AttributedString", "AttributedStringKey", "AttributedSubstring",
        "FileHandle", "Pipe",
        "NSPredicate", "NSSortDescriptor",
        // Swift error types that must resolve to stdlib, not local stubs
        "CancellationError", "DecodingError", "EncodingError",
        // Foundation / AppKit ObjC-bridged types that must use system types, not local stubs
        "NSError", "NSException",
        "NSView", "NSViewController", "NSWindow", "NSColor", "NSFont", "NSImage",
        "NSVisualEffectView", "NSCollectionView", "NSCollectionViewItem", "NSCollectionViewLayout",
        "NSCollectionViewLayoutAttributes", "NSCollectionLayoutItem", "NSCollectionLayoutSection",
        "NSDirectionalEdgeInsets", "NSValidatedUserInterfaceItem", "NSParagraphStyle",
        "NSResponder", "NSEvent", "NSMenu", "NSMenuItem", "NSAlert"
    ])
    
    var defaultArguments = [String: Set<Int>]()
    
    func splitTopLevelCommas(_ s: String) -> [String] {
        var result = [String]()
        var current = ""
        var depth = 0
        let chars = Array(s)
        var idx = 0
        while idx < chars.count {
            let ch = chars[idx]
            if ch == "(" || ch == "<" || ch == "[" {
                depth += 1
                current.append(ch)
            } else if ch == ")" || ch == ">" || ch == "]" {
                if ch == ">" && idx > 0 && chars[idx - 1] == "-" {
                    // Ignore ->
                } else {
                    depth -= 1
                }
                current.append(ch)
            } else if ch == "," && depth == 0 {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
            idx += 1
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    // Finds the function's own top-level " -> " (the one right after its own parameter
    // list closes, at paren/angle/bracket depth 0) rather than the LAST " -> " in the
    // string, which is wrong whenever the return type is itself a function type (e.g.
    // `(Int) -> (String) -> Bool` — searching backwards would find the inner arrow and
    // truncate the signature's own return type down to just "Bool").
    static func topLevelArrowRange(in s: String) -> Range<String.Index>? {
        var depth = 0
        var idx = s.startIndex
        while idx < s.endIndex {
            let ch = s[idx]
            if ch == "(" || ch == "[" { depth += 1 }
            else if ch == ")" || ch == "]" { depth -= 1 }
            else if ch == "<" { depth += 1 }
            else if ch == ">" {
                let isArrowHead = idx > s.startIndex && s[s.index(before: idx)] == "-"
                if !isArrowHead { depth -= 1 }
            }
            if depth == 0, ch == "-", s.index(after: idx) < s.endIndex, s[s.index(after: idx)] == ">" {
                let arrowStart = idx > s.startIndex && s[s.index(before: idx)] == " " ? s.index(before: idx) : idx
                let arrowEnd = s.index(idx, offsetBy: 2)
                return arrowStart..<arrowEnd
            }
            idx = s.index(after: idx)
        }
        return nil
    }

    private var scannedLocalSwiftFiles = false
    var tbdSymbols = Set<String>()
    // Symbols that belong to the primary target's OWN .tbd document specifically (depth 0
    // in processSymbols), excluding symbols pulled in from `reexported-libraries:` (depth 1+).
    // A reexporting framework's real Mach-O binary satisfies those via an LC_REEXPORT_DYLIB
    // load command forwarding to the actual dependency dylib — it never locally defines them
    // — so the exports file (which becomes -exported_symbols_list) must only demand the
    // target's own symbols, not the flattened union of everything it reexports.
    var ownTbdSymbols = Set<String>()
    var nonFinalClasses = Set<String>()
    // "TypeName:ProtocolName" entries for Mc conformance descriptors found in TBD symbols.
    var conformancesFromTBD = Set<String>()
    // Same entries as conformancesFromTBD, indexed by the type name (the part before the colon)
    // so TypeNode.generateCode can look up "does this type have a TBD-recorded conformance"
    // in O(1) instead of scanning the whole (potentially thousands-of-entries) set per type.
    var conformancesFromTBDByType: [String: [String]] = [:]
    var referencedModules = Set<String>()
    var referencedDefaultModuleProtocolPaths: Set<[String]> = []
    // Names that appear as "__C.<Name>" in any demangled symbol, i.e. types imported through
    // ClangImporter (immune to Swift's word-substitution in the mangled form, e.g. So07DIImageE0C).
    var clangReferencedTypeNames = Set<String>()
    private func recordClangReferencedTypeNames(in demangled: String) {
        let marker = Array("__C.".utf8)
        let bytes = Array(demangled.utf8)
        guard bytes.count > marker.count else { return }
        var i = 0
        while i + marker.count <= bytes.count {
            if bytes[i] == 0x5F, Array(bytes[i..<(i + marker.count)]) == marker {
                var j = i + marker.count
                let start = j
                while j < bytes.count, (bytes[j] >= 0x30 && bytes[j] <= 0x39) || (bytes[j] >= 0x41 && bytes[j] <= 0x5A)
                        || (bytes[j] >= 0x61 && bytes[j] <= 0x7A) || bytes[j] == 0x5F { j += 1 }
                if j > start { clangReferencedTypeNames.insert(String(decoding: bytes[start..<j], as: UTF8.self)) }
                i = j
            } else {
                i += 1
            }
        }
    }
    var selfOwnedAliasCandidates: [(name: String, flattenedName: String, gps: String)] = []
    var selfOwnedStubCandidates: [String] = []
    var symbolEscapingMap: [String: [Int: Bool]] = [:]
    // Maps base function mangled symbol → set of parameter indices that have default values
    var defaultArgMap: [String: Set<Int>] = [:]

    init() {}

    // Counts commas in `s` that are not nested inside `<...>` or `(...)`, i.e. the number of
    // top-level comma-separated generic parameters/arguments implied by `s` (1 more than the
    // comma count, since N commas separate N+1 items). Shared by `precompute` and
    // `discoverNominalTypes`, both of which use it to infer a generic type's parameter count from
    // its `<...>` application text.
    private func countTopLevelCommas(in s: String) -> Int {
        var commas = 0
        var depth = 0
        var parenDepth = 0
        for char in s {
            if char == "<" { depth += 1 }
            else if char == ">" { depth -= 1 }
            else if char == "(" { parenDepth += 1 }
            else if char == ")" { parenDepth -= 1 }
            else if char == "," {
                if depth == 0 && parenDepth == 0 {
                    commas += 1
                }
            }
        }
        return commas + 1
    }

    func precompute(demangled: String, mangled: String = "") {
        if !mangled.isEmpty,
           !defaultModule.isEmpty,
           currentPrecomputeModule == defaultModule,
           mangled.contains("_p") {
            let sigText: String?
            if let r = demangled.range(of: " : ") {
                sigText = String(demangled[r.upperBound...])
            } else if let r = demangled.range(of: ": ") {
                sigText = String(demangled[r.upperBound...])
            } else if let r = demangled.range(of: " -> ") {
                sigText = String(demangled[r.upperBound...])
            } else if let r = demangled.range(of: "(") {
                sigText = String(demangled[r.lowerBound...])
            } else {
                sigText = nil
            }
            if let sigText = sigText {
                let escapedMod = NSRegularExpression.escapedPattern(for: defaultModule)
                let pat = "(?<![A-Za-z0-9_.])\(escapedMod)\\.([A-Z][A-Za-z0-9_]*(?:\\.[A-Z][A-Za-z0-9_]*)*)"
                if let regex = try? NSRegularExpression(pattern: pat, options: []) {
                    let nsSig = sigText as NSString
                    for m in regex.matches(in: sigText, options: [], range: NSRange(location: 0, length: nsSig.length)) {
                        guard let r = Range(m.range(at: 1), in: sigText) else { continue }
                        var segs = String(sigText[r]).components(separatedBy: ".")
                        while segs.count > 1, let last = segs.last, ["Type", "Protocol"].contains(last) {
                            segs.removeLast()
                        }
                        if !segs.isEmpty {
                            referencedDefaultModuleProtocolPaths.insert(segs)
                        }
                    }
                }
            }
        }
        // Infer generic types and their max parameter count using fully qualified names
        let genericTypes = demangled.scanGenericTypeApplications()
        for (name, params) in genericTypes {
            let shortName = name.splitOnChar(".").last!
            // Skip standard library types and single-letter generic parameter placeholders
            if shortName.count == 1 || ["Optional", "Array", "Dictionary", "Set",
                "UnsafePointer", "UnsafeMutablePointer", "UnsafeRawPointer", "UnsafeMutableRawPointer",
                "UnsafeBufferPointer", "UnsafeMutableBufferPointer", "UnsafeRawBufferPointer", "UnsafeMutableRawBufferPointer"].contains(shortName) {
                continue
            }
            
            let count = countTopLevelCommas(in: params)
            if params.trimmingCharacters(in: .whitespaces).hasPrefix("where ") { continue }
            let currentMax = discoveredGenerics[name] ?? 0
            discoveredGenerics[name] = max(currentMax, count)
            if name.hasPrefix("__C.") {
                let stripped = String(name.dropFirst(4))
                if stripped.contains(".") {
                    let currentStrippedMax = discoveredGenerics[stripped] ?? 0
                    discoveredGenerics[stripped] = max(currentStrippedMax, count)
                }
            }
        }

        // Precisely record a chained "Outer<...>.Inner<...>" nested generic APPLICATION as an
        // exact (OuterShortName, InnerShortName) pair — scanGenericTypeApplications() only
        // records the bare "Inner" name for the second application (its name-backtrack stops at
        // the ">" boundary), which is too ambiguous to safely mark an unrelated same-named type
        // generic elsewhere (see markGenericRecursive's comment). Matching the literal adjacency
        // "...>.Word<" directly recovers the true owning outer type for this specific pair.
        if let pairRegex = try? NSRegularExpression(pattern: "([A-Z][A-Za-z0-9_$]*)<[^<>]*>\\.([A-Z][A-Za-z0-9_$]*)<([^<>]*(?:<[^<>]*>[^<>]*)*)>", options: []) {
            let nsRange = NSRange(demangled.startIndex..<demangled.endIndex, in: demangled)
            for m in pairRegex.matches(in: demangled, options: [], range: nsRange) {
                guard let outerRange = Range(m.range(at: 1), in: demangled),
                      let innerRange = Range(m.range(at: 2), in: demangled),
                      let paramsRange = Range(m.range(at: 3), in: demangled) else { continue }
                let outer = String(demangled[outerRange])
                let inner = String(demangled[innerRange])
                let params = String(demangled[paramsRange])
                if params.trimmingCharacters(in: .whitespaces).hasPrefix("where ") { continue }
                let count = countTopLevelCommas(in: params)
                let key = "\(outer).\(inner)"
                let currentMax = discoveredNestedGenericPairs[key] ?? 0
                discoveredNestedGenericPairs[key] = max(currentMax, count)
            }
        }

        // Infer namespaces and verify they actually exist as frameworks in the SDK
        let namespaces = demangled.scanNamespaces()
        for ns in namespaces {
            if !["Swift", "Foundation", "CoreFoundation", "UniformTypeIdentifiers", "os", "ObjectiveC", "__C"].contains(ns) {
                let isFramework: Bool
                if let cached = namespaceFrameworkCache[ns] {
                    isFramework = cached
                } else {
                    let path1 = "\(ConfigManager.sdkRoot)/System/Library/PrivateFrameworks/\(ns).framework"
                    let path2 = "\(ConfigManager.sdkRoot)/System/Library/SubFrameworks/\(ns).framework"
                    let exists = FileManager.default.fileExists(atPath: path1) || FileManager.default.fileExists(atPath: path2)
                    namespaceFrameworkCache[ns] = exists
                    isFramework = exists
                }
                if isFramework {
                    discoveredNamespaces.insert(ns)
                }
            }
        }
        
        // Infer protocols and concrete types
        let prefixes = [
            "nominal type descriptor for ",
            "type metadata for ",
            "protocol descriptor for "
        ]
        for prefix in prefixes {
            if demangled.hasPrefix(prefix) {
                let name = demangled.replacingOccurrences(of: prefix, with: "")
                let cleanName = cleanType(name)
                let shortName = cleanName.splitOnChar(".").last!
                if prefix == "protocol descriptor for " {
                    discoveredProtocols.insert(cleanName)
                } else {
                    discoveredConcreteTypes.insert(shortName)
                }
            }
        }
        let protocols = demangled.scanProtocols()
        for proto in protocols {
            discoveredProtocols.insert(proto)
        }
    }

    private func demangle(_ symbol: String) -> String? {
        return SwiftInterfaceGen.demangle(symbol: symbol)
    }

    private func stripGenerics(_ s: String) -> String {
        var result = ""
        var depth = 0
        for char in s {
            if char == "<" {
                depth += 1
            } else if char == ">" {
                depth = max(0, depth - 1)
            } else if depth == 0 {
                result.append(char)
            }
        }
        return result
    }

    private func extractClassPath(fromTjTq demangled: String) -> String? {
        var path = demangled
        if path.hasPrefix("dispatch thunk of ") {
            path = String(path.dropFirst("dispatch thunk of ".count))
        } else if path.hasPrefix("method descriptor for ") {
            path = String(path.dropFirst("method descriptor for ".count))
        } else {
            return nil
        }
        
        if let colonIndex = path.range(of: " : ") {
            path = String(path[..<colonIndex.lowerBound])
        }
        
        if let parenIndex = path.firstIndex(of: "(") {
            path = String(path[..<parenIndex])
        }
        
        path = stripGenerics(path)
        
        var parts = path.splitOnChar(".")
        if parts.isEmpty { return nil }
        
        // Remove trailing accessor markers if present
        if let last = parts.last, ["getter", "setter", "modify", "read"].contains(last) {
            parts.removeLast()
        }
        
        // Remove the member name (method name, property name, subscript, or init)
        if !parts.isEmpty {
            parts.removeLast()
        }
        
        return parts.joined(separator: ".")
    }


    private func escapeKeyword(_ name: String) -> String {
        if swiftKeywords.contains(name) {
            return "`\(name)`"
        }
        return name
    }

    func setKind(_ kind: String, for node: TypeNode, force: Bool = false) {
        if force {
            if node.kind != kind {
                node.kind = kind
            }
            if ["struct", "class", "enum"].contains(kind) {
                node.kindConfirmedFromABI = true
            }
        } else if node.kind == "unknown" || node.kind == "struct" {
             if kind == "class" || kind == "enum" || kind == "protocol" {
                 node.kind = kind
                 if ["struct", "class", "enum"].contains(kind) {
                     node.kindConfirmedFromABI = true
                 }
             }
        }
        if ["struct", "class", "enum"].contains(node.kind) {
            discoveredConcreteTypes.insert(node.name)
        }
    }

    /// Returns the set of protocol short names that are safe to keep an `any` prefix.
    /// A name is "safe" if it IS a known protocol but does NOT also appear as a concrete type short name
    /// at any nesting level. This prevents `any AppleDeviceTracking` (which is shadowed by the
    /// concrete nested struct) while allowing `any ResourceBundle` (which has no same-named
    /// concrete type in discoveredConcreteTypes at any nesting level that causes shadowing issues).
    /// NOTE: ResourceBundle IS in discoveredConcreteTypes because of Catalog.ResourceBundle enum,
    /// so we compare the full protocol path depth vs the concrete type to decide.
    func unambiguousProtocolShortNames() -> Set<String> {
        // Use discoveredConcreteTypes (short names of ALL concrete types at any depth)
        // A protocol short name P is "safe" if NOT in discoveredConcreteTypes.
        var result = Set<String>()
        for proto in discoveredProtocols {
            let shortName = proto.splitOnChar(".").last ?? proto
            if !discoveredConcreteTypes.contains(shortName) {
                result.insert(shortName)
            }
        }
        return result
    }

    func parentGenericCount(typeName: String) -> Int {
        let clean = cleanType(typeName)
        let parts = clean.splitOnChar(".")
        var total = 0
        var currentPath = ""
        for i in 0..<parts.count {
            if !currentPath.isEmpty { currentPath += "." }
            currentPath += parts[i]
            let fullPath1 = defaultModule + "." + currentPath
            if let count = discoveredGenerics[fullPath1] {
                total += count
            } else if let count = discoveredGenerics[currentPath] {
                total += count
            } else if i > 0, let count = discoveredNestedGenericPairs["\(parts[i-1]).\(parts[i])"] {
                // discoveredNestedGenericPairs (precompute()'s exact "Outer.Inner" pair scan)
                // recovers a chained application like "Outer<A>.Inner<A1>" — scanGenericType
                // Applications() only ever records the bare "Inner" name for it, which isn't
                // precise enough to safely fall back on (an unrelated type elsewhere can share
                // that bare short name with a completely different, non-generic same-named
                // nested type). The pair key is exact, so no adjacency/parent-chain guard is
                // needed here.
                total += count
            }
        }
        return total
    }

    func parentGenericDepth(typeName: String) -> Int {
        // Returns the sum of generic params of ALL ANCESTORS of the type (excluding itself).
        // This is used for method-level generic param selection: a method param at
        // "depth d" (suffix digit) >= parentGenericDepth means it's a method-own param.
        // For a top-level `Float4<A>` (ODIE.Float4), parentGenericCount is 1 (the struct itself),
        // and we use that to mean "depth >= 1 are method-own".
        // The naming is misleading — this is actually `parentGenericCount` of the type itself
        // used as a threshold for depth-based param selection.
        return parentGenericCount(typeName: typeName)
    }

    // Swift's mangler assigns each nested generic type its own numbered "depth" (context) —
    // depth 0 for a top-level generic type, depth 1 for a generic type nested one level inside
    // another generic type, etc — independent of how many params each context declares. A
    // method mangled with a depth-suffixed placeholder (e.g. "A1") belongs to the method's OWN
    // generic parameter list only if that depth is >= the number of generic CONTEXTS in the
    // type's own nesting chain (own context included); otherwise the placeholder actually names
    // an enclosing type's own generic param. parentGenericCount() sums param COUNTS across
    // ancestors, which coincidentally equals context count only when every context has exactly
    // one param — use this instead wherever the threshold must be true context depth (e.g.
    // GenerativeStream<A>.Iterator<A1>'s "next() -> A1?", where A1 is Iterator's OWN param, not
    // a method-own generic, even though pCount==2 there).
    func genericContextDepth(typeName: String) -> Int {
        return contextPlaceholderOffsets(typeName: typeName).count
    }

    // Returns, for each generic CONTEXT in typeName's ancestor+self chain (in mangled-depth
    // order — shallowest ancestor first), the placeholder-letter offset that context's OWN
    // params start at, matching the same left-to-right placeholder assignment used at render
    // time (getOwnGenericCount/getParentGenericCount in Model.swift). E.g. for
    // "GenerativeStream.Iterator" where GenerativeStream has 1 own param and Iterator has 1 own
    // param: offsets == [0, 1] (GenerativeStream's own param is letter index 0 = "A", Iterator's
    // is index 1 = "B") — used to translate a depth-suffixed placeholder like "A1" (mangled
    // depth 1, base letter index 0) into the real render-time letter for that context.
    func contextPlaceholderOffsets(typeName: String) -> [Int] {
        let clean = cleanType(typeName)
        let parts = clean.splitOnChar(".")
        var offsets = [Int]()
        var cumulative = 0
        var currentPath = ""
        for i in 0..<parts.count {
            if !currentPath.isEmpty { currentPath += "." }
            currentPath += parts[i]
            let fullPath1 = defaultModule + "." + currentPath
            let count: Int?
            if let c = discoveredGenerics[fullPath1] { count = c }
            else if let c = discoveredGenerics[currentPath] { count = c }
            // discoveredNestedGenericPairs is an exact "Outer.Inner" key — see the matching
            // comment in parentGenericCount above — so no adjacency/parent-chain guard needed.
            else if i > 0, let c = discoveredNestedGenericPairs["\(parts[i-1]).\(parts[i])"] { count = c }
            else { count = nil }
            if let count = count {
                offsets.append(cumulative)
                cumulative += count
            }
        }
        return offsets
    }

    static func getMangledModule(_ mangled: String) -> String? {
        var s = mangled
        if s.hasPrefix("_$s") {
            s = String(s.dropFirst(3))
        } else if s.hasPrefix("$s") {
            s = String(s.dropFirst(2))
        } else {
            return nil
        }
        var lenStr = ""
        for c in s {
            if c.isNumber {
                lenStr.append(c)
            } else {
                break
            }
        }
        guard let len = Int(lenStr) else { return nil }
        s = String(s.dropFirst(lenStr.count))
        guard s.count >= len else { return nil }
        return String(s.prefix(len))
    }

    func parse(mangled: String, demangled: String, currentModule: String) {
        let originalMangled = mangled
        recordClangReferencedTypeNames(in: demangled)
        if originalMangled.hasSuffix("Tj") || originalMangled.hasSuffix("Tq") {
            if let classPath = extractClassPath(fromTjTq: demangled) {
                nonFinalClasses.insert(classPath)
            }
        }
        var mangled = mangled
        if mangled.hasSuffix("Tj") {
            mangled = String(mangled.dropLast(2))
        } else if mangled.hasSuffix("Tq") {
            mangled = String(mangled.dropLast(2))
        }
        self.defaultModule = currentModule
        self.currentPrecomputeModule = currentModule

        // `mangled` is also stable for the rest of this call and gets checked with the same few
        // short literals (PAAE/PA/rlE/etc.) repeatedly across several near-identical branches --
        // same fix, same reasoning as demangledChars/demangledContains below.
        let mangledChars = Array(mangled)
        func mangledContains(_ literal: String) -> Bool {
            String.containsChars(mangledChars, Array(literal))
        }

        // `demangled` (and its alias `d_orig`, declared below) never change for the rest of this
        // call -- Foundation's .contains(_:)/.range(of:) route every String through a locale-aware
        // ICU comparison (confirmed via profiling and a microbenchmark: ~5x slower than a plain
        // Character-array scan) even for a literal ASCII search with no options. parse() runs
        // dozens of these checks per call, on the SAME string, for every one of potentially tens
        // of thousands of symbols -- converting once up front and reusing this array for all of
        // them amortizes that one conversion instead of re-paying Foundation's ICU path each time.
        let demangledChars = Array(demangled)
        // `d_orig` (declared further below) is just `demangled` again, so this same array and
        // helper cover every `demangled.contains`/`d_orig.contains` literal check in this function.
        func demangledContains(_ literal: String) -> Bool {
            String.containsChars(demangledChars, Array(literal))
        }

        // Auto-detect ~Copyable constraints to mark protocols as ~Copyable
        if demangledContains(" where ") && demangledContains("~Copyable") {
            let parts = demangled.components(separatedBy: " where ")
            if parts.count >= 2 {
                let whereClause = parts[1]
                let constraints = whereClause.splitByCommaRespectingBrackets()
                var nonCopyableParams = Set<String>()
                var paramProtocols = [String: Set<String>]()
                
                for c in constraints {
                    let constraint = c.trimmingCharacters(in: .whitespacesAndNewlines)
                    if constraint.hasSuffix(": ~Copyable") || constraint.hasSuffix(": any ~Copyable") || constraint.contains("~Copyable") {
                        let param = constraint.components(separatedBy: ":")[0].trimmingCharacters(in: .whitespaces)
                        nonCopyableParams.insert(param)
                    } else if constraint.contains(":") {
                        let components = constraint.components(separatedBy: ":")
                        let param = components[0].trimmingCharacters(in: .whitespaces)
                        let proto = components[1].trimmingCharacters(in: .whitespaces)
                        paramProtocols[param, default: []].insert(proto)
                    }
                }
                
                for param in nonCopyableParams {
                    if let protos = paramProtocols[param] {
                        for proto in protos {
                            let cleanProto = proto.replacingOccurrences(of: "any ", with: "").trimmingCharacters(in: .whitespaces)
                            let node = findOrCreateType(name: cleanProto)
                            if !node.conformances.contains("~Copyable") {
                                node.conformances.insert("~Copyable")
                            }
                        }
                    }
                }
            }
        }
        
        // Parse default arguments from demangled string
        if demangledContains("default argument ") {
            let parts = demangled.components(separatedBy: " of ")
            if parts.count >= 2 {
                let defArgPart = parts[0]
                let funcPartFull = parts[1]
                
                let indexStr = defArgPart.replacingOccurrences(of: "default argument ", with: "").trimmingCharacters(in: .whitespaces)
                if let index = Int(indexStr) {
                    var funcPart = funcPartFull
                    // Strip "(extension in Module):" prefix from protocol/type extension methods
                    if funcPart.hasPrefix("(extension in "),
                       let colonIdx = funcPart.firstIndex(of: ":") {
                        funcPart = String(funcPart[funcPart.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                    }
                    if funcPart.hasPrefix("static ") {
                        funcPart = String(funcPart.dropFirst(7))
                    }
                    if let arrowRange = Parser.topLevelArrowRange(in: funcPart) {
                        funcPart = String(funcPart[..<arrowRange.lowerBound])
                    }
                    
                    if let openParen = funcPart.firstIndex(of: "("), let closeParen = funcPart.lastIndex(of: ")") {
                        var funcName = String(funcPart[..<openParen]).trimmingCharacters(in: .whitespaces)
                        // A generic method's demangled name carries its full generic clause,
                        // including the "where" constraints, right before the parameter list
                        // (e.g. "Npy.makeArray<A where A: Swift.BinaryFloatingPoint>") -- but the
                        // lookup key built later in Model.swift's injectDefaultArguments only ever
                        // has the bare placeholder list ("makeArray<A>"), since that key comes from
                        // methodGenericsPart, which already strips "where" clauses into a separate
                        // methodWhereClause. Drop the "where ..." part here too so both keys match.
                        if let openAngle = funcName.firstIndex(of: "<"), let whereRange = funcName.range(of: " where ") {
                            var depth = 0
                            var idx = openAngle
                            var closeAngle: String.Index? = nil
                            while idx < funcName.endIndex {
                                if funcName[idx] == "<" { depth += 1 }
                                else if funcName[idx] == ">" {
                                    depth -= 1
                                    if depth == 0 { closeAngle = idx; break }
                                }
                                idx = funcName.index(after: idx)
                            }
                            if let close = closeAngle, whereRange.lowerBound > openAngle, whereRange.lowerBound < close {
                                let placeholderSegment = funcName[funcName.index(after: openAngle)..<whereRange.lowerBound]
                                if placeholderSegment.trimmingCharacters(in: .whitespaces).isEmpty {
                                    // A TYPE-level constrained-extension clause (e.g.
                                    // "GenerativeConfigurationProtocol< where A.PromptType ==
                                    // PromptKit.CompletionPrompt>.methodName") has nothing between
                                    // "<" and " where " -- unlike a method's own generic clause
                                    // ("makeArray<A where A: X>", handled below), there's no
                                    // placeholder to preserve. Dropping the whole "<...>" leaves an
                                    // empty "<>" that never matches injectDefaultArguments'
                                    // candidateKeys (which have no generic suffix for a constrained-
                                    // extension protocol type), silently orphaning the entry so its
                                    // default argument never gets injected. Strip it entirely instead.
                                    funcName = String(funcName[..<openAngle]) + String(funcName[funcName.index(after: close)...])
                                } else {
                                    funcName = String(funcName[..<whereRange.lowerBound]) + ">" + String(funcName[funcName.index(after: close)...])
                                }
                            }
                        }
                        let paramsStr = String(funcPart[funcPart.index(after: openParen)..<closeParen])
                        
                        let params = splitTopLevelCommas(paramsStr)
                        var labels = [String]()
                        for param in params {
                            let trimmed = param.trimmingCharacters(in: .whitespaces)
                            if let colonIdx = trimmed.firstIndex(of: ":") {
                                let labelOrBoth = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                                let labelParts = labelOrBoth.components(separatedBy: " ")
                                let label = labelParts.first ?? "_"
                                labels.append(label)
                            } else {
                                labels.append("_")
                            }
                        }
                        
                        let key = "\(funcName)(\(labels.joined(separator: ":"))\(labels.isEmpty ? "" : ":"))"
                        if defaultArguments[key] == nil {
                            defaultArguments[key] = Set<Int>()
                        }
                        defaultArguments[key]?.insert(index)
                    }
                }
            }
        }
        
        if !scannedLocalSwiftFiles {
            scannedLocalSwiftFiles = true
            scanLocalSwiftFiles(currentModule: currentModule)
        }
        

        // "Module.Type.member.unsafeMutableAddressor : Type" (global/static stored properties
        // without library evolution) and "direct field offset for Module.Type.member : Type"
        // (instance stored properties) are pure ABI bookkeeping we don't emit code for, but
        // they PROVE the member is a genuinely stored property, not the computed-property
        // rendering Model.swift defaults to — record that so the property renderer downstream
        // can emit a real "var"/"let" with no getter/setter body instead (see
        // BiomeEventReporter.unifiedAssetFrameworkSource / Logging.assetBringUp: their real
        // accessor set is getter+modify+setter+field-offset, or getter+addressor for statics,
        // never the "get { fatalError() } set {}" computed shape).
        if demangledContains("unsafeMutableAddressor") || demangledContains("unsafeAddressor") ||
           demangledContains("direct field offset for ") {
            var storedPath = demangled
            if let colonIdx = storedPath.range(of: " : ") {
                storedPath = String(storedPath[..<colonIdx.lowerBound])
            }
            var isStoredStatic = storedPath.hasPrefix("static ")
            if isStoredStatic { storedPath = String(storedPath.dropFirst("static ".count)) }
            storedPath = storedPath.replacingOccurrences(of: "direct field offset for ", with: "")
            for suffix in [".unsafeMutableAddressor", ".unsafeAddressor"] {
                if storedPath.hasSuffix(suffix) {
                    storedPath = String(storedPath.dropLast(suffix.count))
                    isStoredStatic = true // addressor-based storage only occurs for static/global vars
                }
            }
            let (typePath, memberName) = splitPath(storedPath)
            if !typePath.isEmpty && !memberName.isEmpty {
                let node = findOrCreateType(name: cleanType(typePath))
                let escapedMemberName = escapeKeyword(memberName)
                node.storedMembers.insert(isStoredStatic ? "static \(escapedMemberName)" : escapedMemberName)
                if isStoredStatic && (mangled.hasSuffix("vau") || mangledContains("vau")) {
                    node.silgenSymbols.insert(mangled)
                }
            }
            return
        }

        if mangled.hasSuffix("vpZ") && demangled.hasPrefix("static ") {
            var propPath = demangled
            if let colonIdx = propPath.range(of: " : ") {
                propPath = String(propPath[..<colonIdx.lowerBound])
            }
            propPath = String(propPath.dropFirst("static ".count))
            let (typePath, memberName) = splitPath(propPath)
            if !typePath.isEmpty && !memberName.isEmpty {
                let node = findOrCreateType(name: cleanType(typePath))
                node.silgenSymbols.insert(mangled)
            }
            return
        }

        // "protocol witness for X.reqName(...) in conformance ConformingType : Protocol" is a
        // pure ABI thunk that forwards a conforming type's implementation to satisfy a protocol
        // requirement — it carries the REQUIREMENT's own signature (using the protocol's own
        // generic placeholder, e.g. bare "A" for "SwiftUI._GraphValue<A>"), not a distinct
        // member of the conforming type, so it's never itself parsed as a member. But it DOES
        // prove the conforming type satisfies that requirement — record that so
        // inheritProtocolMembers (below) doesn't think the requirement is missing and copy the
        // protocol's raw (unresolvable-outside-the-protocol's-own-scope) signature onto a
        // non-generic conforming type (e.g. Charts.AnyChartContent getting a stray
        // "_makeChartContent(content: SwiftUI._GraphValue<A>, ...)" with no "A" in scope).
        if demangled.hasPrefix("protocol witness for "), let conformanceRange = demangled.range(of: " in conformance ") {
            var reqPart = String(demangled[..<conformanceRange.lowerBound])
            reqPart = String(reqPart.dropFirst("protocol witness for ".count))
            if reqPart.hasPrefix("static ") {
                reqPart = String(reqPart.dropFirst(7))
            }
            let confPart = String(demangled[conformanceRange.upperBound...])
            // confPart is "ConformingType : Protocol in Module" — take the part before " : ".
            let conformingTypePath = confPart.components(separatedBy: " : ").first?.trimmingCharacters(in: .whitespaces) ?? ""
            // reqPart is now "Module.Protocol.reqName(...) -> ReturnType" (method/init) or
            // "Module.Protocol.reqName.getter : Type" (property) — cut off the return-type/value
            // part first, THEN take the bare member name after the last remaining ".".
            var reqNamePart = reqPart
            if let parenIdx = reqNamePart.firstIndex(of: "(") {
                reqNamePart = String(reqNamePart[..<parenIdx])
            } else if let colonIdx = reqNamePart.firstIndex(of: ":") {
                reqNamePart = String(reqNamePart[..<colonIdx])
            }
            reqNamePart = reqNamePart.trimmingCharacters(in: .whitespaces)
            for suffix in [".getter", ".setter", ".modify"] {
                if reqNamePart.hasSuffix(suffix) {
                    reqNamePart = String(reqNamePart.dropLast(suffix.count))
                }
            }
            let reqName = reqNamePart.splitOnChar(".").last?.trimmingCharacters(in: .whitespaces) ?? ""
            if !conformingTypePath.isEmpty && !reqName.isEmpty {
                let node = findOrCreateType(name: cleanType(conformingTypePath))
                node.satisfiedRequirementNames.insert(reqName)
            }
            return
        }

        var d = demangled
        let d_orig = demangled
        var constraints: String? = nil
        // "(extension in Module):Type.member" tells us which module the extension itself is
        // declared in — this is NOT the same as the module encoded at the front of the mangled
        // name, which always names the module of the TYPE being extended (e.g. "CoreAIRuntime"
        // for an extension on CoreAIRuntime.AIModel), regardless of where the extension body
        // lives. Falling back to the mangled name's own module for `symbolModule` therefore
        // silently misattributes every cross-module extension member to the extended type's
        // module instead of the extending module, causing the primaryTargetModule gate below to
        // drop the member entirely instead of routing it into extensionMembers.
        var extensionModule: String? = nil
        if let extRange = demangled.range(of: "(extension in "),
           let closeParenIdx = demangled[extRange.upperBound...].firstIndex(of: ")") {
            // `range(of:)` finds the FIRST occurrence anywhere in the string -- but a function
            // whose OWN declaration is native (no extension) can still have this exact marker
            // embedded deep inside a PARAMETER or RETURN TYPE reference (e.g.
            // "TokenGeneration.Prompt.renderPromptFragments(...) throws -> [(extension in
            // TokenGenerationCore):TokenGeneration.Prompt.RenderedPromptFragment]", where only the
            // return type's element, not the function itself, lives in a TokenGenerationCore
            // extension). Treating that as the FUNCTION's own extension module misattributed the
            // whole member to the wrong module, routing it into extensionMembers with a symbolModule
            // it should never have had and silently losing its real, correctly-un-extended
            // rendering. A genuine function-level marker is only ever preceded by bare modifier
            // keywords (e.g. "static ", "mutating ", "async function pointer to static ") -- never
            // by "(", ")", ".", "->", "[", or ":", which only appear once we're already inside a
            // type/parameter reference.
            let prefix = demangled[..<extRange.lowerBound]
            if !prefix.contains(where: { "().:[]".contains($0) }) && !prefix.contains("->") {
                extensionModule = String(demangled[extRange.upperBound..<closeParenIdx]).trimmingCharacters(in: .whitespaces)
            }
        }

        if d_orig.starts(with: "associated type descriptor for ") {
            let fullPath = d_orig.replacingOccurrences(of: "associated type descriptor for ", with: "").trimmingCharacters(in: .whitespaces)
            let (typeName, assocName) = splitPath(fullPath)
            if !typeName.isEmpty && !assocName.isEmpty {
                let node = findOrCreateType(name: cleanType(typeName))
                setKind("protocol", for: node, force: true)
                if node.members[assocName] == nil {
                    node.members[assocName] = .associatedType("associatedtype \(assocName)")
                }
            }
            return
        }
        
        let internalDescriptors = [
            "protocol descriptor for ",
            "nominal type descriptor for ",
            "type metadata for ",
            "metaclass for ",
            "associated type descriptor for ",
            "protocol requirements base descriptor for ",
            "method lookup function for ",
            "resilient class stub for ",
            "ObjC resilient class stub for ",
            "reflection metadata for ",
            "value witness table for ",
            "protocol conformance descriptor for ",
            "base conformance descriptor for ",
            "associated conformance descriptor for ",
            "property descriptor for "
        ]
        
        var forcedKind: String? = nil
        var isPrimaryDescriptor = false
        for desc in internalDescriptors {
            if d.starts(with: desc) {
                d = d.replacingOccurrences(of: desc, with: "")
                isPrimaryDescriptor = true
                if desc.contains("protocol") && !desc.contains("conformance") { forcedKind = "protocol" }
                else if desc.contains("class") || desc.contains("metaclass") { forcedKind = "class" }
                else if desc.contains("nominal type descriptor") {
                    if mangled.hasSuffix("OMn") { forcedKind = "enum" }
                    else if mangled.hasSuffix("VMn") { forcedKind = "struct" }
                    else if mangled.hasSuffix("CMn") { forcedKind = "class" }
                } else if desc.contains("associated conformance descriptor") {
                    let parts = d.components(separatedBy: ":")
                    if parts.count == 2 {
                        let pathPart = parts[0].trimmingCharacters(in: .whitespaces)
                        let protoPath = parts[1].trimmingCharacters(in: .whitespaces)
                        
                        let pathTokens = pathPart.splitOnChar(".")
                        if pathTokens.count >= 2 {
                            let assocName = pathTokens.last!
                            let typePathTokens = Array(pathTokens.dropLast())
                            // Fix demangling verbosity: Module.Protocol.Module.Protocol.AssocName -> Module.Protocol
                            let typePathRaw = typePathTokens.joined(separator: ".")
                            let typePath: String
                            let half = typePathRaw.count / 2
                            if typePathRaw.count > 3 && typePathRaw[typePathRaw.index(typePathRaw.startIndex, offsetBy: half)] == "." &&
                               String(typePathRaw[..<typePathRaw.index(typePathRaw.startIndex, offsetBy: half)]) == String(typePathRaw[typePathRaw.index(typePathRaw.startIndex, offsetBy: half + 1)...]) {
                                typePath = String(typePathRaw[..<typePathRaw.index(typePathRaw.startIndex, offsetBy: half)])
                            } else {
                                typePath = typePathRaw
                            }
                            let collapsedTokens = typePath.splitOnChar(".")
                            if collapsedTokens.dropFirst().contains(where: { $0 == "Swift" || $0 == defaultModule || $0 == "Foundation" }) {
                                return
                            }
                            
                            let node = findOrCreateType(name: cleanType(typePath))
                            setKind("protocol", for: node, force: true)
                            let simplifiedProto = simplifyType(protoPath)
                            if ConfigManager.verbose { fputs("Parsed assoc conformance: \(typePath).\(assocName) -> \(simplifiedProto)\n", stderr) }
                            
                            let cleanConstraint = simplifiedProto.replacingOccurrences(of: "any ", with: "")
                            var code = "associatedtype \(assocName): \(cleanConstraint)"
                            if assocName == "CatalogAssetType" && (typePath == "AssetBackedResource" || typePath.hasSuffix(".AssetBackedResource")) {
                                code += " = CatalogAsset<GenericA, GenericA>"
                            }
                            node.members[assocName] = .associatedType(code)
                        }
                    }
                    return
                } else if desc.contains("conformance descriptor") {
                    var confStr = d
                    if confStr.hasPrefix("(extension in "), let colonIdx = confStr.firstIndex(of: ":") {
                        confStr = String(confStr[confStr.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                    }
                    let parts = confStr.components(separatedBy: ":")
                    if parts.count == 2 {
                        var typePath = parts[0].trimmingCharacters(in: .whitespaces)
                        if typePath.contains("protocol conformance descriptor for ") {
                            typePath = typePath.replacingOccurrences(of: "protocol conformance descriptor for ", with: "")
                        }
                        if typePath.contains("base conformance descriptor for ") {
                            typePath = typePath.replacingOccurrences(of: "base conformance descriptor for ", with: "")
                        }
                        var protoPath = parts[1].trimmingCharacters(in: .whitespaces)
                        if let inIndex = protoPath.range(of: " in ") {
                            protoPath = String(protoPath[..<inIndex.lowerBound]).trimmingCharacters(in: .whitespaces)
                        }

                        let node = findOrCreateType(name: cleanType(typePath))
                        if desc.contains("base conformance") {
                            setKind("protocol", for: node, force: true)
                        }

                        let simplifiedProto = simplifyType(protoPath)
                        node.conformances.insert(simplifiedProto)

                        let cleanProto = cleanType(protoPath)
                        discoveredProtocols.insert(cleanProto)
                        let shortProto = cleanProto.splitOnChar(".").last ?? cleanProto
                        discoveredProtocols.insert(shortProto)

                        // Record "TypeName:ProtoName" for class conformance filtering in generateCode
                        let shortType = cleanType(typePath).splitOnChar(".").last ?? cleanType(typePath)
                        let conformanceEntry = "\(shortType):\(shortProto)"
                        conformancesFromTBD.insert(conformanceEntry)
                        conformancesFromTBDByType[shortType, default: []].append(conformanceEntry)
                    }
                    return
                }
                break
            }
        }
        
        if !isPrimaryDescriptor {
            // Async property getters (`vgTu` / `vgTjTu`) are dropped by junkKeywords below
            // ("function pointer"), so record them here first.
            if originalMangled.hasSuffix("vgTjTu") || originalMangled.hasSuffix("vgTu") {
                var s = demangled
                if s.hasPrefix("async function pointer to ") {
                    s = String(s.dropFirst("async function pointer to ".count))
                }
                if s.hasPrefix("dispatch thunk of ") {
                    s = String(s.dropFirst("dispatch thunk of ".count))
                }
                var isStaticAsync = false
                if s.hasPrefix("static ") {
                    s = String(s.dropFirst("static ".count))
                    isStaticAsync = true
                }
                if let colonRange = s.range(of: " : ") {
                    s = String(s[..<colonRange.lowerBound])
                }
                s = s.trimmingCharacters(in: .whitespaces)
                if s.hasSuffix(".getter") {
                    s = String(s.dropLast(".getter".count))
                }
                let (typePath, propName) = splitPath(s)
                if !typePath.isEmpty && !propName.isEmpty {
                    let node = findOrCreateType(name: cleanType(typePath))
                    let escaped = escapeKeyword(propName)
                    node.asyncGetterMembers.insert(isStaticAsync ? "static \(escaped)" : escaped)
                }
                return
            }

            // Default argument symbols are handled in pre-pass in processSymbols
            if demangledContains("default argument") {
                return
            }
            // Note: bare "descriptor" and "offset" were removed — they also match legitimate
            // Swift properties named "descriptor" or "offset" (e.g. Tensor.SharedStorage.offset).
            // "opaque type descriptor for" is added explicitly to catch that ABI bookkeeping symbol.
            // "field offset for" covers the real ABI field-offset metadata we don't want.
            let junkKeywords = ["type metadata", "metadata accessor", "metadata instantiation",
                                "witness table", "helper", "field offset for", "lookup function",
                                "function pointer", "lazy cache", "block copy", "block destroy",
                                "property descriptor", "reflection metadata", "resilient class stub",
                                "opaque type descriptor for"]
            for junk in junkKeywords {
                if demangledContains(junk) {
                    if (demangledContains("dispatch thunk") || demangledContains("method descriptor")) && demangledContains("(") {
                        // Keep
                    } else {
                        return
                    }
                }
            }
            // "variable" (unlike every other junkKeywords entry, a single bare word rather than
            // a multi-word ABI-bookkeeping phrase) was matched via plain .contains, so it also
            // dropped any real member whose name merely contains the substring "variable" as
            // part of a longer identifier -- e.g. PromptTemplateInfo.init(templateID:
            // variableBindings:...), silently discarding two whole initializer overloads.
            // Require it as an isolated word (not glued to adjacent letters) to only catch the
            // actual ABI bookkeeping text this was meant for.
            if String.containsWordChars(demangledChars, Array("variable")) {
                return
            }
        }
        
        // Plain .contains("deinit") also matches real, differently-named methods that merely
        // contain "deinit" as a substring (e.g. MetalPerformanceShadersGraph.MPSGraphDelegateKernel's
        // real `deinitNDX()` method, demangled as "...MPSGraphDelegateKernel.deinitNDX() -> ()"),
        // silently discarding them via the early `return` below instead of routing them to
        // `.members` like any other real method. The genuine deinitializer's demangled form
        // always ends in "deinit" as its own word (".deinit" / ".__deallocating_deinit", optionally
        // behind a descriptor prefix) -- require a word boundary so "deinitNDX" doesn't match.
        let isIsolatedDeinit = demangledContains(".__isolated_deallocating_deinit") || originalMangled.hasSuffix("CfZ")
        let isRealDeinit = String.containsWordChars(demangledChars, Array("deinit")) || isIsolatedDeinit
        if isRealDeinit ||
           demangledContains("initializeBufferWithCopy") ||
           demangledContains("async function pointer") {
            if isRealDeinit {
                var typePath = d_orig
                    .replacingOccurrences(of: ".__isolated_deallocating_deinit", with: "")
                    .replacingOccurrences(of: ".__deallocating_deinit", with: "")
                    .replacingOccurrences(of: ".deinit", with: "")
                    .trimmingCharacters(in: .whitespaces)
                let descriptors = ["nominal type descriptor for ", "type metadata for ", "metaclass for ", "resilient class stub for ", "ObjC resilient class stub for ", "dispatch thunk of ", "method descriptor for "]
                for desc in descriptors {
                    if typePath.starts(with: desc) {
                        typePath = String(typePath.dropFirst(desc.count))
                    }
                }
                let cleaned = cleanType(typePath)
                if !cleaned.isEmpty {
                    let node = findOrCreateType(name: cleaned)
                    node.hasDeinit = true
                    if isIsolatedDeinit {
                        node.hasIsolatedDeinit = true
                    }
                    if originalMangled.contains("VfD") {
                        setKind("struct", for: node, force: true)
                        node.conformances.insert("~Copyable")
                    } else {
                        setKind("class", for: node, force: true)
                    }
                }
            }
            return
        }

        var body = d
        var prefixToRestore = ""
        let descriptors = ["enum case for ", "dispatch thunk of ", "method descriptor for "]
        for desc in descriptors {
            if body.starts(with: desc) {
                body = String(body.dropFirst(desc.count))
                prefixToRestore = desc
                break
            }
        }

        var isStaticExtension = false
        if body.starts(with: "static ") {
            body = String(body.dropFirst(7))
            isStaticExtension = true
        }
        
        if let extRange = body.range(of: ".(extension in ") {
            let prefix = String(body[..<extRange.lowerBound])
            let rest = String(body[extRange.upperBound...])
            if let parenIdx = rest.firstIndex(of: ")") {
                let extModule = String(rest[..<parenIdx])
                var nestedPath = String(rest[rest.index(after: parenIdx)...])
                if nestedPath.hasPrefix(".") { nestedPath.removeFirst() }
                body = "(extension in \(extModule)):\(prefix).\(nestedPath)"
            }
        }
        if body.starts(with: "(extension in ") {
            if let colonIndex = body.firstIndex(of: ":") {
                let actualBody = String(body[body.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                body = isStaticExtension ? "static " + actualBody : actualBody
                
                // Parse constraints if actualBody contains "< where "
                if let range = actualBody.range(of: "< where ") {
                    var depth = 1
                    var scanIdx = range.upperBound
                    while scanIdx < actualBody.endIndex && depth > 0 {
                        let char = actualBody[scanIdx]
                        if char == "<" { depth += 1 }
                        else if char == ">" { depth -= 1 }
                        scanIdx = actualBody.index(after: scanIdx)
                    }
                    if depth == 0 {
                        let rawConstraints = String(actualBody[range.upperBound..<actualBody.index(before: scanIdx)]).trimmingCharacters(in: .whitespaces)
                        var simplified = simplifyType(rawConstraints)
                        simplified = simplified.replacingOccurrences(of: ": any ", with: ": ")
                        simplified = simplified.replacingOccurrences(of: ":any ", with: ": ")
                        constraints = "where " + simplified
                    }
                }
            }
        } else if isStaticExtension {
            body = "static " + body
        }
        d = prefixToRestore + body

        // Handle extension constraints in type path (e.g., Type<A where A == Float>.init)
        if let openAngle = d.firstIndex(of: "<") {
            var depth = 0
            var closeAngle: String.Index? = nil
            var scan = openAngle
            while scan < d.endIndex {
                if d[scan] == "<" { depth += 1 }
                else if d[scan] == ">" {
                    depth -= 1
                    if depth == 0 {
                        closeAngle = scan
                        break
                    }
                }
                scan = d.index(after: scan)
            }
            if let closeIdx = closeAngle {
                let inside = String(d[d.index(after: openAngle)..<closeIdx])
                let afterClose = d[d.index(after: closeIdx)...]
                if afterClose.hasPrefix(".") && inside.contains(" where ") {
                    if let whereRange = inside.range(of: " where ") {
                        let rawConstraints = String(inside[whereRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                        var simplified = simplifyType(rawConstraints)
                        simplified = simplified.replacingOccurrences(of: ": any ", with: ": ")
                        simplified = simplified.replacingOccurrences(of: ":any ", with: ": ")
                        constraints = "where " + simplified
                        d = String(d[..<openAngle]) + String(afterClose)
                    }
                }
            }
        }
        if d.contains("dispatch thunk of ") {
            d = d.replacingOccurrences(of: "dispatch thunk of ", with: "")
        } else if d.contains("method descriptor for ") {
            d = d.replacingOccurrences(of: "method descriptor for ", with: "")
        } else if d.contains("enum case for ") {
            d = d.replacingOccurrences(of: "enum case for ", with: "")
            if let openParen = d.firstIndex(of: "(") {
                let fullPath = String(d[..<openParen]).trimmingCharacters(in: .whitespaces).stripGenericAngles()
                let (typeName, caseName) = splitPath(fullPath)
                if !typeName.isEmpty && !caseName.isEmpty {
                    let node = findOrCreateType(name: cleanType(typeName))
                    setKind("enum", for: node, force: true)
                    
                    var payload: String? = nil
                    let parts = d.components(separatedBy: " -> ")
                    if parts.count >= 3 {
                        let payloadRaw = parts[1..<parts.count-1].joined(separator: " -> ")
                        var trimmed = payloadRaw.trimmingCharacters(in: .whitespaces)
                        if trimmed.hasPrefix("(") && trimmed.hasSuffix(")") {
                            var depth = 0
                            var matchesLast = true
                            for (idx, char) in trimmed.enumerated() {
                                if char == "(" {
                                    depth += 1
                                } else if char == ")" {
                                    depth -= 1
                                    if depth == 0 && idx < trimmed.count - 1 {
                                        matchesLast = false
                                        break
                                    }
                                }
                            }
                            if matchesLast && depth == 0 {
                                trimmed.removeFirst()
                                trimmed.removeLast()
                                trimmed = trimmed.trimmingCharacters(in: .whitespaces)
                            }
                        }
                        
                        let simplified = simplifyType(trimmed)
                        if !simplified.isEmpty {
                            payload = simplified
                        }
                    }
                    
                    // A single-payload enum case's argument label (if any) never shows up in the
                    // demangled text (confirmed via a minimal repro: swift-demangle prints the
                    // identical "case(Payload)" text whether or not the real declaration labels
                    // the payload), so it has to be detected from the mangled case-constructor
                    // symbol itself. The real marker is a tuple-of-one "_t" immediately before the
                    // curried self-metatype "c" right before the enum's own (substitution-
                    // compressed) type reference and the "mFWC" case-constructor suffix -- a bare
                    // `mangledContains("tc")` substring search (the previous approach) false-
                    // positives on ANY enclosing module/type name that happens to contain "tc"
                    // (e.g. "BatchConfiguration" via "Ba-tc-h"), wrongly adding an explicit label
                    // that changes the mangled symbol and breaks the real ABI match (confirmed via
                    // a minimal repro comparing `case x(Payload)` vs `case x(x: Payload)` codegen).
                    let hasLabel = mangled.range(of: #"_tc[A-Za-z0-9]{0,8}mFWC$"#, options: .regularExpression) != nil
                    node.members[caseName] = .enumCase(name: caseName, payload: payload, hasLabel: hasLabel)
                }
            }
            return
        }

        let modulesToStrip = [defaultModule]
        for mod in modulesToStrip {
            if d.starts(with: mod + ".") {
                d = String(d.dropFirst(mod.count + 1))
            }
        }

        var cleanD = d
        if cleanD.contains(" in ") {
            var depth_p = 0
            var depth_a = 0
            var depth_s = 0
            var foundIndex: String.Index? = nil
            var idx = cleanD.startIndex
            while idx < cleanD.endIndex {
                let c = cleanD[idx]
                if c == "(" { depth_p += 1 }
                else if c == ")" { depth_p -= 1 }
                else if c == "<" { depth_a += 1 }
                else if c == ">" { depth_a -= 1 }
                else if c == "[" { depth_s += 1 }
                else if c == "]" { depth_s -= 1 }
                
                if depth_p == 0 && depth_a == 0 && depth_s == 0 {
                    if cleanD[idx...].hasPrefix(" in ") {
                        foundIndex = idx
                        break
                    }
                }
                idx = cleanD.index(after: idx)
            }
            if let found = foundIndex {
                cleanD = String(cleanD[..<found])
            }
        }
        
        let isStatic = cleanD.starts(with: "static ")
        if isStatic {
            cleanD = String(cleanD.dropFirst(7))
        }

        var isRealMethod = false
        if let openParenIndex = cleanD.firstIndex(of: "(") {
            isRealMethod = true
            if let colonRange = cleanD.range(of: " : ") {
                if colonRange.lowerBound < openParenIndex {
                    isRealMethod = false
                }
            }
        }

        var openParenIndexOpt: String.Index? = nil
        var angleDepth = 0
        var idx = cleanD.startIndex
        while idx < cleanD.endIndex {
            if cleanD[idx] == "<" { angleDepth += 1 }
            else if cleanD[idx] == ">" { angleDepth -= 1 }
            else if cleanD[idx] == "(" && angleDepth == 0 {
                openParenIndexOpt = idx
                break
            }
            idx = cleanD.index(after: idx)
        }
        if isRealMethod, let openParenIndex = openParenIndexOpt {
            let prefix = String(cleanD[..<openParenIndex])
            if !prefix.hasSuffix("<") && cleanD.contains(" -> ") {
                var fullMemberPath = prefix.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " :", with: "")
                if fullMemberPath.contains(".__") {
                    if fullMemberPath.contains(".__allocating_init") {
                        fullMemberPath = fullMemberPath.replacingOccurrences(of: ".__allocating_init", with: ".init")
                    } else {
                        return
                    }
                }
                
                var methodGenericsPart = ""
                var methodWhereClause = ""
                var signatureRaw = String(cleanD[openParenIndex...])
                if let openAngleIndex = fullMemberPath.firstIndex(of: "<") {
                    let genericPart = String(fullMemberPath[openAngleIndex...])
                    if genericPart.contains(">") {
                        let typePath = String(fullMemberPath[..<openAngleIndex])
                        
                        let tempTypePath = typePath
                        let (tempTypeName, _) = splitPath(tempTypePath)
                        let pCount = parentGenericDepth(typeName: tempTypeName)
                        // Protocols aren't tracked in discoveredGenerics, so pCount is always 0
                        // for them — but a depth-0 placeholder like "A" in a protocol requirement's
                        // where-clause already means Self, distinct from the method's own generic
                        // (mangled with a depth suffix, e.g. "A1"). Stripping that suffix (the
                        // pCount==0 branch below) would collapse two distinct type variables into
                        // one, corrupting constraints like `A.Failure == A1.Failure` into a
                        // self-referential `Self.Failure == Self.Failure`.
                        let isKnownProtocol = discoveredProtocols.contains(tempTypeName) ||
                            discoveredProtocols.contains(where: { $0.hasSuffix("." + tempTypeName) })

                        var cleanGenericPart = genericPart.replacingOccurrences(of: "Swift.Error", with: "Error")
                        
                        if let whereRange = cleanGenericPart.range(of: " where ") {
                            let beforeWhere = String(cleanGenericPart[..<whereRange.lowerBound])
                            let afterWhere = String(cleanGenericPart[whereRange.upperBound...])
                            let clauseBody = afterWhere.hasSuffix(">") ? String(afterWhere.dropLast()) : afterWhere
                            // A generic-parameter conformance constraint ("T: any Foo") is
                            // invalid Swift -- "any" only makes sense at a value/property/
                            // parameter TYPE position (an existential type), never inside a
                            // where-clause constraint, which must name the bare protocol. This
                            // mirrors the same ": any " -> ": " cleanup already applied to
                            // extension-level constraints elsewhere in this function.
                            var simplifiedClause = simplifyType(clauseBody)
                            simplifiedClause = simplifiedClause.replacingOccurrences(of: ": any ", with: ": ")
                            simplifiedClause = simplifiedClause.replacingOccurrences(of: ":any ", with: ": ")
                            methodWhereClause = " where " + simplifiedClause
                            cleanGenericPart = beforeWhere + ">"
                        }
                        
                        let trimmedBefore = cleanGenericPart.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
                        var existingParams = trimmedBefore.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        
                        let extractPlaceholders: (String) -> Set<String> = { s in
                            var words = Set<String>()
                            var current = ""
                            for char in s {
                                if char.isLetter || char.isNumber {
                                    current.append(char)
                                } else {
                                    if !current.isEmpty {
                                        words.insert(current)
                                        current = ""
                                    }
                                }
                            }
                            if !current.isEmpty {
                                words.insert(current)
                            }
                            
                            let placeholders = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
                            var result = Set<String>()
                            for word in words {
                                if let firstChar = word.first, placeholders.contains(String(firstChar)) {
                                    let suffix = word.dropFirst()
                                    if suffix.allSatisfy({ $0.isNumber }) {
                                        result.insert(word)
                                    }
                                }
                            }
                            return result
                        }
                        
                        let getDepth: (String) -> Int = { placeholder in
                            let suffix = placeholder.dropFirst()
                            if suffix.isEmpty { return 0 }
                            if let depth = Int(suffix) { return depth }
                            return 0
                        }
                        
                        if pCount == 0 && !isKnownProtocol {
                            let placeholders = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
                            for p in placeholders {
                                let target = "\(p)1"
                                signatureRaw = signatureRaw.replaceWord(target, with: p, allowPrecededByDot: false)
                                methodWhereClause = methodWhereClause.replaceWord(target, with: p, allowPrecededByDot: false)
                                for idx in 0..<existingParams.count {
                                    if existingParams[idx] == target {
                                        existingParams[idx] = p
                                    }
                                }
                            }
                            var uniqueParams = [String]()
                            for p in existingParams {
                                if !uniqueParams.contains(p) {
                                    uniqueParams.append(p)
                                }
                            }
                            existingParams = uniqueParams
                        } else {
                            var allPlaceholders = extractPlaceholders(methodWhereClause)
                            allPlaceholders.formUnion(extractPlaceholders(signatureRaw))
                            for p in existingParams {
                                allPlaceholders.insert(p)
                            }

                            // Swift's mangler numbers each generic CONTEXT (nesting level) with
                            // its own depth, starting at 0 for the outermost generic type — a
                            // method's own generic params get the FIRST depth beyond the type's
                            // own nesting chain, i.e. depth >= genericContextDepth(tempTypeName).
                            // A depth suffix below that threshold names an ANCESTOR type's own
                            // param (e.g. GenerativeStream<A>.Iterator<A1>'s next() -> A1? — A1 is
                            // depth 1, which is Iterator's own context, not the method's).
                            let placeholders = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
                            // Depth 0 always means "the type's own first generic context" (Self,
                            // for a protocol, whose genericContextDepth is 0 since protocols
                            // aren't tracked in discoveredGenerics) — never a method-own param.
                            // The threshold must have a floor of 1 to preserve that, even though
                            // a nested concrete generic type's real context depth can be higher.
                            let methodOwnThreshold = max(1, genericContextDepth(typeName: tempTypeName))
                            let contextOffsets = contextPlaceholderOffsets(typeName: tempTypeName)
                            var methodOnlyParams = [String]()
                            for p in allPlaceholders.sorted() {
                                let d = getDepth(p)
                                if d >= methodOwnThreshold {
                                    methodOnlyParams.append(p)
                                } else if d < contextOffsets.count, let baseLetter = p.first,
                                          let baseIdx = placeholders.firstIndex(of: String(baseLetter)) {
                                    // A sub-threshold depth-suffixed placeholder actually names an
                                    // ancestor context's own param — translate it to the real
                                    // letter that context renders at (contextOffsets[d] + baseIdx),
                                    // matching Model.swift's own left-to-right letter assignment.
                                    let realLetterIdx = contextOffsets[d] + baseIdx
                                    if realLetterIdx < placeholders.count {
                                        let realLetter = placeholders[realLetterIdx]
                                        if realLetter != p {
                                            signatureRaw = signatureRaw.replaceWord(p, with: realLetter, allowPrecededByDot: false)
                                            methodWhereClause = methodWhereClause.replaceWord(p, with: realLetter, allowPrecededByDot: false)
                                        }
                                    }
                                }
                            }
                            existingParams = methodOnlyParams
                        }

                        if !existingParams.isEmpty {
                            cleanGenericPart = "<" + existingParams.joined(separator: ", ") + ">"
                        } else {
                            cleanGenericPart = ""
                        }

                        methodGenericsPart = cleanGenericPart
                        fullMemberPath = typePath
                    }
                }
                let (typeName, memberNameRaw) = splitPath(fullMemberPath)
                let memberName = memberNameRaw.replacingOccurrences(of: " :", with: "").trimmingCharacters(in: .whitespaces)
                
                if !typeName.isEmpty && !memberName.isEmpty {
                    if memberName.contains("getter") || memberName.contains("setter") { return }
 
                    let parentName = typeName.splitOnChar(".").last!
                    let node = findOrCreateType(name: cleanType(typeName))
                    if let k = forcedKind { setKind(k, for: node, force: true) }
                    if demangledContains(".__allocating_init") {
                        setKind("class", for: node, force: true)
                    }
                    
                    let escapedMemberName = escapeKeyword(memberName) + methodGenericsPart
                    
                    if memberName == "init" {
                        var depth = 0
                        var arrowIndex: String.Index? = nil
                        var j = signatureRaw.startIndex
                        while j < signatureRaw.endIndex {
                            if signatureRaw[j] == "(" { depth += 1 }
                            else if signatureRaw[j] == ")" { depth -= 1 }
                            else if depth == 0 && signatureRaw[j] == "-" && signatureRaw.index(after: j) < signatureRaw.endIndex && signatureRaw[signatureRaw.index(after: j)] == ">" {
                                arrowIndex = j
                                break
                            }
                            j = signatureRaw.index(after: j)
                        }
                        // Detect failable init: return type is Optional (ends with '?' or is 'Optional<...>' / 'Swift.Optional<...>')
                        var isFailable = false
                        if let arrow = arrowIndex {
                            let returnPart = String(signatureRaw[signatureRaw.index(arrow, offsetBy: 2)...]).trimmingCharacters(in: .whitespaces)
                            isFailable = returnPart.hasSuffix("?") ||
                                         returnPart.hasPrefix("Optional<") ||
                                         returnPart.hasPrefix("Swift.Optional<")
                            signatureRaw = String(signatureRaw[..<arrow]).trimmingCharacters(in: .whitespaces)
                        }

                        let signature = Parser.wrapBareSignatureInParensIfNeeded(
                            simplifyType(signatureRaw, parentName: parentName, isMethodSignature: true))
                        let initSig = Parser.fixUnnamedParameters(signature, escapingMap: symbolEscapingMap[originalMangled] ?? symbolEscapingMap[mangled], defaultArgs: defaultArgMap[mangled])
                        var initFull = isFailable ? "init?" : "init"
                        initFull += methodGenericsPart
                        initFull += initSig
                        if !methodWhereClause.isEmpty {
                            initFull += methodWhereClause
                        }
                        let isExternal = getTopLevelModule(for: node) != primaryTargetModule
                        let symbolModule = extensionModule ?? Parser.getMangledModule(mangled) ?? currentModule
                        // A PROTOCOL's own requirement (mangled "...ProtoNameP...", no "AAE"/
                        // "PA...rlE" extension marker) is never an extension member even when
                        // the protocol itself lives in a different module than primaryTargetModule
                        // -- `isExternal`/movedFromModule below only make sense for a CONCRETE
                        // type's real members; a protocol has no "moved wholesale" concept (only
                        // struct/class/enum ever gets movedFromModule set), so routing its own
                        // requirement through that gate silently drops it. Confirmed via
                        // TokenGeneration.PromptCompletionEvent.responseIdentifier: only its
                        // "Tj"/"Tq" dispatch-thunk/method-descriptor variants exist in any .tbd
                        // (no protocol has a real getter/setter symbol of its own -- those belong
                        // to conformers), so this only ever reaches here via the Tj/Tq-stripping
                        // path above, for a protocol requirement declared bare (no default body).
                        let isProtocolRequirement = node.kind == "protocol" && extensionModule == nil && !mangledContains("PAAE") && !(mangledContains("PA") && mangledContains("rlE"))
                        if let constraints = constraints {
                            if mangled.contains("rlE") && demangled.contains("< where ") {
                                node.hasConstrainedBaseGenericInABI = true
                            }
                            if symbolModule == primaryTargetModule {
                                if let effectiveEC = node.effectiveEnclosingExtensionConstraint(), effectiveEC == constraints {
                                    node.members[initFull] = .initializer(initFull)
                                } else {
                                    node.constrainedExtensions[constraints, default: [:]][initFull] = .initializer(initFull)
                                }
                            }
                        } else if isProtocolRequirement {
                            node.members[initFull] = .initializer(initFull)
                        } else if mangledContains("PAAE") || mangledContains("PA") && mangledContains("rlE") || isExternal {
                            if symbolModule == primaryTargetModule {
                                node.extensionMembers[initFull] = .initializer(initFull)
                            } else if ownTbdSymbols.contains(mangled) && extensionModule == nil && node.movedFromModule == symbolModule {
                                node.originallyDefinedInExtensions[symbolModule, default: [:]][initFull] = .initializer(initFull)
                            }
                        } else {
                            node.members[initFull] = .initializer(initFull)
                        }
                    } else {
                        let signature = Parser.wrapBareSignatureInParensIfNeeded(
                            simplifyType(signatureRaw, parentName: parentName, isMethodSignature: true, memberName: memberName))
                        var fixedSignature = Parser.fixUnnamedParameters(escapedMemberName + signature, escapingMap: symbolEscapingMap[originalMangled] ?? symbolEscapingMap[mangled], defaultArgs: defaultArgMap[mangled])
                        if !methodWhereClause.isEmpty {
                            fixedSignature += methodWhereClause
                        }
                        let isExternal = getTopLevelModule(for: node) != primaryTargetModule
                        let symbolModule = extensionModule ?? Parser.getMangledModule(mangled) ?? currentModule
                        // See the matching comment on the initializer branch above -- a
                        // protocol's own requirement is never an extension member.
                        let isProtocolRequirement = node.kind == "protocol" && extensionModule == nil && !mangledContains("PAAE") && !(mangledContains("PA") && mangledContains("rlE"))
                        if let constraints = constraints {
                            if mangled.contains("rlE") && demangled.contains("< where ") {
                                node.hasConstrainedBaseGenericInABI = true
                            }
                            if symbolModule == primaryTargetModule {
                                if let effectiveEC = node.effectiveEnclosingExtensionConstraint(), effectiveEC == constraints {
                                    node.members[fixedSignature] = .method(name: escapedMemberName, signature: fixedSignature, isStatic: isStatic)
                                } else {
                                    node.constrainedExtensions[constraints, default: [:]][fixedSignature] = .method(name: escapedMemberName, signature: fixedSignature, isStatic: isStatic)
                                }
                            }
                        } else if isProtocolRequirement {
                            node.members[fixedSignature] = .method(name: escapedMemberName, signature: fixedSignature, isStatic: isStatic)
                        } else if mangledContains("PAAE") || mangledContains("PA") && mangledContains("rlE") || isExternal {
                            if symbolModule == primaryTargetModule {
                                node.extensionMembers[fixedSignature] = .method(name: escapedMemberName, signature: fixedSignature, isStatic: isStatic)
                            } else if ownTbdSymbols.contains(mangled) && extensionModule == nil && node.movedFromModule == symbolModule {
                                node.originallyDefinedInExtensions[symbolModule, default: [:]][fixedSignature] = .method(name: escapedMemberName, signature: fixedSignature, isStatic: isStatic)
                            }
                        } else {
                            node.members[fixedSignature] = .method(name: escapedMemberName, signature: fixedSignature, isStatic: isStatic)
                        }
                        if !tbdSymbols.contains(mangled + "Tj") {
                            node.finalMembers.insert(fixedSignature)
                        } else if isStatic {
                            node.classDynamicMembers.insert(fixedSignature)
                        }
                    }
                }
                return
            }
        }

        if let firstColonRange = cleanD.range(of: " : ") {
            var fullMemberPath = String(cleanD[..<firstColonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            
            var isReadOnly = demangledContains(" { get }") || !demangledContains(" { get set }")
            if fullMemberPath.hasSuffix(".getter") {
                fullMemberPath = String(fullMemberPath.dropLast(7))
                isReadOnly = true
            } else if fullMemberPath.hasSuffix(".setter") {
                fullMemberPath = String(fullMemberPath.dropLast(7))
                isReadOnly = false
            } else if fullMemberPath.hasSuffix(".read") {
                fullMemberPath = String(fullMemberPath.dropLast(5))
                isReadOnly = true
            } else if fullMemberPath.hasSuffix(".modify") {
                fullMemberPath = String(fullMemberPath.dropLast(7))
                isReadOnly = false
            }
            
            let (typeName, memberName) = splitPath(fullMemberPath)
            let parentName = typeName.splitOnChar(".").last!
            let isSubscript = memberName == "subscript" || memberName == "`subscript`"
            var typeVal = String(cleanD[firstColonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            if isSubscript {
                if typeVal.hasPrefix("<") {
                    let pCount = parentGenericDepth(typeName: typeName)
                    let isKnownProtocol = discoveredProtocols.contains(typeName) ||
                        discoveredProtocols.contains(where: { $0.hasSuffix("." + typeName) })
                    // Find the ">" that actually closes this generic-parameter-list's OUTER
                    // "<", not the first ">" in the string — the list can itself contain a
                    // nested generic (e.g. "<A1 where A1.Element == Swift.Range<Swift.Int>>"),
                    // whose own closing ">" would otherwise be matched first, truncating the
                    // clause early and leaving the true close (plus anything after it, like the
                    // subscript's own "-> ReturnType") glued onto the wrong side of the split.
                    let findMatchingCloseAngle: (String) -> String.Index? = { s in
                        var depth = 0
                        var idx = s.startIndex
                        while idx < s.endIndex {
                            if s[idx] == "<" { depth += 1 }
                            else if s[idx] == ">" {
                                depth -= 1
                                if depth == 0 { return idx }
                            }
                            idx = s.index(after: idx)
                        }
                        return nil
                    }
                    if let closeAngleIndex = findMatchingCloseAngle(typeVal) {
                        var genericPart = String(typeVal[..<typeVal.index(after: closeAngleIndex)])
                        var signatureRaw = String(typeVal[typeVal.index(after: closeAngleIndex)...])
                        
                        var methodWhereClause = ""
                        if let whereRange = genericPart.range(of: " where ") {
                            let beforeWhere = String(genericPart[..<whereRange.lowerBound])
                            let afterWhere = String(genericPart[whereRange.upperBound...])
                            let clauseBody = afterWhere.hasSuffix(">") ? String(afterWhere.dropLast()) : afterWhere
                            // See the matching comment at the other methodWhereClause site
                            // above: "T: any Foo" is invalid Swift in a where-clause constraint.
                            var simplifiedClause = simplifyType(clauseBody)
                            simplifiedClause = simplifiedClause.replacingOccurrences(of: ": any ", with: ": ")
                            simplifiedClause = simplifiedClause.replacingOccurrences(of: ":any ", with: ": ")
                            methodWhereClause = " where " + simplifiedClause
                            genericPart = beforeWhere + ">"
                        }
                        
                        let trimmedBefore = genericPart.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
                        var existingParams = trimmedBefore.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        
                        let extractPlaceholders: (String) -> Set<String> = { s in
                            var words = Set<String>()
                            var current = ""
                            for char in s {
                                if char.isLetter || char.isNumber {
                                    current.append(char)
                                } else {
                                    if !current.isEmpty {
                                        words.insert(current)
                                        current = ""
                                    }
                                }
                            }
                            if !current.isEmpty {
                                words.insert(current)
                            }
                            
                            let placeholders = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
                            var result = Set<String>()
                            for word in words {
                                if let firstChar = word.first, placeholders.contains(String(firstChar)) {
                                    let suffix = word.dropFirst()
                                    if suffix.allSatisfy({ $0.isNumber }) {
                                        result.insert(word)
                                    }
                                }
                            }
                            return result
                        }
                        
                        let getDepth: (String) -> Int = { placeholder in
                            let suffix = placeholder.dropFirst()
                            if suffix.isEmpty { return 0 }
                            if let depth = Int(suffix) { return depth }
                            return 0
                        }
                        
                        if pCount == 0 && !isKnownProtocol {
                            let placeholders = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
                            for p in placeholders {
                                let target = "\(p)1"
                                signatureRaw = signatureRaw.replaceWord(target, with: p, allowPrecededByDot: false)
                                methodWhereClause = methodWhereClause.replaceWord(target, with: p, allowPrecededByDot: false)
                                for idx in 0..<existingParams.count {
                                    if existingParams[idx] == target {
                                        existingParams[idx] = p
                                    }
                                }
                            }
                            var uniqueParams = [String]()
                            for p in existingParams {
                                if !uniqueParams.contains(p) {
                                    uniqueParams.append(p)
                                }
                            }
                            existingParams = uniqueParams
                        } else {
                            var allPlaceholders = extractPlaceholders(methodWhereClause)
                            allPlaceholders.formUnion(extractPlaceholders(signatureRaw))
                            for p in existingParams {
                                allPlaceholders.insert(p)
                            }

                            // See the matching comment at the other pCount/getDepth call site
                            // above: the threshold is the type's own generic-context depth (with
                            // a floor of 1, since depth 0 always means Self for a protocol) — a
                            // subscript on a nested generic type (context depth > 1) would
                            // otherwise misclassify an ancestor's own param as method-own.
                            let placeholders = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
                            let methodOwnThreshold = max(1, genericContextDepth(typeName: typeName))
                            let contextOffsets = contextPlaceholderOffsets(typeName: typeName)
                            var methodOnlyParams = [String]()
                            for p in allPlaceholders.sorted() {
                                let d = getDepth(p)
                                if d >= methodOwnThreshold {
                                    methodOnlyParams.append(p)
                                } else if d < contextOffsets.count, let baseLetter = p.first,
                                          let baseIdx = placeholders.firstIndex(of: String(baseLetter)) {
                                    let realLetterIdx = contextOffsets[d] + baseIdx
                                    if realLetterIdx < placeholders.count {
                                        let realLetter = placeholders[realLetterIdx]
                                        if realLetter != p {
                                            signatureRaw = signatureRaw.replaceWord(p, with: realLetter, allowPrecededByDot: false)
                                            methodWhereClause = methodWhereClause.replaceWord(p, with: realLetter, allowPrecededByDot: false)
                                        }
                                    }
                                }
                            }
                            existingParams = methodOnlyParams
                        }
                        
                        if !existingParams.isEmpty {
                            genericPart = "<" + existingParams.joined(separator: ", ") + ">"
                        } else {
                            genericPart = ""
                        }
                        
                        typeVal = genericPart + signatureRaw + methodWhereClause
                    }
                }
            }
            let type = simplifyType(typeVal, parentName: parentName, isMethodSignature: isSubscript, memberName: memberName)
            
            if !typeName.isEmpty && !memberName.isEmpty {
                let node = findOrCreateType(name: cleanType(typeName))
                if let k = forcedKind { setKind(k, for: node, force: true) }
                
                if memberName == "rawValue" && (node.kind == "enum" || node.kind == "unknown") {
                    node.kind = "enum"
                    node.kindConfirmedFromABI = true
                    node.rawType = type
                }

                let escapedMemberName = escapeKeyword(memberName)
                // Subscripts can have multiple overloads with the same name ("subscript") but
                // different parameter types. Use type as part of the storage key to avoid collision.
                let storageKey: String
                if isSubscript {
                    storageKey = "\(escapedMemberName)[\(type)]"
                } else if isStatic {
                    storageKey = "static \(escapedMemberName)"
                } else {
                    storageKey = escapedMemberName
                }
                let isExternal = getTopLevelModule(for: node) != primaryTargetModule
                let symbolModule = extensionModule ?? Parser.getMangledModule(mangled) ?? currentModule
                // See the matching comment on the initializer branch (~line 1359 above) -- a
                // protocol's own requirement is never an extension member, even when the
                // protocol itself lives in a module other than primaryTargetModule.
                let isProtocolRequirement = node.kind == "protocol" && extensionModule == nil && !mangledContains("PAAE") && !(mangledContains("PA") && mangledContains("rlE"))
                if let constraints = constraints {
                    if mangled.contains("rlE") && demangled.contains("< where ") {
                        node.hasConstrainedBaseGenericInABI = true
                    }
                    if symbolModule == primaryTargetModule {
                        if let effectiveEC = node.effectiveEnclosingExtensionConstraint(), effectiveEC == constraints {
                            node.members[storageKey] = .property(name: escapedMemberName, type: type, isReadOnly: isReadOnly, isStatic: isStatic)
                        } else {
                            node.constrainedExtensions[constraints, default: [:]][storageKey] = .property(name: escapedMemberName, type: type, isReadOnly: isReadOnly, isStatic: isStatic)
                        }
                    }
                } else if isProtocolRequirement {
                    node.members[storageKey] = .property(name: escapedMemberName, type: type, isReadOnly: isReadOnly, isStatic: isStatic)
                } else if mangledContains("PAAE") || mangledContains("PA") && mangledContains("rlE") || isExternal {
                    if symbolModule == primaryTargetModule {
                        node.extensionMembers[storageKey] = .property(name: escapedMemberName, type: type, isReadOnly: isReadOnly, isStatic: isStatic)
                    } else if ownTbdSymbols.contains(mangled) && extensionModule == nil && node.movedFromModule == symbolModule {
                        node.originallyDefinedInExtensions[symbolModule, default: [:]][storageKey] = .property(name: escapedMemberName, type: type, isReadOnly: isReadOnly, isStatic: isStatic)
                    }
                } else {
                    node.members[storageKey] = .property(name: escapedMemberName, type: type, isReadOnly: isReadOnly, isStatic: isStatic)
                }
                // "property descriptor for ..." symbols (mangled suffix "pMV") carry the
                // property's key-path metadata, not a dispatch entry — they NEVER have a
                // corresponding "Tj" dispatch-thunk variant, even for a genuinely non-final
                // class property whose real getter/setter/modify accessors DO have one. Since
                // `finalMembers` is only ever added to (never removed from) across every
                // symbol naming this same property, letting the descriptor symbol run this
                // check would unconditionally mark the property final — poisoning it even when
                // every accessor symbol correctly determined otherwise. Confirmed via a live
                // trace on ModelCatalog's CoreMLRankingModelBundle.Builder.rankingModel: vg/vs/vM
                // (getter/setter/modify) all correctly saw hasTj=true (their own dispatch thunks
                // exist), but vpMV (the descriptor) saw hasTj=false and forced `final` anyway.
                if !originalMangled.hasSuffix("pMV") && !tbdSymbols.contains(mangled + "Tj") {
                    node.finalMembers.insert(storageKey)
                }
            }
            return
        }

        if !cleanD.contains("(") && !cleanD.contains(":") {
            let typeNameRaw = cleanType(cleanD.trimmingCharacters(in: .whitespaces))
            if typeNameRaw.isEmpty || typeNameRaw.contains(" ") || typeNameRaw.contains(":") { return }
            
            let typeName = typeNameRaw
            if let lastPart = typeName.splitOnChar(".").last, 
               let firstChar = lastPart.first, firstChar.isLowercase {
                if typeName.contains(".") { return }
            }

            let node = findOrCreateType(name: typeName)
            if let k = forcedKind { setKind(k, for: node, force: true) }
            
            if mangled.hasSuffix("VMn") { setKind("struct", for: node, force: true) }
            else if mangled.hasSuffix("CMn") { setKind("class", for: node, force: true) }
            else if mangled.hasSuffix("OMn") { setKind("enum", for: node, force: true) }
            else if mangled.hasSuffix("Mp") { setKind("protocol", for: node, force: true) }
            else if node.kind == "unknown" || node.kind == "struct" {
                if mangled.hasSuffix("V") { setKind("struct", for: node) }
                else if mangled.hasSuffix("C") { setKind("class", for: node) }
                else if mangled.hasSuffix("O") { setKind("enum", for: node) }
                else if mangled.hasSuffix("P") { setKind("protocol", for: node) }
            }
            
            if node.kind != "protocol" && node.kind != "class" {
                // Don't insert Hashable/Codable/Sendable here directly — this "nominal type
                // descriptor for X" symbol exists for EVERY struct/enum, including ones with
                // real, different (or zero) conformances (e.g. TipKit.TipView only conforms to
                // SwiftUI.View), so unconditionally injecting these produced conformances the
                // real ABI never had. Only mark the node as a candidate; a deferred pass after
                // all symbols are parsed applies the fallback ONLY if the node still has no
                // conformances of its own by then (see needsDefaultConformanceFallback below).
                needsDefaultConformanceFallback[ObjectIdentifier(node)] = node
            }
            return
        }
    }

    private func findOrCreateType(name: String) -> TypeNode {
        if ConfigManager.verbose && name.contains("<") { fputs("findOrCreateType with <: \(name)\n", stderr) }
        var parts = name.splitOnChar(".")
        if parts[0] == "A?" || parts[0].hasSuffix("?") {
            parts = ["Swift", "Optional"] + parts.dropFirst()
        } else if parts[0] == "Swift" && parts.count > 1 && (parts[1] == "A?" || parts[1].hasSuffix("?")) {
            parts = ["Swift", "Optional"] + parts.dropFirst(2)
        }
        

        // Members of a type like "Publisher" that discoverNominalTypes recognized as declared
        // inside a "(extension in <defaultModule>)" on some other module's type (e.g.
        // Swift.Optional, or TokenGeneration.Prompt) route here as
        // "<Module>.<Type>.Publisher.<member>" — redirect to the same disambiguated internal
        // node name discoverNominalTypes registered the extension declaration under (see
        // stdlibTypeExtensions), so the type's members land on that same node.
        if parts.count >= 3 {
            for i in stride(from: parts.count - 1, through: 2, by: -1) {
                let subPath = parts[2...i].joined(separator: ".")
                let candidateInternalName = "__StdlibExt_\(parts[0])_\(parts[1])_" + subPath
                if stdlibTypeExtensions[candidateInternalName] != nil {
                    let remainder = parts.dropFirst(i + 1)
                    parts = [defaultModule, candidateInternalName] + remainder
                    break
                }
            }
        }
        if parts[0] == "__C" && parts.count > 1 {
            if let defaultMod = modules[defaultModule] {
                var current = defaultMod
                var found = true
                for part in parts.dropFirst() {
                    if let nextNode = current.nestedTypes[part] {
                        current = nextNode
                    } else {
                        found = false
                        break
                    }
                }
                // Do not merge __C (Clang-imported ObjC/C) symbols into an ABI-confirmed native Swift
                // struct/enum with the same name (e.g. NS_REFINED_FOR_SWIFT ObjC classes wrapped by a
                // same-named Swift struct such as ASAuthorizationPublicKeyCredentialPRFRegistrationInput).
                if found && !(current.kindConfirmedFromABI && !current.isObjcBridged && (current.kind == "struct" || current.kind == "enum")) {
                    parts[0] = defaultModule
                }
            }
        }

        var isTopLevel = isModuleAvailable(parts[0]) || parts[0] == "__C" || parts[0] == defaultModule || modules[parts[0]] != nil
        if isTopLevel && parts[0] != defaultModule && parts[0] != "__C" {
            if modules[defaultModule]?.nestedTypes[parts[0]] != nil {
                isTopLevel = false
            }
        }
        if !isTopLevel {
            parts.insert(defaultModule, at: 0)
        }
        
        if parts[0] != defaultModule && parts[0] != "Swift" && parts[0] != "__C" && isModuleAvailable(parts[0]) {
            referencedModules.insert(parts[0])
        }
        
        let moduleName = parts[0]
        
        // Skip creating nodes for generic placeholders
        if let last = parts.last, Parser.isGenericPlaceholder(last) {
            let current = TypeNode(name: name)
            return current
        }



        if modules[moduleName] == nil {
            modules[moduleName] = TypeNode(name: moduleName)
        }
        
        var current = modules[moduleName]!
        for part in parts.dropFirst() {
            if current.nestedTypes[part] == nil {
                let newNode = TypeNode(name: part)
                newNode.parent = current
                current.nestedTypes[part] = newNode
            }
            current = current.nestedTypes[part]!
        }
        return current
    }

    func getTopLevelModule(for node: TypeNode) -> String {
        var current = node
        while let p = current.parent {
            current = p
        }
        return current.name
    }

    private func splitPath(_ path: String) -> (String, String) {
        var depth = 0
        var idx = path.endIndex
        while idx > path.startIndex {
            idx = path.index(before: idx)
            let ch = path[idx]
            if ch == ">" { depth += 1 }
            else if ch == "<" { depth -= 1 }
            else if ch == "." && depth == 0 {
                if idx > path.startIndex {
                    let prevIdx = path.index(before: idx)
                    if path[prevIdx] == "." {
                        let memberName = String(path[idx...])
                        let typeName = String(path[..<prevIdx])
                        return (typeName, memberName)
                    }
                }
                let memberName = String(path[path.index(after: idx)...])
                let typeName = String(path[..<idx])
                return (typeName, memberName)
            }
        }
        return (defaultModule, path)
    }

    private func cleanType(_ name: String) -> String {
        var n = name.stripGenericAngles().stripLongNumbers()

        if n.contains("(extension in ") {
            n = Parser.extensionInPrefixRegex.stringByReplacingMatches(in: n, options: [], range: NSRange(n.startIndex..<n.endIndex, in: n), withTemplate: "")
        }

        if n.hasSuffix(".Array") && n != "Swift.Array" && !n.hasPrefix("Swift.") { n = n.replacingOccurrences(of: ".Array", with: ".JSONArray") }
        if n.hasSuffix(".Dictionary") && n != "Swift.Dictionary" && !n.hasPrefix("Swift.") { n = n.replacingOccurrences(of: ".Dictionary", with: ".JSONDictionary") }
        if !n.hasPrefix("Swift.") && n != "Swift.Object" { n = n.replaceDotWord(word: "Object", replacement: ".JSONObject") }
        if n.hasSuffix(".String") && n.contains("JSONSchema") && n != "Swift.String" && !n.hasPrefix("Swift.") { n = n.replacingOccurrences(of: ".String", with: ".JSONString") }

        return n
    }

    static func isGenericPlaceholder(_ s: String) -> Bool {
        if s.hasPrefix("Generic") {
            let suffix = s.dropFirst("Generic".count)
            return !suffix.isEmpty && suffix.count <= 2 && suffix.allSatisfy { $0.isUppercase || $0.isNumber }
        }
        if s.count == 1 {
            let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
            return placeholders.contains(s)
        }
        if s.count > 1 {
            let first = String(s.first!)
            let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
            if placeholders.contains(first) {
                let suffix = s.dropFirst()
                return suffix.allSatisfy { $0.isNumber }
            }
        }
        return false
    }

    static func fixInlineArrayValGenerics(_ input: String) -> String {
        var result = input
        var searchStart = result.startIndex
        while let range = result[searchStart...].range(of: "InlineArray<") {
            let startIdx = range.upperBound
            var depth = 1
            var commaIdx: String.Index? = nil
            var scanIdx = startIdx
            while scanIdx < result.endIndex {
                let char = result[scanIdx]
                if char == "<" {
                    depth += 1
                } else if char == ">" {
                    depth -= 1
                    if depth == 0 {
                        break
                    }
                } else if char == "," && depth == 1 {
                    commaIdx = scanIdx
                }
                scanIdx = result.index(after: scanIdx)
            }
            
            if depth == 0, let comma = commaIdx {
                let firstArg = result[startIdx..<comma].trimmingCharacters(in: .whitespaces)
                let secondArgStart = result.index(after: comma)
                let secondArg = result[secondArgStart..<scanIdx].trimmingCharacters(in: .whitespaces)
                if secondArg == "Int" || secondArg == "Swift.Int" {
                    if Parser.isGenericPlaceholder(firstArg) {
                        searchStart = scanIdx
                        continue
                    }
                    result.replaceSubrange(startIdx..<scanIdx, with: "1, \(firstArg)")
                    let newLen = 3 + firstArg.count
                    searchStart = result.index(startIdx, offsetBy: newLen + 1, limitedBy: result.endIndex) ?? result.endIndex
                    continue
                }
            }
            searchStart = scanIdx
        }
        return result
    }

    func isNestedTypeName(_ name: String, in node: TypeNode) -> Bool {
        if node.name == name { return true }
        for child in node.nestedTypes.values {
            if isNestedTypeName(name, in: child) { return true }
        }
        return false
    }
    
    func isTypeDefinedInFramework(_ name: String) -> Bool {
        guard let moduleNode = modules[defaultModule] else { return false }
        for child in moduleNode.nestedTypes.values {
            if isNestedTypeName(name, in: child) { return true }
        }
        return false
    }

    func simplifyType(_ type: String, parentName: String? = nil, isMethodSignature: Bool = false, memberName: String? = nil) -> String {
        // This whole top block (through the frameworks loop below) threads a single [Character]
        // buffer through every step instead of round-tripping via String on each helper call --
        // each String.range(of:)/Array(self) conversion is its own O(n) grapheme-cluster walk
        // (confirmed via profiling), so doing ~15 of them back-to-back on the same string was
        // paying that cost ~15x per type reference. Logic/ordering below is unchanged from the
        // String-based version; only the representation changed.
        var chars = Array(Parser.fixInlineArrayValGenerics(type))
        if isMethodSignature && memberName == "baseUnit" {
            let arrow: [Character] = ["-", ">"]
            if let idx = (0...max(0, chars.count - arrow.count)).first(where: { String.matches(chars, at: $0, arrow) }) {
                chars = Array(chars[..<idx]) + Array("-> Self")
            }
        }
        chars = String.replaceLiteralChars(chars, of: Array("CVBufferRef"), with: Array("CVBuffer"))
        chars = String.replaceLiteralChars(chars, of: Array("CMSampleBufferRef"), with: Array("CMSampleBuffer"))
        // Demangled text carries this as "__C.NSInputStream"/"__C.NSOutputStream" (the __C.
        // qualifier is stripped later in this function, further down), so this rename must
        // tolerate a preceding dot to actually match.
        chars = String.replaceWordChars(chars, Array("NSInputStream"), with: Array("InputStream"), allowPrecededByDot: true)
        chars = String.replaceWordChars(chars, Array("NSOutputStream"), with: Array("OutputStream"), allowPrecededByDot: true)
        chars = String.replaceWordChars(chars, Array("Decoder"), with: Array("Swift.Decoder"), allowPrecededByDot: false)
        chars = String.replaceWordChars(chars, Array("Encoder"), with: Array("Swift.Encoder"), allowPrecededByDot: false)
        chars = String.replaceWordChars(chars, Array("FormatStyle"), with: Array("Foundation.FormatStyle"), allowPrecededByDot: false)
        chars = String.replaceWordChars(chars, Array("Slice"), with: Array("Swift.Slice"), allowPrecededByDot: false)
        var t: String = ""
        // Actually invoking the ICU regex engine (even a precompiled NSRegularExpression) costs
        // real time proportional to the string length regardless of whether it matches -- these
        // 3 patterns run unconditionally on EVERY type reference, so guard each with a cheap
        // [Character] substring check first and skip the engine call entirely when the pattern
        // has no chance of matching. (`t` here is a scratch var solely for the regex calls'
        // String requirement; it is unconditionally reassigned again below before its next real
        // use, so the no-match case intentionally leaves it stale rather than paying for another
        // Array->String conversion nothing will read.)
        let mayHaveAsyncSequence = String.containsChars(chars, Array("AsyncSequence"))
        let mayHaveExtensionIn = String.containsChars(chars, Array("(extension in "))
        let mayHaveProtoQualifiedPath = chars.contains(".")
        if mayHaveAsyncSequence || mayHaveExtensionIn || mayHaveProtoQualifiedPath {
            t = String(chars)
            if mayHaveAsyncSequence {
                t = Parser.eraseAsyncSequenceGenerics(t)
            }
            if mayHaveExtensionIn {
                t = Parser.extensionInPrefixRegex.stringByReplacingMatches(in: t, options: [], range: NSRange(t.startIndex..<t.endIndex, in: t), withTemplate: "")
            }
            if mayHaveProtoQualifiedPath {
                // Simplify protocol-qualified associated type paths from the demangler
                // (e.g. A.Swift.BinaryFloatingPoint.RawSignificand -> A.RawSignificand)
                t = Parser.protoQualifiedAssocTypeRegex.stringByReplacingMatches(in: t, options: [], range: NSRange(t.startIndex..<t.endIndex, in: t), withTemplate: "$1$2.$3")
            }
            chars = Array(t)
        }

        // For each discovered protocol, add 'any' prefix when used as an existential type.
        // Track which ones are "ambiguous" (also have a concrete type with the same short name)
        // so we can preserve their module prefix to avoid Swift shadowing inside nested type bodies.
        var ambiguousAnyPlaceholders: [(placeholder: String, fullQualified: String)] = []
        // Every discoveredProtocols entry is a fully-qualified "Module.ProtocolName" dotted path
        // (see its declaration comment: "[DottedType]"). Profiling found the previous approach --
        // testing every one of (potentially thousands of, accumulated across the whole dependency
        // parse loop) discoveredProtocols entries as a substring of `t`, for every single type
        // reference -- was BY FAR the single largest remaining cost (>50% of the whole loop).
        // A protocol path can only ever be replaced below if it's bounded by a non-word,
        // non-dot character on the left (replaceWordChars below passes allowPrecededByDot: false)
        // and a non-word character on the right -- which means any REAL match must start at the
        // very beginning of a maximal dotted-identifier run in `t` and end at one of that run's
        // segment boundaries (a match starting mid-run, right after some other dot, would have a
        // preceding dot and never actually get replaced). So instead of testing every known
        // protocol against the whole string, walk `t` once collecting maximal dotted-identifier
        // runs, and for each one, test just its O(segment count) prefixes for Set membership --
        // this produces the exact same `words` as the old filter (any substring match that
        // *wasn't* one of these prefixes could never have passed replaceWordChars's boundary
        // check either, so dropping it changes no observable output) but in O(n) instead of
        // O(protocol count * n).
        var words: [String] = []
        if chars.contains(".") {
            let cn = chars.count
            var ci = 0
            while ci < cn {
                if chars[ci].isLetter || chars[ci] == "_" {
                    let runStart = ci
                    var segmentEnds: [Int] = []
                    var segStart = ci
                    while true {
                        var j = segStart
                        while j < cn && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") {
                            j += 1
                        }
                        segmentEnds.append(j)
                        if j < cn && chars[j] == "." && j + 1 < cn && (chars[j + 1].isLetter || chars[j + 1] == "_") {
                            segStart = j + 1
                            continue
                        }
                        break
                    }
                    if segmentEnds.count >= 2 {
                        for k in 1..<segmentEnds.count {
                            let candidate = String(chars[runStart..<segmentEnds[k]])
                            if discoveredProtocols.contains(candidate) {
                                words.append(candidate)
                            }
                        }
                    }
                    ci = segmentEnds.last ?? (runStart + 1)
                } else {
                    ci += 1
                }
            }
            words.sort(by: { $0.count > $1.count })
        }
        for p in words {
             let shortName = p.splitOnChar(".").last ?? p
             let isAmbiguous = discoveredConcreteTypes.contains(shortName)
             if isAmbiguous {
                 // Replace with a placeholder that won't be touched by module stripping.
                 // Restore with FULLY QUALIFIED 'any ModuleName.ProtocolName' after stripping
                 // to bypass Swift name shadowing inside nested type bodies.
                 // E.g., in Catalog.Resource.AppleDeviceTracking's body, bare 'AppleDeviceTracking'
                 // shadows the protocol, so we need 'any ModelCatalog.AppleDeviceTracking'.
                  let placeholder = "___ANY_PROTO_\(shortName)___"
                  chars = String.replaceWordChars(chars, Array(p), with: Array(placeholder), allowPrecededByDot: false)
                  // p is the fully qualified name (e.g., ModelCatalog.AppleDeviceTracking)
                  let fullQualified: String
                  if !defaultModule.isEmpty && p.hasPrefix(defaultModule + ".") {
                      let suffix = p.dropFirst(defaultModule.count)
                      fullQualified = "any ___SHIELDED_\(defaultModule)___\(suffix)"
                  } else {
                      fullQualified = "any \(p)"
                  }
                  ambiguousAnyPlaceholders.append((placeholder: placeholder, fullQualified: fullQualified))
             } else {
                 chars = String.replaceWordChars(chars, Array(p), with: Array("any \(p)"), allowPrecededByDot: false)
             }
        }

        if chars.contains("<") || chars.contains("[") {
            chars = String.stripGenericFromSequenceChars(chars)
            chars = String.stripModuleBeforeSubscriptOrGenericChars(chars)
        }

        // Strip available module prefixes from the type name
        let n = chars.count
        var idx = 0
        var scannedWords = Set<String>()
        while idx < n {
            if chars[idx].isLetter || chars[idx] == "_" {
                let start = idx
                while idx < n && (chars[idx].isLetter || chars[idx].isNumber || chars[idx] == "_") {
                    idx += 1
                }
                let word = String(chars[start..<idx])
                if idx < n && chars[idx] == "." {
                    if idx + 1 < n && chars[idx+1].isLetter {
                        if start == 0 || chars[start-1] != "." {
                            scannedWords.insert(word)
                        }
                    }
                }
            } else {
                idx += 1
            }
        }
        for word in scannedWords {
            if word == "__C" {
                // Real bridged ObjC types are conventionally UpperCamelCase and become directly
                // visible once the "__C." qualifier is stripped (e.g. "__C.CMTime" -> "CMTime").
                // A lowercase/snake_case name after "__C." (e.g. "__C.ccec_cp") is a private C
                // struct/typedef with no Swift-visible declaration at all — stripping the prefix
                // there just produces an unresolvable bare name ("cannot find type 'ccec_cp' in
                // scope"). Leave "__C." in place for those so removePrivateObjCTypeReferences
                // (postProcess) can recognize and drop the whole member instead.
                let source = chars
                let target: [Character] = ["_", "_", "C", "."]
                let simdPrefix: [Character] = Array("simd_")
                let qosClassPrefix: [Character] = Array("qos_class_t")
                var result: [Character] = []
                result.reserveCapacity(source.count)
                let sn = source.count
                var i = 0
                while i < sn {
                    if String.matches(source, at: i, target) {
                        let isWordCharBefore = !result.isEmpty && {
                            let c = result[result.count - 1]
                            return c.isLetter || c.isNumber || c == "_" || c == "$"
                        }()
                        let after = i + target.count
                        let isQosClass = String.matches(source, at: after, qosClassPrefix) && {
                            let endIdx = after + qosClassPrefix.count
                            if endIdx >= sn { return true }
                            let next = source[endIdx]
                            return !(next.isLetter || next.isNumber || next == "_")
                        }()
                        let isKnownRealLowercaseType = String.matches(source, at: after, simdPrefix) || isQosClass
                        let followedByLowercase = !isKnownRealLowercaseType && after < sn && source[after].isLowercase
                        if !isWordCharBefore && !followedByLowercase {
                            i = after
                            continue
                        }
                    }
                    result.append(source[i])
                    i += 1
                }
                chars = result
            } else if word != "Swift" && word != defaultModule && isModuleAvailable(word) {
                let isLocalType = modules[defaultModule]?.nestedTypes[word] != nil
                if !isLocalType {
                    let systemModules: Set<String> = [
                        "Swift", "Foundation", "ObjectiveC", "os", "Dispatch", "Metal", "CoreGraphics",
                        "CoreVideo", "CoreMedia", "IOSurface", "UniformTypeIdentifiers", "XPC", "Synchronization",
                        "MetricKit", "Combine"
                    ]
                    if !systemModules.contains(word) {
                        referencedModules.insert(word)
                    } else {
                        var shouldStrip = true
                        let dotTargetChars = Array(word) + ["."]
                        if String.containsChars(chars, dotTargetChars) {
                            let cn = chars.count
                            var searchIdx = 0
                            while searchIdx <= cn - dotTargetChars.count {
                                if String.matches(chars, at: searchIdx, dotTargetChars) {
                                    let afterDot = searchIdx + dotTargetChars.count
                                    var endIdx = afterDot
                                    while endIdx < cn && (chars[endIdx].isLetter || chars[endIdx].isNumber || chars[endIdx] == "_") {
                                        endIdx += 1
                                    }
                                    let qualifiedType = String(chars[afterDot..<endIdx])
                                    if ["FormatStyle", "Slice", "Decoder", "Encoder"].contains(qualifiedType) {
                                        shouldStrip = false
                                        break
                                    }
                                    if !qualifiedType.isEmpty && isTypeDefinedInFramework(qualifiedType) {
                                        shouldStrip = false
                                        break
                                    }
                                    if !qualifiedType.isEmpty && word == "CoreGraphics" && hasPublicSDKInterface(module: word) && !getFrameworkPubliclyVisibleTypes(module: word).contains(qualifiedType) {
                                        shouldStrip = false
                                        break
                                    }
                                    searchIdx = afterDot
                                } else {
                                    searchIdx += 1
                                }
                            }
                        }
                        if shouldStrip {
                            chars = String.replaceWordDotChars(chars, Array(word), with: [])
                        }
                        referencedModules.insert(word)
                    }
                }
            }
        }

        if String.containsChars(chars, Array("OS_dispatch_queue")) {
            chars = String.replaceLiteralChars(chars, of: Array("OS_dispatch_queue"), with: Array("DispatchQueue"))
        }
        if String.containsChars(chars, Array("NSOperatingSystemVersion")) {
            chars = String.replaceLiteralChars(chars, of: Array("NSOperatingSystemVersion"), with: Array("OperatingSystemVersion"))
        }

        t = String(chars)
        t = t.stripLongNumbers()
        t = t.stripNumbersAfterParen()
        chars = Array(t)

        var frameworks = Array(discoveredNamespaces)
        if !frameworks.contains(defaultModule) && !defaultModule.isEmpty {
            frameworks.append(defaultModule)
        }
        // Same anti-pattern (and fix) as the discoveredProtocols scan above: instead of testing
        // every known namespace against the whole string, collect every identifier segment in
        // `t` that's immediately followed by "." (the only shape replaceWordDotChars below can
        // ever actually match) in one linear pass, then look each candidate framework up in that
        // Set (O(1)) instead of scanning the whole string per framework (O(namespace count * n)).
        var moduleDotCandidates = Set<String>()
        do {
            let cn = chars.count
            var ci = 0
            while ci < cn {
                if chars[ci].isLetter || chars[ci] == "_" {
                    let start = ci
                    while ci < cn && (chars[ci].isLetter || chars[ci].isNumber || chars[ci] == "_") {
                        ci += 1
                    }
                    if ci < cn && chars[ci] == "." {
                        moduleDotCandidates.insert(String(chars[start..<ci]))
                    }
                } else {
                    ci += 1
                }
            }
        }
        for mod in frameworks {
             let modChars = Array(mod)
             if moduleDotCandidates.contains(mod) {
                  if mod == defaultModule {
                      chars = String.replaceWordDotChars(chars, modChars, with: [])
                  } else if isModuleAvailable(mod) {
                      // Keep the qualified module name prefix for available modules
                  } else {
                      chars = String.replaceWordDotChars(chars, modChars, with: Array("\(mod)_"))
                  }
             }
        }
        t = String(chars)

        // Restore ambiguous any-protocol placeholders with FULLY QUALIFIED form (e.g., any ModelCatalog.X)
        // This is necessary for protocols that share a short name with a nested concrete type.
        // E.g., ModelCatalog.AppleDeviceTracking (protocol) vs Catalog.Resource.AppleDeviceTracking (struct):
        // inside Catalog.Resource.AppleDeviceTracking's body, bare 'AppleDeviceTracking' resolves to
        // the concrete struct, so we use 'any ModelCatalog.AppleDeviceTracking' for disambiguation.
        for (placeholder, fullQualified) in ambiguousAnyPlaceholders {
            t = t.replacingOccurrences(of: placeholder, with: fullQualified)
        }

        // `t` is checked with `.contains(_:)` ~12 times below, each guarding a mutation that
        // usually doesn't fire (most `simplifyType` calls are plain, unqualified types with none
        // of these clauses) -- profiling showed these guards alone (Foundation's locale-aware
        // .contains, same anti-pattern as demangledContains in parse()) as this function's single
        // biggest cost. `t` DOES mutate between most of these checks (unlike demangled/mangled in
        // parse()), so one array can't be computed once and reused for the whole run -- instead,
        // tChars is recomputed immediately after every point `t` is reassigned, and `tContains`
        // reads whatever tChars currently holds.
        var tChars = Array(t)
        func tContains(_ literal: String) -> Bool {
            String.containsChars(tChars, Array(literal))
        }

        if tContains(".") {
            // Shield Swift standard types from JSON conversion
            t = t.replacingOccurrences(of: "Swift.String", with: "___SWIFT_SHIELDED_String___")
            t = t.replacingOccurrences(of: "Swift.Dictionary", with: "___SWIFT_SHIELDED_Dictionary___")
            t = t.replacingOccurrences(of: "Swift.Array", with: "___SWIFT_SHIELDED_Array___")
            t = t.replacingOccurrences(of: "Swift.Object", with: "___SWIFT_SHIELDED_Object___")

            t = t.replaceDotWord(word: "Array", replacement: ".JSONArray")
            t = t.replaceDotWord(word: "Dictionary", replacement: ".JSONDictionary")
            t = t.replaceDotWord(word: "Object", replacement: ".JSONObject")
            t = t.replaceDotWord(word: "String", replacement: ".JSONString")

            t = t.replacingOccurrences(of: "___SWIFT_SHIELDED_String___", with: "Swift.String")
            t = t.replacingOccurrences(of: "___SWIFT_SHIELDED_Dictionary___", with: "Swift.Dictionary")
            t = t.replacingOccurrences(of: "___SWIFT_SHIELDED_Array___", with: "Swift.Array")
            t = t.replacingOccurrences(of: "___SWIFT_SHIELDED_Object___", with: "Swift.Object")
            tChars = Array(t)
        }

        var prevT = ""
        while prevT != t {
            prevT = t
            t = t.replacingOccurrences(of: "any any ", with: "any ")
        }
        tChars = Array(t)

        if tContains("Optional") {
            t = t.replacingOccurrences(of: "Optional<", with: "___OPT_T___")
            t = t.replaceWordWithoutGeneric("Optional", with: "Optional<Any>")
            t = t.replacingOccurrences(of: "___OPT_T___", with: "Optional<")
            tChars = Array(t)
        }

        if tContains("Dictionary") {
            t = t.replaceWordWithoutGeneric("Dictionary", with: "[AnyHashable: Any]")
            tChars = Array(t)
        }
        if tContains("Array") {
            t = t.replaceWordWithoutGeneric("Array", with: "[Any]")
            tChars = Array(t)
        }

        while prevT != t {
            prevT = t
            t = t.stripModuleBeforeSubscriptOrGeneric()
            t = t.stripModuleBeforeAngle()
        }
        t = t.replacingOccurrences(of: ".[", with: "[")
        tChars = Array(t)

        if tContains("async") {
            t = t.replacingOccurrences(of: "(async throws)", with: "async throws")
            t = t.replacingOccurrences(of: "(async)", with: "async")
            tChars = Array(t)
        }
        if tContains("throws") {
            t = t.replacingOccurrences(of: "(throws)", with: "throws")
            tChars = Array(t)
        }

        if tContains("extension") {
            t = t.stripExtensionInParens()
            t = t.replaceExtensionParensWithAny()
            tChars = Array(t)
        }
        if tContains("==") {
            t = t.replacingOccurrences(of: "== String>", with: ">")
            // Constrained existentials against a primary-associated-type protocol (e.g. "any
            // Source<Self.Stream == A>", from IntelligencePlatformLibrary.Source<Stream>) carry
            // real information in "Self.<assoc> == A" — it says the existential's primary
            // associated type equals the enclosing generic param A, so it reconstructs validly
            // as "Source<A>". Stripping straight to "== A>" -> ">" (as used to happen) throws
            // that away, leaving main.swift's postProcess erasure with nothing to reconstruct
            // "Source<A>" from, so it always fell back to "Source<Any>" (compiles, but mismatches
            // the real ABI symbol -> assembly stub). Replace the whole "Self.<assoc> == A>" span
            // (not just "== A>") with a marker main.swift's postProcess resolves to "A>", since
            // leaving "Self.<assoc> " in front of the marker would produce invalid syntax.
            let (replaced, foundAssocNames) = t.replaceSelfAssociatedTypeSameTypeAWithMarker()
            t = replaced
            for (proto, assocName) in foundAssocNames {
                primaryAssociatedTypeNames[proto] = assocName
            }
            // A constrained existential whose same-type RHS is a CONCRETE type (e.g. "any
            // Swift.Sequence<Self.Swift.Sequence.Element == Swift.Int>", from
            // ContiguousBitSet.init(_:)) isn't handled by the marker replacement above (which
            // only fires for the placeholder "A") — reconstruct it as primary-associated-type
            // sugar ("any Swift.Sequence<Swift.Int>") before stripConstrainedExistentialGenerics
            // (main.swift postProcess) would otherwise erase the whole clause.
            t = t.replaceConcretePrimaryAssociatedTypeConstraint()
            tChars = Array(t)
        }
        if tContains("some") {
            // `some` opaque-return types demangle with no reconstructable underlying-protocol
            // info, so this can only ever be a heuristic fallback. `body`/`makeBody` are the
            // SwiftUI View-protocol requirement names (View.body, ViewModifier/ViewStyle-family
            // .makeBody(configuration:)) — using the generic `Sendable` fallback there produces
            // a type that satisfies Sendable but not the actual `Body: View` associated-type
            // bound the conforming type is required to satisfy.
            let shortMemberName = memberName?.components(separatedBy: "(").first
            let replacement = (shortMemberName == "body" || shortMemberName == "makeBody") ? "some SwiftUI.View" : "some Sendable"
            t = t.replaceWord("some", with: replacement)
            tChars = Array(t)
        }

        if tContains("set {") {
            t = String(t.components(separatedBy: "set {").first!).trimmingCharacters(in: .whitespaces)
        }
        // Find the first `{` that is NOT inside a `<...>` generic clause.
        // `Pack{A}` is a parameter pack type where `{A}` is inside `<Pack{A}>` —
        // truncating there would corrupt the signature.
        var braceOutsideGeneric: String.Index? = nil
        var angleDepth = 0
        for idx in t.indices {
            switch t[idx] {
            case "<": angleDepth += 1
            case ">": if angleDepth > 0 { angleDepth -= 1 }
            case "{": if angleDepth == 0 { braceOutsideGeneric = idx; break }
            default: break
            }
            if braceOutsideGeneric != nil { break }
        }
        if let brace = braceOutsideGeneric {
            t = String(t[..<brace]).trimmingCharacters(in: .whitespaces)
        }
        // Remove `}` that are NOT inside `<...>` generics (e.g. stray braces from body fragments).
        // `Pack{A}` braces inside `<...>` must be preserved for the Pack-fix regex in postProcess.
        var cleaned = ""
        var adepth = 0
        for ch in t {
            switch ch {
            case "<": adepth += 1; cleaned.append(ch)
            case ">": if adepth > 0 { adepth -= 1 }; cleaned.append(ch)
            case "}": if adepth > 0 { cleaned.append(ch) } // inside <...>: keep; outside: drop
            default: cleaned.append(ch)
            }
        }
        t = cleaned
        tChars = Array(t)

        if tContains("& any ") {
            t = t.replacingOccurrences(of: "& any ", with: "& ")
            tChars = Array(t)
        }

        // Parenthesize optional existentials and existential composition metatypes:
        // 'any P1 & P2.Type?' -> '(any P1 & P2).Type?'
        // 'any P?' -> '(any P)?', 'any P1 & P2?' -> '(any P1 & P2)?'
        if tContains("any ") {
            t = t.replacingOccurrences(
                of: #"any\s+([a-zA-Z0-9_.]+(?:\s*&\s*[a-zA-Z0-9_.]+)+)\.Type([\?!]?)"#,
                with: "(any $1).Type$2",
                options: .regularExpression
            )
            t = t.replacingOccurrences(
                of: #"any\s+([a-zA-Z0-9_.]+(?:\s*&\s*[a-zA-Z0-9_.]+)*)([\?!])"#,
                with: "(any $1)$2",
                options: .regularExpression
            )
        }

        if isMethodSignature {
            return stripLabelsFromMethodSignature(t)
        } else {
            let stripped = stripFunctionTypeLabels(t)
            return Parser.escapeClosures(in: stripped, isTopLevelParameter: false)
        }
    }

    // simplifyType(..., isMethodSignature: true) can collapse a method/init's whole parameter
    // list down to a bare type/modifier string with no "(...)" at all -- e.g. an unresolvable
    // parameter type simplifies straight to "Any", producing "Any async throws" instead of
    // "(_: Any) async throws". Both call sites (init and plain-method construction) then
    // concatenate that directly after the member name/generics with no separator and run it
    // through fixUnnamedParameters, which silently no-ops when there's no "(" to find --
    // rendering the invalid "initAny async throws"/"makeConnection<A1, B1>Any throws". Detect a
    // missing leading "(" here and synthesize one, stripping any trailing throws/async/rethrows
    // modifiers first so they land after the parenthesized parameter instead of inside it.
    static func wrapBareSignatureInParensIfNeeded(_ signature: String) -> String {
        guard !signature.hasPrefix("(") else { return signature }
        var body = signature.trimmingCharacters(in: .whitespaces)
        var trailingModifiers = ""
        var strippedModifier = true
        while strippedModifier {
            strippedModifier = false
            for modifier in ["throws", "async", "rethrows"] {
                if body.hasSuffix(modifier) {
                    body = String(body.dropLast(modifier.count)).trimmingCharacters(in: .whitespaces)
                    trailingModifiers = modifier + (trailingModifiers.isEmpty ? "" : " " + trailingModifiers)
                    strippedModifier = true
                    break
                }
            }
        }
        return "(_: \(body))" + (trailingModifiers.isEmpty ? "" : " " + trailingModifiers)
    }

    static func fixUnnamedParameters(_ sig: String, isSubscript: Bool = false, escapingMap: [Int: Bool]? = nil, defaultArgs: Set<Int>? = nil) -> String {
        guard let openParen = sig.firstIndex(of: "(") else { return sig }
        let prefix = sig[..<sig.index(after: openParen)]
        let rest = String(sig[sig.index(after: openParen)...])
        
        var depth = 0
        var matchingIndex: String.Index? = nil
        for (idx, char) in rest.enumerated() {
            if char == "(" { depth += 1 }
            else if char == ")" {
                if depth == 0 {
                    matchingIndex = rest.index(rest.startIndex, offsetBy: idx)
                    break
                }
                depth -= 1
            }
        }
        guard let closeParen = matchingIndex else { return sig }
        
        let paramsPart = rest[..<closeParen]
        let suffix = rest[closeParen...]
        
        var paramList = [String]()
        var current = ""
        var pDepth = 0
        var aDepth = 0
        var sDepth = 0
        
        let chars = Array(paramsPart)
        var idx = 0
        while idx < chars.count {
            let c = chars[idx]
            if c == "(" { pDepth += 1 }
            else if c == ")" { pDepth -= 1 }
            else if c == "[" { sDepth += 1 }
            else if c == "]" { sDepth -= 1 }
            else if c == "<" { aDepth += 1 }
            else if c == ">" {
                if idx > 0 && chars[idx - 1] == "-" {
                    // Ignore ->
                } else {
                    aDepth -= 1
                }
            }
            
            if c == "," && pDepth == 0 && aDepth == 0 && sDepth == 0 {
                paramList.append(current)
                current = ""
            } else {
                current.append(c)
            }
            idx += 1
        }
        paramList.append(current)

        var newParams = [String]()
        var unnamedCount = 1
        for (paramIndex, p) in paramList.enumerated() {
            let trimmed = p.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            
            var hasLabel = false
            var depth_p = 0
            var depth_a = 0
            var depth_s = 0
            var colonIdx: String.Index? = nil
            for (index, char) in trimmed.enumerated() {
                if char == "(" { depth_p += 1 }
                else if char == ")" { depth_p -= 1 }
                else if char == "<" { depth_a += 1 }
                else if char == ">" { depth_a -= 1 }
                else if char == "[" { depth_s += 1 }
                else if char == "]" { depth_s -= 1 }
                else if char == ":" && depth_p == 0 && depth_a == 0 && depth_s == 0 {
                    hasLabel = true
                    colonIdx = trimmed.index(trimmed.startIndex, offsetBy: index)
                    break
                }
            }

            var labelPart = ""
            var typePart = trimmed
            var labelName = ""
            if hasLabel, let cIdx = colonIdx {
                labelName = String(trimmed[..<cIdx]).trimmingCharacters(in: .whitespaces)
                labelPart = labelName + ": "
                typePart = String(trimmed[trimmed.index(after: cIdx)...]).trimmingCharacters(in: .whitespaces)
            }

            let isEsc = escapingMap?[paramIndex] ?? true
            var escapedType = Parser.escapeClosures(in: typePart, isTopLevelParameter: true, isEscaping: isEsc)
            
            let cleanType = escapedType.trimmingCharacters(in: .whitespaces)
            let isSpanType = cleanType.contains("Span") && !cleanType.contains("SpanContext")
            let isNoncopyableType = isSpanType || cleanType.contains("Executable") || cleanType.contains("PixelBuffer")
            let hasOwnership = cleanType.hasPrefix("borrowing ") || cleanType.hasPrefix("consuming ") || cleanType.hasPrefix("inout ") || cleanType.hasPrefix("__shared ") || cleanType.hasPrefix("__owned ")
            if isNoncopyableType && !hasOwnership {
                escapedType = "borrowing " + escapedType
            }

            if isSubscript {
                if hasLabel && labelName != "_" {
                    newParams.append("\(labelName) arg\(unnamedCount): \(escapedType)")
                } else {
                    newParams.append("_ arg\(unnamedCount): \(escapedType)")
                }
                unnamedCount += 1
            } else {
                if (!hasLabel && trimmed != "()") || (hasLabel && labelName == "_") {
                    newParams.append("_ arg\(unnamedCount): " + escapedType)
                    unnamedCount += 1
                } else {
                    newParams.append(labelPart + escapedType)
                }
            }
        }
        return String(prefix) + newParams.joined(separator: ", ") + String(suffix)
    }
    
    func isModuleAvailable(_ name: String) -> Bool {
        if let cached = moduleAvailabilityCache[name] { return cached }
        let result = computeModuleAvailable(name)
        moduleAvailabilityCache[name] = result
        return result
    }

    private func computeModuleAvailable(_ name: String) -> Bool {
        if name == "OS" { return false }
        if ["Swift", "Foundation", "ObjectiveC"].contains(name) { return true }
        let sdkRoot = ConfigManager.sdkRoot
        
        // 1. Check if name is in usr/lib/swift (standard library modules)
        let swiftLibPaths = [
            "\(sdkRoot)/usr/lib/swift/\(name).swiftmodule",
            "\(sdkRoot)/usr/lib/swift/libswift\(name).tbd"
        ]
        for path in swiftLibPaths {
            if FileManager.default.fileExists(atPath: path) {
                return true
            }
        }
        
        // 2. Check if name is a framework with a Modules directory containing a swiftmodule or modulemap
        let frameworkPaths = [
            "\(sdkRoot)/System/Library/Frameworks/\(name).framework",
            "\(sdkRoot)/System/Library/PrivateFrameworks/\(name).framework",
            "\(sdkRoot)/System/Library/SubFrameworks/\(name).framework",
            "LocalFrameworks/\(name).framework"
        ]
        for fwPath in frameworkPaths {
            let modulesPath = "\(fwPath)/Modules"
            let tbdPath = "\(fwPath)/\(name).tbd"
            let tbdPathA = "\(fwPath)/Versions/A/\(name).tbd"
            let tbdPathCurrent = "\(fwPath)/Versions/Current/\(name).tbd"
            if FileManager.default.fileExists(atPath: modulesPath) ||
               FileManager.default.fileExists(atPath: tbdPath) ||
               FileManager.default.fileExists(atPath: tbdPathA) ||
               FileManager.default.fileExists(atPath: tbdPathCurrent) {
                return true
            }
        }
        
        // 3. Built-in system modules
        let system = ["Swift", "Foundation", "CoreFoundation", "UniformTypeIdentifiers", "os", "ObjectiveC", "CoreVideo", "CoreMedia", "IOSurface", "__C"]
        if system.contains(name) {
            return true
        }
        
        return false
    }

    func genericParamsString(for node: TypeNode) -> String {
        if !node.isGeneric { return "" }
        var count = 1
        let fullPath1 = defaultModule + "." + node.name
        let fullPath2 = node.name
        if let inferredCount = discoveredGenerics[fullPath1] {
            count = inferredCount
        } else if let inferredCount = discoveredGenerics[fullPath2] {
            count = inferredCount
        }
        let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
        var params = [String]()
        for i in 0..<count {
            if i < placeholders.count {
                params.append(placeholders[i])
            } else {
                params.append("A\(i)")
            }
        }
        return "<\(params.joined(separator: ", "))>"
    }
    
    private func hasPublicSDKInterface(module: String) -> Bool {
        let sdkRoot = ConfigManager.sdkRoot
        let publicDir = "\(sdkRoot)/System/Library/Frameworks/\(module).framework/Modules/\(module).swiftmodule"
        if let files = try? FileManager.default.contentsOfDirectory(atPath: publicDir),
           files.contains(where: { $0.hasSuffix(".swiftinterface") }) {
            return true
        }
        return false
    }

    func getFrameworkInterfaceContent(module: String) -> String {
        if let cached = frameworkInterfaceCache[module] {
            return cached
        }
        var mergedContent = ""
        let sdkRoot = ConfigManager.sdkRoot
        let searchDirs = [
            "\(sdkRoot)/System/Library/Frameworks/\(module).framework/Modules/\(module).swiftmodule",
            "\(sdkRoot)/System/Library/PrivateFrameworks/\(module).framework/Modules/\(module).swiftmodule",
            "\(sdkRoot)/System/Library/SubFrameworks/\(module).framework/Modules/\(module).swiftmodule",
            "LocalFrameworks/\(module).framework/Modules/\(module).swiftmodule"
        ]
        
        for dir in searchDirs {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for file in files {
                if file.hasSuffix(".swiftinterface") {
                    let path = "\(dir)/\(file)"
                    if let content = try? String(contentsOfFile: path, encoding: .utf8) {
                        mergedContent += content + "\n"
                    }
                }
            }
        }
        frameworkInterfaceCache[module] = mergedContent
        return mergedContent
    }

    func getFrameworkDefinedTypes(module: String) -> Set<String> {
        var visited = Set<String>()
        return getFrameworkDefinedTypes(module: module, visited: &visited)
    }

    private func getFrameworkDefinedTypes(module: String, visited: inout Set<String>) -> Set<String> {
        if let cached = frameworkDefinedTypesCache[module] {
            return cached
        }
        guard !visited.contains(module) else { return [] }
        visited.insert(module)

        let content = getFrameworkInterfaceContent(module: module)
        var defined = content.scanFrameworkDefinedTypes()
        defined.formUnion(Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: module))
        // Follow `@_exported (public) import SubModule` except `SwiftUICore` (where
        // `SwiftUI.ForEach` extensions in Charts rely on Phase 2 skipping it).
        for line in content.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let subMod: String
            if trimmed.hasPrefix("@_exported import ") {
                subMod = String(trimmed.dropFirst("@_exported import ".count))
            } else if trimmed.hasPrefix("@_exported public import ") {
                subMod = String(trimmed.dropFirst("@_exported public import ".count))
            } else {
                continue
            }
            let topSub = subMod.trimmingCharacters(in: .whitespaces).components(separatedBy: ".").first ?? ""
            if !topSub.isEmpty && topSub != module && topSub != "SwiftUICore" && !visited.contains(topSub) {
                defined.formUnion(getFrameworkDefinedTypes(module: topSub, visited: &visited))
            }
        }
        if module == "SwiftUI" {
            // `View`, `EnvironmentValues`, and `Transaction` are re-exported from `SwiftUICore`
            // (which we otherwise skip above because Charts relies on skipping `SwiftUI.ForEach`);
            // register them explicitly so extensions are emitted instead of flattened.
            defined.insert("View")
            defined.insert("EnvironmentValues")
            defined.insert("Transaction")
        }
        if module == "os" {
            // `os.swiftmodule` lives under usr/lib/swift/, not System/Library/Frameworks/os.framework.
            defined.insert("Logger")
        }
        frameworkDefinedTypesCache[module] = defined
        return defined
    }

    private var frameworkPubliclyVisibleTypesCache: [String: Set<String>] = [:]
    private var macOSUnavailableModuleTypesCache: [String: Set<String>] = [:]

    func getMacOSUnavailableExternalTypes(forModules modulesList: [String]) -> Set<String> {
        let commonSkipNames: Set<String> = [
            "Body", "Element", "Value", "Content", "ID", "Key", "Error", "Action",
            "Configuration", "Style", "State", "Context", "Options", "Result", "Type",
            "Item", "Input", "Output", "Target", "Source", "Delegate", "View", "Scene",
            "Model", "Kind", "Filter", "Store", "Manager", "Provider", "Service",
            "Request", "Response", "Entry", "Event", "Record", "Metadata", "Status",
            "Mode", "Format", "Location", "Category", "Identifier", "Index", "Range",
            "Size", "Point", "Rect", "Color", "Image", "Font", "Text", "Label",
            "Button", "Navigation", "Presentation", "Environment", "Preference",
            "Transaction", "Animation", "Transition", "Layout", "Shape", "Path",
            "Transform", "Geometry", "Coordinator", "Handler", "DataSource", "CodingKeys",
            "RawValue", "Representation", "Builder", "Iterator", "AsyncIterator", "Indices"
        ]
        var result = Set<String>()
        let skippedMods: Set<String> = ["Swift", "Foundation", "ObjectiveC", "Dispatch", "os", "__C", defaultModule]
        let declRegex = try? NSRegularExpression(pattern: #"\b(?:struct|class|enum|actor|protocol|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#, options: [])
        let objcDeclRegex = try? NSRegularExpression(pattern: #"^\s*@(?:interface|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#, options: [])
        let cTypedefRegex = try? NSRegularExpression(pattern: #"typedef\b[^;]*\b([A-Za-z_][A-Za-z0-9_]*)\s*;"#, options: [])
        let apiUnavailRegex = try? NSRegularExpression(pattern: #"API_UNAVAILABLE\s*\(([^)]*)\)"#, options: [.caseInsensitive])

        for mod in modulesList where !skippedMods.contains(mod) {
            if let cached = macOSUnavailableModuleTypesCache[mod] {
                result.formUnion(cached)
                continue
            }
            var unavail = Set<String>()
            var avail = Set<String>()

            // 1. Scan .swiftinterface
            let iface = getFrameworkInterfaceContent(module: mod)
            if !iface.isEmpty {
                var recentLines = [String]()
                var braceDepth = 0
                var pendingUnavailDepth: Int? = nil
                for rawLine in iface.components(separatedBy: "\n") {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || trimmed.hasPrefix("//") { continue }

                    let isUnavailableAttr = trimmed.contains("@available") &&
                        (trimmed.contains("macOS, unavailable") || trimmed.contains("macOS,unavailable")) &&
                        !trimmed.contains("introduced:")

                    if let m = declRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: (trimmed as NSString).length)),
                       let r = Range(m.range(at: 1), in: trimmed) {
                        let name = String(trimmed[r])
                        let hasRecentUnavail = isUnavailableAttr || recentLines.contains {
                            $0.contains("@available") && ($0.contains("macOS, unavailable") || $0.contains("macOS,unavailable")) && !$0.contains("introduced:")
                        }
                        if hasRecentUnavail || pendingUnavailDepth != nil {
                            unavail.insert(name)
                            unavail.insert("\(mod).\(name)")
                        } else {
                            avail.insert(name)
                        }
                    }

                    if trimmed.hasPrefix("extension ") && (isUnavailableAttr || recentLines.contains {
                        $0.contains("@available") && ($0.contains("macOS, unavailable") || $0.contains("macOS,unavailable")) && !$0.contains("introduced:")
                    }) {
                        if pendingUnavailDepth == nil { pendingUnavailDepth = braceDepth }
                    }

                    for ch in trimmed {
                        if ch == "{" { braceDepth += 1 }
                        else if ch == "}" {
                            if braceDepth > 0 { braceDepth -= 1 }
                            if let ud = pendingUnavailDepth, braceDepth <= ud {
                                pendingUnavailDepth = nil
                            }
                        }
                    }

                    if trimmed.hasPrefix("@") {
                        recentLines.append(trimmed)
                        if recentLines.count > 6 { recentLines.removeFirst() }
                    } else if !trimmed.hasPrefix("public ") && !trimmed.hasPrefix("open ") && !trimmed.hasPrefix("nonisolated ") {
                        recentLines.removeAll()
                    } else if trimmed.contains("{") || !trimmed.hasPrefix("@") {
                        recentLines.removeAll()
                    }
                }
            }

            // 2. Scan ObjC/C Headers
            let headersDir = "\(ConfigManager.sdkRoot)/System/Library/Frameworks/\(mod).framework/Headers"
            if let en = FileManager.default.enumerator(atPath: headersDir) {
                for case let rel as String in en where rel.hasSuffix(".h") {
                    guard let text = try? String(contentsOfFile: "\(headersDir)/\(rel)", encoding: .utf8) else { continue }
                    let lines = text.components(separatedBy: "\n")
                    var unavailCountdown = 0
                    for line in lines {
                        let nsLine = line as NSString
                        let fullRange = NSRange(location: 0, length: nsLine.length)
                        if let am = apiUnavailRegex?.firstMatch(in: line, options: [], range: fullRange),
                           let ar = Range(am.range(at: 1), in: line) {
                            if line[ar].lowercased().contains("macos") {
                                unavailCountdown = 5
                            }
                        }
                        if unavailCountdown > 0 {
                            if let om = objcDeclRegex?.firstMatch(in: line, options: [], range: fullRange),
                               let or = Range(om.range(at: 1), in: line) {
                                unavail.insert(String(line[or]))
                                unavailCountdown = 0
                            } else if let cm = cTypedefRegex?.firstMatch(in: line, options: [], range: fullRange),
                                      let cr = Range(cm.range(at: 1), in: line) {
                                unavail.insert(String(line[cr]))
                                unavailCountdown = 0
                            } else if let am2 = apiUnavailRegex?.firstMatch(in: line, options: [], range: fullRange),
                                      let ar2 = Range(am2.range(at: 1), in: line),
                                      line[ar2].lowercased().contains("macos"),
                                      line.contains("typedef "),
                                      let tm = try? NSRegularExpression(pattern: #"typedef\b[^;]*\*\s*([A-Za-z_][A-Za-z0-9_]*)\b"#, options: []).firstMatch(in: line, options: [], range: fullRange),
                                      let tr = Range(tm.range(at: 1), in: line) {
                                unavail.insert(String(line[tr]))
                                unavailCountdown = 0
                            } else {
                                unavailCountdown -= 1
                            }
                        }
                    }
                }
            }

            let filtered = unavail.subtracting(avail).subtracting(commonSkipNames).filter { $0.count >= 4 }
            macOSUnavailableModuleTypesCache[mod] = filtered
            result.formUnion(filtered)
        }

        if let ownTypes = modules[defaultModule]?.nestedTypes.keys {
            result.subtract(ownTypes)
        }
        return result
    }
    private func getFrameworkPubliclyVisibleTypes(module: String) -> Set<String> {
        var visited = Set<String>()
        return getFrameworkPubliclyVisibleTypes(module: module, visited: &visited)
    }

    private func getFrameworkPubliclyVisibleTypes(module: String, visited: inout Set<String>) -> Set<String> {
        if let cached = frameworkPubliclyVisibleTypesCache[module] {
            return cached
        }
        guard !visited.contains(module) else { return [] }
        visited.insert(module)

        var defined = getFrameworkDefinedTypes(module: module)
        let content = getFrameworkInterfaceContent(module: module)
        for line in content.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let subMod: String
            if trimmed.hasPrefix("@_exported import ") {
                subMod = String(trimmed.dropFirst("@_exported import ".count))
            } else if trimmed.hasPrefix("@_exported public import ") {
                subMod = String(trimmed.dropFirst("@_exported public import ".count))
            } else {
                continue
            }
            let topSub = subMod.trimmingCharacters(in: .whitespaces).components(separatedBy: ".").first ?? ""
            if !topSub.isEmpty && topSub != module && !visited.contains(topSub) {
                defined.formUnion(getFrameworkPubliclyVisibleTypes(module: topSub, visited: &visited))
            }
        }

        frameworkPubliclyVisibleTypesCache[module] = defined
        return defined
    }

    struct ExternalGenericInfo {
        let params: [String]
        let constraints: [Int: [String]]
        let packParamIndices: Set<Int>
    }
    private var externalGenericInfoCache: [String: ExternalGenericInfo?] = [:]
    private var externalIsProtocolCache: [String: Bool] = [:]

    func externalTypeIsProtocol(module: String, typeName: String) -> Bool {
        let key = "\(module).\(typeName)"
        if let cached = externalIsProtocolCache[key] { return cached }
        let iface = getFrameworkInterfaceContent(module: module)
        guard !iface.isEmpty else {
            externalIsProtocolCache[key] = false
            return false
        }
        let shortName = typeName.split(separator: ".").last.map(String.init) ?? typeName
        let esc = NSRegularExpression.escapedPattern(for: shortName)
        let isProto = iface.range(of: #"(?:^|\n)\s*(?:@\S+(?:\([^)]*\))?\s+)*public\s+protocol\s+"# + esc + #"\b"#, options: .regularExpression) != nil
        externalIsProtocolCache[key] = isProto
        return isProto
    }

    func externalTypeGenericInfo(module: String, typeName: String) -> ExternalGenericInfo? {
        var visited = Set<String>()
        return externalTypeGenericInfo(module: module, typeName: typeName, visited: &visited)
    }

    private func externalTypeGenericInfo(module: String, typeName: String, visited: inout Set<String>) -> ExternalGenericInfo? {
        let key = "\(module).\(typeName)"
        if let cached = externalGenericInfoCache[key] { return cached }
        guard visited.insert(module).inserted else { return nil }
        let content = getFrameworkInterfaceContent(module: module)
        guard !content.isEmpty else {
            externalGenericInfoCache[key] = .some(nil)
            return nil
        }
        let escapedName = NSRegularExpression.escapedPattern(for: typeName)
        let pattern = "(?:struct|class|enum|actor)\\s+\(escapedName)\\s*<([^>]+)>"
        if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
            for line in content.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
                guard let m = regex.firstMatch(in: trimmed, options: [], range: nsRange),
                      let paramsRange = Range(m.range(at: 1), in: trimmed) else { continue }
                let rawParams = String(trimmed[paramsRange])
                var params: [String] = []
                var constraints: [Int: [String]] = [:]
                var packParamIndices: Set<Int> = []
                for (idx, part) in rawParams.components(separatedBy: ",").enumerated() {
                    let pieces = part.components(separatedBy: ":")
                    var pName = pieces[0].trimmingCharacters(in: .whitespaces)
                    if pName.hasPrefix("each ") {
                        packParamIndices.insert(idx)
                        pName = String(pName.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    }
                    params.append(pName)
                    if pieces.count > 1 {
                        let bound = pieces.dropFirst().joined(separator: ":").replacingOccurrences(of: "::", with: ".").trimmingCharacters(in: .whitespaces)
                        if !bound.isEmpty && !bound.hasPrefix("~") {
                            constraints[idx, default: []].append(bound)
                        }
                    }
                }
                let afterParams = String(trimmed[paramsRange.upperBound...])
                if let whereRange = afterParams.range(of: " where ") {
                    var whereBody = String(afterParams[whereRange.upperBound...])
                    if let braceIdx = whereBody.firstIndex(of: "{") {
                        whereBody = String(whereBody[..<braceIdx])
                    }
                    for clause in whereBody.splitByCommaRespectingBrackets() {
                        let c = clause.trimmingCharacters(in: .whitespaces)
                        guard !c.contains("=="), let colonIdx = c.firstIndex(of: ":") else { continue }
                        let lhs = String(c[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                        let rhs = String(c[c.index(after: colonIdx)...]).replacingOccurrences(of: "::", with: ".").trimmingCharacters(in: .whitespaces)
                        if let idx = params.firstIndex(of: lhs), !rhs.isEmpty && !rhs.hasPrefix("~") {
                            constraints[idx, default: []].append(rhs)
                        }
                    }
                }
                let info = ExternalGenericInfo(params: params, constraints: constraints, packParamIndices: packParamIndices)
                externalGenericInfoCache[key] = .some(info)
                return info
            }
        }
        // Fallback: check @_exported (public) import submodules (e.g. SwiftUI -> SwiftUICore for Binding)
        if let exportRegex = try? NSRegularExpression(pattern: #"@_exported\s+(?:public\s+)?import\s+([A-Za-z_][A-Za-z0-9_]*)"#, options: []) {
            let nsContent = content as NSString
            for m in exportRegex.matches(in: content, options: [], range: NSRange(location: 0, length: nsContent.length)) {
                guard let subRange = Range(m.range(at: 1), in: content) else { continue }
                let subMod = String(content[subRange])
                if let subInfo = externalTypeGenericInfo(module: subMod, typeName: typeName, visited: &visited) {
                    externalGenericInfoCache[key] = .some(subInfo)
                    return subInfo
                }
            }
        }
        externalGenericInfoCache[key] = .some(nil)
        return nil
    }

    // ObjC/C type-name prefixes the framework being generated owns: the module name itself
    // (ColorSyncProfileRef) and its camel-case initials (VideoToolbox -> "VT",
    // NetworkExtension -> "NE", LocalAuthentication -> "LA"), also with a trailing "Kit" word
    // dropped (DiskImageKit -> "DI"). Only the FULL initials count, never a prefix of them:
    // MetalPerformanceShadersGraph's "MPSG" must not claim "MPS", which belongs to the real
    // MetalPerformanceShaders framework. For an overlay module like _PassKit_SwiftUI the owner
    // is the first component (PassKit).
    static func ownedTypePrefixes(forModule module: String) -> [String] {
        let owner = module.split(separator: "_").first.map(String.init) ?? module
        var words: [String] = []
        for ch in owner {
            if ch.isUppercase || words.isEmpty { words.append(String(ch)) } else { words[words.count - 1].append(ch) }
        }
        let initialsOf: ([String]) -> String = { $0.compactMap { $0.first }.map(String.init).joined() }
        var prefixes = [owner, initialsOf(words)]
        if words.count > 1, words.last == "Kit" { prefixes.append(initialsOf(Array(words.dropLast()))) }
        return prefixes
    }

    // True when `typeName` carries a prefix owned by the framework under generation, i.e. that
    // framework is the real declaring owner of the (declaration-less in the TBD) ObjC type, so a
    // bare-name alias to the local stub can't shadow someone else's real type.
    // A class the framework itself exports (an `objc-classes:` entry, registered as a node in
    // defaultModule) is excluded: the real Clang declaration already resolves its bare name
    // (e.g. MPSGraphExecutable), and a stub alias would shadow it with an empty struct.
    // Not for overlay modules (_X_Y): their owner X is a real, imported framework, so a stub alias
    // would shadow X's real types (e.g. LocalAuthentication's LAContext).
    // C/ObjC enum and typedef names declared in `framework`'s own Headers/ directory.
    private static func scanHeaderDeclaredTypes(inFramework framework: String) -> Set<String> {
        let headersDir = "\(ConfigManager.sdkRoot)/System/Library/Frameworks/\(framework).framework/Headers"
        guard let en = FileManager.default.enumerator(atPath: headersDir) else { return [] }
        let enumRegex = try? NSRegularExpression(
            pattern: #"(?:NS|CF)_(?:ENUM|OPTIONS|CLOSED_ENUM|ERROR_ENUM)\s*\([^,]+,\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)"#)
        let typedefRegex = try? NSRegularExpression(
            pattern: #"(?:typedef\s+[^;{}\n]*?|\})\s*\b([A-Za-z_][A-Za-z0-9_]*)\s*(?:(?:NS|CF|API|CV|CG|CM)_[A-Z0-9_]+(?:\([^)]*\))?\s*)*;"#)
        let cpStructRegex = try? NSRegularExpression(
            pattern: #"CP_(?:STRUCT_REF|OBJECT_DECL)\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)"#)
        var result = Set<String>()
        for case let rel as String in en where rel.hasSuffix(".h") {
            guard let text = try? String(contentsOfFile: "\(headersDir)/\(rel)", encoding: .utf8) else { continue }
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            if let enumRegex {
                for m in enumRegex.matches(in: text, range: nsRange) {
                    if let r = Range(m.range(at: 1), in: text) { result.insert(String(text[r])) }
                }
            }
            if let typedefRegex {
                for m in typedefRegex.matches(in: text, range: nsRange) {
                    if let r = Range(m.range(at: 1), in: text) { result.insert(String(text[r])) }
                }
            }
            if let cpStructRegex {
                for m in cpStructRegex.matches(in: text, range: nsRange) {
                    if let r = Range(m.range(at: 1), in: text) { result.insert("\(text[r])_t") }
                }
            }
        }
        return result
    }

    private var ownHeaderDeclaredTypesCache: Set<String>?
    private var foundationHeaderDeclaredTypesCache: Set<String>?
    private func isDeclaredInOwnHeaders(_ typeName: String) -> Bool {
        guard !defaultModule.hasPrefix("_"), defaultModule != "Foundation", defaultModule != "AppKit" else { return false }
        if ownHeaderDeclaredTypesCache == nil {
            ownHeaderDeclaredTypesCache = Parser.scanHeaderDeclaredTypes(inFramework: defaultModule)
        }
        guard ownHeaderDeclaredTypesCache?.contains(typeName) == true else { return false }
        if foundationHeaderDeclaredTypesCache == nil {
            foundationHeaderDeclaredTypesCache = Parser.scanHeaderDeclaredTypes(inFramework: "Foundation")
        }
        return foundationHeaderDeclaredTypesCache?.contains(typeName) != true
    }

    private var objcClassOwnedPrefixesCache: Set<String>?
    private func objcClassOwnedPrefixes() -> Set<String> {
        if let cached = objcClassOwnedPrefixesCache { return cached }
        var counts: [String: Int] = [:]
        let excludedObjcPrefixes: Set<String> = [
            "NS", "MPS", "MTL", "MDL", "CG", "CV", "CM", "CF", "CA", "CI", "CL", "AV", "UI", "Sec", "SP"
        ]
        if let prefixRegex = try? NSRegularExpression(pattern: #"^([A-Z]{2,3})(?=[A-Z][a-z])"#),
           let mod = modules[defaultModule] {
            for node in mod.nestedTypes.values where node.isObjcBridged {
                let nsRange = NSRange(node.name.startIndex..<node.name.endIndex, in: node.name)
                if let m = prefixRegex.firstMatch(in: node.name, range: nsRange),
                   let r = Range(m.range(at: 1), in: node.name) {
                    let prefix = String(node.name[r])
                    if !excludedObjcPrefixes.contains(prefix) && prefix.first == defaultModule.first {
                        counts[prefix, default: 0] += 1
                    }
                }
            }
        }
        let externalPrefixes = Set(referencedModules.filter { $0 != defaultModule }.flatMap {
            Parser.ownedTypePrefixes(forModule: $0)
        })
        let result = Set(counts.filter { $0.value >= 2 && !externalPrefixes.contains($0.key) }.keys)
        objcClassOwnedPrefixesCache = result
        return result
    }

    func isSelfOwnedObjCTypeName(_ typeName: String) -> Bool {
        guard !defaultModule.hasPrefix("_") else { return false }
        guard modules[defaultModule]?.nestedTypes[typeName] == nil else { return false }
        return Parser.ownedTypePrefixes(forModule: defaultModule).contains { $0.count >= 2 && typeName.hasPrefix($0) }
            || objcClassOwnedPrefixes().contains { typeName.hasPrefix($0) }
            || isDeclaredInOwnHeaders(typeName)
    }

    // Scans `@interface`/`@protocol` declarations in addition to C typedefs/enums so we don't
    // shadow a real public ObjC class/protocol from an imported SDK framework.
    static func scanAllHeaderDeclaredObjCAndCTypes(inFramework framework: String) -> Set<String> {
        var result = scanHeaderDeclaredTypes(inFramework: framework)
        let headersDir = "\(ConfigManager.sdkRoot)/System/Library/Frameworks/\(framework).framework/Headers"
        guard let en = FileManager.default.enumerator(atPath: headersDir) else { return result }
        let objcRegex = try? NSRegularExpression(pattern: #"^\s*@(?:interface|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#, options: [.anchorsMatchLines])
        for case let rel as String in en where rel.hasSuffix(".h") {
            guard let text = try? String(contentsOfFile: "\(headersDir)/\(rel)", encoding: .utf8) else { continue }
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            if let objcRegex {
                for m in objcRegex.matches(in: text, range: nsRange) {
                    if let r = Range(m.range(at: 1), in: text) { result.insert(String(text[r])) }
                }
            }
        }
        return result
    }

    private var externalPublicHeaderTypesCache: Set<String>?
    private var externalOwnedPrefixesCache: Set<String>?
    private var cloudKitHeaderTypesCache: Set<String>?
    private var intentsHeaderTypesCache: Set<String>?
    private var coreTextAndTelephonyHeaderTypesCache: Set<String>?
    private var nsPublicHeaderTypesCache: Set<String>?
    private func getIntentsPublicHeaderTypes() -> Set<String> {
        if let cached = intentsHeaderTypesCache { return cached }
        let types = Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "Intents")
        intentsHeaderTypesCache = types
        return types
    }
    private func isUnresolvedPrivateIntentsType(_ name: String) -> Bool {
        name.hasPrefix("IN") &&
        defaultModule != "Intents" &&
        modules[defaultModule]?.nestedTypes[name] == nil &&
        !getFrameworkPubliclyVisibleTypes(module: "Intents").contains(name) &&
        !getIntentsPublicHeaderTypes().contains(name)
    }
    private func isUnresolvablePrivateClangType(_ typeName: String) -> Bool {
        guard typeName.first?.isUppercase == true else { return false }
        guard modules[defaultModule]?.nestedTypes[typeName] == nil else { return false }
        guard !systemTypes.contains(typeName) else { return false }
        var protectedPrefixes = [
            "CG", "CF", "CV", "CM", "Sec", "SP", "AV", "CA", "CI", "CL", "UI",
            "MT", "MTL", "MPS", "MDL", "OS_", "UAF",
            "LA", "NL", "VN", "AC", "HK", "PH", "SCN", "SK", "AU", "IN", "MTR", "PK", "CS", "MK", "IOHID", "ML"
        ]
        if hasPublicSDKInterface(module: "RunningBoardServices") {
            protectedPrefixes.append("RBS")
        }
        if protectedPrefixes.contains(where: { typeName.hasPrefix($0) }) { return false }
        if typeName.hasPrefix("NS") {
            if nsPublicHeaderTypesCache == nil {
                var types = Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "Foundation")
                for fw in [
                    "AppKit", "CoreData", "FileProvider", "QuartzCore", "AVFoundation",
                    "WebKit", "PDFKit", "MapKit", "EventKit", "Contacts", "CloudKit",
                    "CoreText", "NotificationCenter", "UserNotifications", "UniformTypeIdentifiers"
                ] {
                    types.formUnion(Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: fw))
                }
                nsPublicHeaderTypesCache = types
            }
            if nsPublicHeaderTypesCache?.contains(typeName) == true { return false }
        }
        if typeName.hasPrefix("CK") {
            if cloudKitHeaderTypesCache == nil {
                cloudKitHeaderTypesCache = Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "CloudKit")
            }
            if cloudKitHeaderTypesCache?.contains(typeName) == true { return false }
        }
        if typeName.hasPrefix("CT") {
            if coreTextAndTelephonyHeaderTypesCache == nil {
                var types = Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "CoreText")
                types.formUnion(Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "CoreTelephony"))
                coreTextAndTelephonyHeaderTypesCache = types
            }
            if coreTextAndTelephonyHeaderTypesCache?.contains(typeName) == true { return false }
        }
        let externalModules = referencedModules.union(discoveredNamespaces).filter {
            $0 != defaultModule && !["Foundation", "Swift", "__C"].contains($0)
        }
        if externalOwnedPrefixesCache == nil {
            var prefixes = Set<String>()
            for refMod in externalModules {
                for p in Parser.ownedTypePrefixes(forModule: refMod) where p.count >= 2 {
                    prefixes.insert(p)
                }
            }
            if defaultModule.hasPrefix("_") {
                for p in Parser.ownedTypePrefixes(forModule: defaultModule) where p.count >= 2 {
                    prefixes.insert(p)
                }
            }
            externalOwnedPrefixesCache = prefixes
        }
        if externalOwnedPrefixesCache?.contains(where: { typeName.hasPrefix($0) }) == true {
            return false
        }
        if externalPublicHeaderTypesCache == nil {
            var all = Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "Foundation")
            for refMod in externalModules {
                all.formUnion(Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: refMod))
                all.formUnion(getFrameworkDefinedTypes(module: refMod))
            }
            if defaultModule.hasPrefix("_"), let owner = defaultModule.split(separator: "_").first.map(String.init), !owner.isEmpty {
                all.formUnion(Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: owner))
                all.formUnion(getFrameworkDefinedTypes(module: owner))
            }
            externalPublicHeaderTypesCache = all
        }
        return externalPublicHeaderTypesCache?.contains(typeName) != true
    }

    // A type that carries the owning framework's prefix but is declared NOWHERE in that framework
    // (no header, .tbd entry or .swiftinterface mentions it) is a private type seen only inside a
    // signature -- e.g. LocalAuthentication's LAAuthenticator, referenced by
    // _LocalAuthentication_SwiftUI. Only then is it safe to stub despite a blanket
    // isTypeDefinedInFramework answer for system modules like Foundation.
    private var undeclaredOwnerTypeCache: [String: Bool] = [:]
    func isUndeclaredOwnerPrefixedType(_ typeName: String) -> Bool {
        if let cached = undeclaredOwnerTypeCache[typeName] { return cached }
        // A type the framework itself declares natively (a node in defaultModule, e.g. HealthKit's
        // HKWorkoutMetricsDelegate, which postProcess declares) must not also get a stub.
        if modules[defaultModule]?.nestedTypes[typeName] != nil {
            undeclaredOwnerTypeCache[typeName] = false
            return false
        }
        var result = false
        let owner = defaultModule.split(separator: "_").first.map(String.init) ?? defaultModule
        if Parser.ownedTypePrefixes(forModule: defaultModule).contains(where: { $0.count >= 2 && typeName.hasPrefix($0) }) {
            let dir = "\(ConfigManager.sdkRoot)/System/Library/Frameworks/\(owner).framework"
            var found = false
            if let en = FileManager.default.enumerator(atPath: dir) {
                for case let rel as String in en where rel.hasSuffix(".h") || rel.hasSuffix(".tbd") || rel.hasSuffix(".swiftinterface") {
                    if let text = try? String(contentsOfFile: "\(dir)/\(rel)", encoding: .utf8), text.containsWord(typeName) {
                        found = true
                        break
                    }
                }
            }
            // ...and imported through ClangImporter (seen as "__C.<name>" in a demangled symbol),
            // which excludes native Swift types the generator declares itself later (HealthKit's
            // HKWorkoutMetricsDelegate is demangled under HealthKit, not __C).
            result = !found && clangReferencedTypeNames.contains(typeName)
        }
        undeclaredOwnerTypeCache[typeName] = result
        return result
    }

    func isTypeDefinedInFramework(module: String, typeName: String) -> Bool {
        if module == "Swift" || module == "__C" {
            return systemTypes.contains(typeName)
        }
        let systemModules: Set<String> = [
            "Swift", "Foundation", "ObjectiveC", "Dispatch", 
            "Metal", "IOSurface", "CoreGraphics", "CoreVideo", 
            "CoreImage", "CoreML", "UniformTypeIdentifiers"
        ]
        if systemModules.contains(module) {
            return true
        }
        return getFrameworkDefinedTypes(module: module).contains(typeName)
    }

    private final class MissingSPITypeNode {
        var children: [String: MissingSPITypeNode] = [:]
        var arity: Int = 0
        var isProtocol: Bool = false
    }

    private func rewriteMissingPublicModuleSPITypes(in output: inout String, definedTypes: inout Set<String>, candidateModules: [String]) {
        let excludedModules: Set<String> = [
            "Swift", "Foundation", "ObjectiveC", "Dispatch", "os",
            "simd", "Darwin", "C", "__C", "CoreFoundation"
        ]
        var checkMods = Set(candidateModules)
        checkMods.formUnion(referencedModules)
        checkMods.formUnion(discoveredNamespaces)
        let targetMods = checkMods.filter { mod in
            mod != defaultModule &&
            !excludedModules.contains(mod) &&
            isModuleAvailable(mod) &&
            modules[defaultModule]?.nestedTypes[mod] == nil &&
            hasPublicSDKInterface(module: mod)
        }.sorted()
        guard !targetMods.isEmpty else { return }

        let escapedMods = targetMods.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        let pattern = #"\b("# + escapedMods + #")\.([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return }
        let declHeadRegex = try? NSRegularExpression(
            pattern: #"^\s*(?:public\s+|open\s+|final\s+|indirect\s+|@\w+(?:\([^)]*\))?\s+)*(?:struct|class|enum|actor|protocol)\b[^{]*?:\s*([^{]+)"#,
            options: []
        )

        var roots: [String: (mod: String, topType: String, node: MissingSPITypeNode)] = [:]
        let lines = output.components(separatedBy: "\n")
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("import ") || trimmed.hasPrefix("@_exported import ") {
                continue
            }
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            var confSpan: NSRange? = nil
            if let dm = declHeadRegex?.firstMatch(in: line, options: [], range: fullRange), dm.numberOfRanges > 1 {
                confSpan = dm.range(at: 1)
            }
            let whereRange = nsLine.range(of: " where ")
            let braceRange = whereRange.location != NSNotFound
                ? nsLine.range(of: "{", options: [], range: NSRange(location: whereRange.location, length: nsLine.length - whereRange.location))
                : NSRange(location: NSNotFound, length: 0)

            for m in regex.matches(in: line, options: [], range: fullRange) {
                let mod = nsLine.substring(with: m.range(at: 1))
                let pathStr = nsLine.substring(with: m.range(at: 2))
                var segments = pathStr.components(separatedBy: ".")
                while segments.count > 1, let last = segments.last, ["Type", "Protocol", "self"].contains(last) {
                    segments.removeLast()
                }
                guard let topType = segments.first, !topType.isEmpty else { continue }
                guard topType.first?.isUppercase == true || topType.hasPrefix("_") else { continue }
                guard modules[defaultModule]?.nestedTypes[topType] == nil else { continue }
                let visibleTypes = getFrameworkPubliclyVisibleTypes(module: mod)
                if visibleTypes.contains(topType) {
                    let lastSeg = segments.last ?? ""
                    let escapedLast = NSRegularExpression.escapedPattern(for: lastSeg)
                    let declaredLocally = segments.count > 1 && output.range(of: "\\b(?:struct|enum|class)\\s+\(escapedLast)(?![A-Za-z0-9_])", options: .regularExpression) != nil
                    if segments.count <= 1 || declaredLocally || segments.dropFirst().allSatisfy({ visibleTypes.contains($0) }) {
                        continue
                    }
                    let firstMissingIdx = segments.indices.dropFirst().first(where: { !visibleTypes.contains(segments[$0]) }) ?? (segments.count - 1)
                    let rootSegments = Array(segments[...firstMissingIdx])
                    let childSegments = Array(segments[(firstMissingIdx + 1)...])
                    let dottedNested = rootSegments.joined(separator: ".")
                    let flatNested = "\(mod)_\(rootSegments.joined(separator: "_"))"
                    let entry = roots[flatNested] ?? (mod: mod, topType: dottedNested, node: MissingSPITypeNode())
                    roots[flatNested] = entry
                    var curr = entry.node
                    for seg in childSegments {
                        if let existing = curr.children[seg] {
                            curr = existing
                        } else {
                            let next = MissingSPITypeNode()
                            curr.children[seg] = next
                            curr = next
                        }
                    }
                    let prefixStr = nsLine.substring(to: m.range.location)
                    if prefixStr.range(of: #"(?:\b(?:any|some)\s+|&\s*)$"#, options: .regularExpression) != nil ||
                       discoveredProtocols.contains("\(mod).\(pathStr)") {
                        curr.isProtocol = true
                    }
                    continue
                }

                // Count generic arity if followed by <...>
                var arity = 0
                var afterIdx = line.index(line.startIndex, offsetBy: m.range(at: 2).location + m.range(at: 2).length)
                while afterIdx < line.endIndex && (line[afterIdx] == " " || line[afterIdx] == "\t") {
                    afterIdx = line.index(after: afterIdx)
                }
                if afterIdx < line.endIndex && line[afterIdx] == "<" {
                    var depthAngle = 0
                    var depthParen = 0
                    var depthBracket = 0
                    var count = 1
                    var scan = afterIdx
                    while scan < line.endIndex {
                        let ch = line[scan]
                        if ch == "<" { depthAngle += 1 }
                        else if ch == ">" {
                            depthAngle -= 1
                            if depthAngle == 0 { arity = count; break }
                        } else if ch == "(" { depthParen += 1 }
                        else if ch == ")" && depthParen > 0 { depthParen -= 1 }
                        else if ch == "[" { depthBracket += 1 }
                        else if ch == "]" && depthBracket > 0 { depthBracket -= 1 }
                        else if ch == "," && depthAngle == 1 && depthParen == 0 && depthBracket == 0 {
                            count += 1
                        }
                        scan = line.index(after: scan)
                    }
                }

                // Protocol context check
                let prefixStr = nsLine.substring(to: m.range.location)
                var isProto = prefixStr.range(of: #"(?:\b(?:any|some)\s+|&\s*)$"#, options: .regularExpression) != nil
                if !isProto, let cs = confSpan, m.range.location >= cs.location && m.range.location < cs.location + cs.length {
                    isProto = true
                }
                if !isProto && whereRange.location != NSNotFound {
                    let endW = braceRange.location != NSNotFound ? braceRange.location : nsLine.length
                    if m.range.location > whereRange.location && m.range.location < endW {
                        let between = nsLine.substring(with: NSRange(location: whereRange.location, length: m.range.location - whereRange.location))
                        if let lastColon = between.lastIndex(of: ":") {
                            if let lastComma = between.lastIndex(of: ",") {
                                if lastColon > lastComma { isProto = true }
                            } else {
                                isProto = true
                            }
                        }
                    }
                }
                if !isProto && discoveredProtocols.contains("\(mod).\(pathStr)") {
                    isProto = true
                }

                let flattenedRoot = "\(mod)_\(topType)"
                let rootEntry = roots[flattenedRoot] ?? (mod: mod, topType: topType, node: MissingSPITypeNode())
                roots[flattenedRoot] = rootEntry

                var curr = rootEntry.node
                for seg in segments.dropFirst() {
                    if let existing = curr.children[seg] {
                        curr = existing
                    } else {
                        let next = MissingSPITypeNode()
                        curr.children[seg] = next
                        curr = next
                    }
                }
                if arity > curr.arity { curr.arity = arity }
                if isProto { curr.isProtocol = true }
            }
        }

        guard !roots.isEmpty else { return }

        func renderNode(name: String, node: MissingSPITypeNode, indent: String) -> [String] {
            if node.isProtocol && node.children.isEmpty && node.arity == 0 {
                return ["\(indent)public protocol \(name) {}"]
            }
            var gp = ""
            if node.arity > 0 {
                let params = (0..<node.arity).map { "T\($0)" }.joined(separator: ", ")
                gp = "<\(params)>"
            }
            let declHead = (node.isProtocol && node.arity > 0)
                ? "open class \(name)\(gp): @unchecked Sendable"
                : "public struct \(name)\(gp): Hashable, Codable, Sendable"
            if node.children.isEmpty {
                return ["\(indent)\(declHead) {}"]
            }
            var result = ["\(indent)\(declHead) {"]
            for childName in node.children.keys.sorted() {
                if let childNode = node.children[childName] {
                    result.append(contentsOf: renderNode(name: childName, node: childNode, indent: indent + "    "))
                }
            }
            result.append("\(indent)}")
            return result
        }

        var extraDecls = ""
        for flattenedRoot in roots.keys.sorted() {
            guard let entry = roots[flattenedRoot] else { continue }
            // Prune any nested child names that are already declared inside `extension \(flattenedRoot)` blocks
            if !entry.node.children.isEmpty {
                let extPrefix1 = "extension \(flattenedRoot)"
                let extPrefix2 = "extension \(entry.mod).\(entry.topType)"
                let outLines = output.components(separatedBy: "\n")
                var inTargetExt = false
                var extDepth = 0
                let nestedDeclRegex = try? NSRegularExpression(
                    pattern: #"\b(?:struct|enum|class|actor|protocol|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#,
                    options: []
                )
                for line in outLines {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if !inTargetExt {
                        let matchedPrefix = [extPrefix1, extPrefix2].first { p in
                            trimmed.hasPrefix(p) && (trimmed.dropFirst(p.count).first == " " || trimmed.dropFirst(p.count).first == "{" || trimmed.dropFirst(p.count).first == ":")
                        }
                        if matchedPrefix != nil {
                            inTargetExt = true
                            extDepth = 0
                        }
                    }
                    if inTargetExt {
                        if let m = nestedDeclRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: (trimmed as NSString).length)),
                           let r = Range(m.range(at: 1), in: trimmed) {
                            entry.node.children.removeValue(forKey: String(trimmed[r]))
                        }
                        for ch in trimmed {
                            if ch == "{" { extDepth += 1 }
                            else if ch == "}" {
                                extDepth -= 1
                                if extDepth <= 0 { inTargetExt = false; break }
                            }
                        }
                    }
                }
            }
            let rendered = renderNode(name: flattenedRoot, node: entry.node, indent: "").joined(separator: "\n")
            if definedTypes.contains(flattenedRoot) {
                if entry.node.children.isEmpty && entry.node.isProtocol && entry.node.arity == 0 {
                    output = output.replacingOccurrences(
                        of: "public struct \(flattenedRoot): Hashable, Codable, Sendable {}",
                        with: "public protocol \(flattenedRoot) {}"
                    )
                } else if !entry.node.children.isEmpty || entry.node.arity > 0 {
                    let emptyLinePat = "(?m)^(?:public struct|open class) \(NSRegularExpression.escapedPattern(for: flattenedRoot))(?:<[^>]+>)?: (?:Hashable, Codable, Sendable|@unchecked Sendable) \\{\\}$"
                    if let emptyRegex = try? NSRegularExpression(pattern: emptyLinePat, options: []) {
                        let nsOut = output as NSString
                        output = emptyRegex.stringByReplacingMatches(
                            in: output,
                            options: [],
                            range: NSRange(location: 0, length: nsOut.length),
                            withTemplate: NSRegularExpression.escapedTemplate(for: rendered)
                        )
                    }
                }
            } else {
                definedTypes.insert(flattenedRoot)
                extraDecls += rendered + "\n"
            }
        }

        // Rewrite `Mod.TopType` -> `Mod_TopType` on non-comment, non-import lines
        var rewrittenLines = output.components(separatedBy: "\n")
        for (idx, line) in rewrittenLines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("import ") || trimmed.hasPrefix("@_exported import ") {
                continue
            }
            var updated = line
            for flattenedRoot in roots.keys.sorted() {
                guard let entry = roots[flattenedRoot] else { continue }
                let pat = "(?<![A-Za-z0-9_])\(NSRegularExpression.escapedPattern(for: entry.mod))\\.\(NSRegularExpression.escapedPattern(for: entry.topType))(?![A-Za-z0-9_])"
                if let repRegex = try? NSRegularExpression(pattern: pat, options: []) {
                    let nsUpdated = updated as NSString
                    updated = repRegex.stringByReplacingMatches(
                        in: updated,
                        options: [],
                        range: NSRange(location: 0, length: nsUpdated.length),
                        withTemplate: flattenedRoot
                    )
                }
            }
            rewrittenLines[idx] = updated
        }
        output = rewrittenLines.joined(separator: "\n")
        if !extraDecls.isEmpty {
            output += "\n" + extraDecls
        }
        // If bare `TopType` (e.g. `FigCFTypeRepresentable` after `CoreMedia.` was stripped by
        // `simplifyType`) is still referenced in `output` without a module prefix and is not
        // defined anywhere in `output`, expose a bare alias to `Mod_TopType`.
        let allDefinedNow = output.scanFrameworkDefinedTypes()
        var bareAliases = ""
        for flattenedRoot in roots.keys.sorted() {
            guard let entry = roots[flattenedRoot] else { continue }
            let bare = entry.topType
            guard !allDefinedNow.contains(bare), !definedTypes.contains(bare) else { continue }
            let barePat = "(?<![A-Za-z0-9_.])\(NSRegularExpression.escapedPattern(for: bare))(?![A-Za-z0-9_])"
            if output.range(of: barePat, options: .regularExpression) != nil {
                definedTypes.insert(bare)
                bareAliases += "public typealias \(bare) = \(flattenedRoot)\n"
            }
        }
        if !bareAliases.isEmpty {
            output += "\n" + bareAliases
        }
    }

    func applyTypeFixups() {
        // Deferred Hashable/Codable/Sendable fallback: only apply to nodes that were seen via a
        // bare "nominal type descriptor for X" symbol AND still have zero real conformances
        // after all symbols were parsed. Applying this unconditionally at parse time (the old
        // behavior) injected these conformances onto every struct/enum regardless of its real
        // ABI conformances — e.g. TipKit.TipView only conforms to SwiftUI.View in reality, but
        // got Codable/Hashable/Sendable added anyway, producing invalid Decodable-conformance
        // codegen ("crosses into main actor-isolated code").
        for node in needsDefaultConformanceFallback.values {
            if node.conformances.isEmpty {
                node.conformances.insert("Hashable")
                node.conformances.insert("Codable")
                node.conformances.insert("Sendable")
            }
        }

        if defaultModule == "MetricKit" {
            if let node = modules["MetricKit"]?.nestedTypes["AveragePixelLuminance"] {
                node.baseClass = "Foundation.Dimension"
            }
            // HitchTimeRatio is a Foundation.Dimension subclass in the real module (per the
            // real .swiftinterface), same as AveragePixelLuminance/SignalBars — the ABI alone
            // (no NSObject-vs-Dimension distinction visible from symbols) makes the generator
            // default it to a plain NSObject/NSCoding subclass instead.
            if let node = modules["MetricKit"]?.nestedTypes["HitchTimeRatio"] {
                node.baseClass = "Foundation.Dimension"
            }
        }

        if defaultModule == "Network" {
            if let node = modules["Network"]?.nestedTypes["ActorSystemError"] {
                node.conformances.remove("Distributed.DistributedActorSystemError")
                node.conformances.remove("DistributedActorSystemError")
            }
        }

        if defaultModule == "CryptoKit" {
            // CorecryptoSupportedNISTCurve/CorecryptoSupportedMLKEMKEM are internal-only
            // conformances (present as ABI witness-table symbols in the TBD, but never declared
            // in the real public .swiftinterface) whose associated-type requirements (H,
            // curveType, publicKeyType, etc.) can't be satisfied from public API alone. Must be
            // removed here (before inheritProtocolMembers runs) rather than via a later
            // postProcess string replace on the declaration line — inheritProtocolMembers would
            // otherwise still copy the stripped protocol's own requirements (e.g.
            // `createPublicKey(...) -> Self.publicKeyType`) onto these types as real members.
            // These are demangled as "any CorecryptoSupportedNISTCurve"/"any
            // CorecryptoSupportedMLKEMKEM" (existential form), not the bare protocol name, so
            // filter by substring rather than exact Set.remove.
            for curveName in ["P256", "P384", "P521"] {
                if let node = modules["CryptoKit"]?.nestedTypes[curveName] {
                    node.conformances = node.conformances.filter { !$0.contains("CorecryptoSupportedNISTCurve") }
                }
            }
            for kemName in ["MLKEM1024", "MLKEM768"] {
                if let node = modules["CryptoKit"]?.nestedTypes[kemName] {
                    node.conformances = node.conformances.filter { !$0.contains("CorecryptoSupportedMLKEMKEM") }
                }
            }
        }

        if defaultModule == "ModelCatalog" {
            // Every hardcoded type name below except VisionModelBase/CatalogService (each
            // flagged with its own STATUS comment) was re-confirmed present in the current SDK's
            // ModelCatalog.tbd -- see TODO.md's "Hardcoded Code Cleanup Candidates" #1 for the
            // full per-type verification.
            // Fix VisionModelBase
            // STATUS (checked against the current SDK's ModelCatalog.tbd, see TODO.md's
            // "Hardcoded Code Cleanup Candidates" #1): this type no longer appears anywhere in
            // the .tbd at all -- likely renamed or removed upstream since this fixup was
            // written. The `if let` guard means this is already a harmless no-op today, not a
            // live bug; left in place rather than removed in case an older SDK checkout still
            // has this type under this exact name.
            if let node = modules["ModelCatalog"]?.nestedTypes["VisionModelBase"] {
                node.members["id"] = .property(name: "id", type: "String", isReadOnly: true, isStatic: false)
                node.members["inferenceProviders"] = .property(name: "inferenceProviders", type: "Set<InferenceProvider>", isReadOnly: true, isStatic: false)
                node.members["cost"] = .property(name: "cost", type: "CostProfile", isReadOnly: true, isStatic: false)
                node.members["executionContexts"] = .property(name: "executionContexts", type: "Set<ExecutionContext>", isReadOnly: false, isStatic: false)
            }
            // Fix VoicesOverridesBase
            if let node = modules["ModelCatalog"]?.nestedTypes["VoicesOverridesBase"] {
                node.members["id"] = .property(name: "id", type: "String", isReadOnly: true, isStatic: false)
                node.members["inferenceProviders"] = .property(name: "inferenceProviders", type: "Set<InferenceProvider>", isReadOnly: true, isStatic: false)
                node.members["cost"] = .property(name: "cost", type: "CostProfile", isReadOnly: true, isStatic: false)
                node.members["executionContexts"] = .property(name: "executionContexts", type: "Set<ExecutionContext>", isReadOnly: false, isStatic: false)
            }
            // Fix AssetBackedVoicesOverridesBase
            if let node = modules["ModelCatalog"]?.nestedTypes["AssetBackedVoicesOverridesBase"] {
                node.members["id"] = .property(name: "id", type: "String", isReadOnly: true, isStatic: false)
                node.members["inferenceProviders"] = .property(name: "inferenceProviders", type: "Set<InferenceProvider>", isReadOnly: true, isStatic: false)
                node.members["cost"] = .property(name: "cost", type: "CostProfile", isReadOnly: true, isStatic: false)
                node.members["executionContexts"] = .property(name: "executionContexts", type: "Set<ExecutionContext>", isReadOnly: false, isStatic: false)
            }
            // Fix XPCServiceClientConnection
            if let node = modules["ModelCatalog"]?.nestedTypes["XPCServiceClientConnection"] {
                node.members["typealias Service"] = .associatedType("public typealias Service = A")
                node.members["callAsyncSignature"] = .method(name: "call", signature: "call<GenericA>(_ arg1: (Any, (Optional<GenericA>, Optional<Error>) -> ()) -> ()) async throws -> GenericA", isStatic: false)
            }
            // Fix BidirectionalXPCServiceClientConnection
            if let node = modules["ModelCatalog"]?.nestedTypes["BidirectionalXPCServiceClientConnection"] {
                node.members["typealias LocalService"] = .associatedType("public typealias LocalService = A")
                node.members["typealias RemoteService"] = .associatedType("public typealias RemoteService = B")
            }
            // Fix CatalogService
            // STATUS: same as VisionModelBase above -- absent from the current SDK's
            // ModelCatalog.tbd entirely, already a harmless no-op, left in place for older SDKs.
            if let node = modules["ModelCatalog"]?.nestedTypes["CatalogService"] {
                node.members["typealias Interface"] = .associatedType("public typealias Interface = Any")
                node.members["customize"] = .method(name: "customize", signature: "customize(serverInterface: NSXPCInterface) -> ()", isStatic: true)
            }
            // Fix LLMAdapterBase
            if let node = modules["ModelCatalog"]?.nestedTypes["LLMAdapterBase"] {
                node.members["dependencies"] = .property(name: "dependencies", type: "Array<any ManagedResource>", isReadOnly: true, isStatic: false)
                node.members["runtimeInformation"] = .property(name: "runtimeInformation", type: "Array<ManagedRuntimeInformation>", isReadOnly: true, isStatic: false)
            }
            // Fix LLMModelBase
            if let node = modules["ModelCatalog"]?.nestedTypes["LLMModelBase"] {
                node.members["dependencies"] = .property(name: "dependencies", type: "Array<any ManagedResource>", isReadOnly: true, isStatic: false)
                node.members["runtimeInformation"] = .property(name: "runtimeInformation", type: "Array<ManagedRuntimeInformation>", isReadOnly: true, isStatic: false)
            }
        }

        if defaultModule == "Network" {
            // Fix Network MultiplexingDatagramPath
            if let node = modules["Network"]?.nestedTypes["MultiplexingDatagramPath"] {
                node.members["typealias LowerProtocol"] = .associatedType("public typealias LowerProtocol = OutboundDatagramLinkage")
                node.members["attachLowerProtocol"] = .method(name: "attachLowerProtocol", signature: "attachLowerProtocol(_ arg1: ProtocolInstanceReference, remote: Endpoint?, local: Endpoint?, parameters: Parameters?, path: PathProperties?) throws(NetworkError) -> ()", isStatic: false)
                node.members["handleNetworkProtocolEvent"] = .method(name: "handleNetworkProtocolEvent", signature: "handleNetworkProtocolEvent(_ arg1: ProtocolInstanceReference, event: NetworkProtocolEvent) -> ()", isStatic: false)
                node.members["handleDisconnectedEvent"] = .method(name: "handleDisconnectedEvent", signature: "handleDisconnectedEvent(_ arg1: ProtocolInstanceReference, error: NetworkError?) -> ()", isStatic: false)
                node.members["handleConnectedEvent"] = .method(name: "handleConnectedEvent", signature: "handleConnectedEvent(_ arg1: ProtocolInstanceReference) -> ()", isStatic: false)
            }
        }

        
        // Auto-detect NSObject subclasses: any class with an init(coder: NSCoder) member is an
        // NSObject subclass conforming to NSCoding. Mark them so Model.swift emits the correct
        // `open class X: NSObject, NSCoding` declaration with `required init?(coder:)`.
        // This is essential because library-evolution mode only generates dispatch thunks (Tj)
        // for `open` classes, and NSCoding requires the `required` designation.
        func markNSObjectSubclasses(node: TypeNode) {
            if node.kind == "class" && (node.baseClass == nil || node.baseClass == "NSObject") {
                let hasCoderInit = node.members.values.contains {
                    if case .initializer(let s) = $0, (s.contains("init(coder:") || s.contains("init?(coder:")) { return true }
                    return false
                }
                if node.baseClass == nil && hasCoderInit {
                    node.baseClass = "NSObject"
                    node.conformances.insert("NSCoding")
                    // Ensure the coder init uses the required init?(coder:) form
                    // Remove plain init(coder:) and let Model.swift emit the required form
                    let keysToRemove = node.members.keys.filter {
                        if case .initializer(let s) = node.members[$0]!, (s.contains("init(coder:") || s.contains("init?(coder:")) { return true }
                        return false
                    }
                    for k in keysToRemove { node.members.removeValue(forKey: k) }
                } else if node.name != "NSManagedObject" && defaultModule != "CoreData" {
                    let isManagedObjectSubclass = node.members.values.contains { member in
                        switch member {
                        case .initializer(let s):
                            return s.contains("init(entity:") && s.contains("insertInto:")
                        case .method(let name, let sig, _):
                            return name == "fetchRequest" && sig.contains("NSFetchRequest<")
                        default:
                            return false
                        }
                    }
                    if isManagedObjectSubclass {
                        node.baseClass = "NSManagedObject"
                    }
                }
            }
            for nested in node.nestedTypes.values {
                markNSObjectSubclasses(node: nested)
            }
        }
        for module in modules.values {
            for type in module.nestedTypes.values {
                markNSObjectSubclasses(node: type)
            }
        }
        
        // Automatically inherit protocol members for conforming concrete types if they are missing
        func findTypeNode(byName name: String) -> TypeNode? {
            var cleanName = name.trimmingCharacters(in: .whitespaces)
            if cleanName.hasPrefix("any ") {
                cleanName = String(cleanName.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            } else if cleanName.hasPrefix("some ") {
                cleanName = String(cleanName.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            }
            if let dotIdx = cleanName.firstIndex(of: ".") {
                let modPart = String(cleanName[..<dotIdx])
                let rest = String(cleanName[cleanName.index(after: dotIdx)...])
                if let modNode = modules[modPart] {
                    if let direct = modNode.nestedTypes[rest] {
                        return direct
                    }
                    var curr: TypeNode? = modNode
                    for seg in rest.components(separatedBy: ".") {
                        curr = curr?.nestedTypes[seg]
                        if curr == nil { break }
                    }
                    if let found = curr {
                        return found
                    }
                } else if let defaultMod = modules[defaultModule] {
                    var curr: TypeNode? = defaultMod
                    for seg in cleanName.components(separatedBy: ".") {
                        curr = curr?.nestedTypes[seg]
                        if curr == nil { break }
                    }
                    if let found = curr {
                        return found
                    }
                }
            }
            let shortName = cleanName.splitOnChar(".").last ?? cleanName
            if let defaultNode = modules[defaultModule]?.nestedTypes[shortName] {
                return defaultNode
            }
            var fallback: TypeNode? = nil
            for module in modules.values {
                if let node = module.nestedTypes[shortName] {
                    if node.kind == "protocol" {
                        return node
                    }
                    if fallback == nil {
                        fallback = node
                    }
                }
            }
            return fallback
        }

        func inheritProtocolMembers(node: TypeNode) {
            func baseMemberName(_ name: String) -> String {
                name.split(separator: "<", maxSplits: 1).first.map(String.init) ?? name
            }
            func initLabelKey(_ sig: String) -> String {
                guard let openP = sig.firstIndex(of: "("),
                      let closeP = sig.lastIndex(of: ")") else { return "init()" }
                let inner = sig[sig.index(after: openP)..<closeP]
                if inner.trimmingCharacters(in: .whitespaces).isEmpty { return "init()" }
                var labels = [String]()
                var depth = 0
                var current = ""
                for ch in inner {
                    if ch == "(" || ch == "<" || ch == "[" { depth += 1; current.append(ch) }
                    else if ch == ")" || ch == ">" || ch == "]" { depth -= 1; current.append(ch) }
                    else if ch == "," && depth == 0 {
                        labels.append(current)
                        current = ""
                    } else {
                        current.append(ch)
                    }
                }
                if !current.isEmpty { labels.append(current) }
                let labelNames = labels.map { part -> String in
                    let trimmed = part.trimmingCharacters(in: .whitespaces)
                    if let colon = trimmed.firstIndex(of: ":") {
                        let lhs = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
                        return lhs.split(separator: " ").first.map(String.init) ?? "_"
                    }
                    return "_"
                }
                return "init(\(labelNames.map { "\($0):" }.joined()))"
            }
            if node.kind == "struct" || node.kind == "enum" || (node.kind == "class" && !node.isObjcBridged) {
                let superNode = node.baseClass.flatMap { findTypeNode(byName: $0) }
                for conf in node.conformances {
                    if let superNode = superNode, superNode.hasConformance(conf) {
                        continue
                    }
                    if let protoNode = findTypeNode(byName: conf), protoNode.kind == "protocol" {
                        for (memberKey, memberVal) in protoNode.members {
                            let nameToCheck: String
                            var isInitReq = false
                            var initKey = ""
                            switch memberVal {
                            case .property(let n, _, _, _):
                                nameToCheck = n
                            case .method(let n, let sig, _):
                                let hasProtocolSelf = sig.contains("Self") || sig.contains("A.") || sig.range(of: #"(?<![A-Za-z0-9_])A(?![A-Za-z0-9_])"#, options: .regularExpression) != nil
                                if node.kind == "class" && !(protoNode.conformances.isEmpty && !hasProtocolSelf) { continue }
                                nameToCheck = n
                            case .initializer(let sig):
                                if node.kind == "class" { continue }
                                isInitReq = true
                                initKey = initLabelKey(sig)
                                nameToCheck = initKey
                            default:
                                continue
                            }
                            let baseNameToCheck = baseMemberName(nameToCheck)
                            
                            var hasMember = false
                            for existingVal in node.members.values {
                                switch existingVal {
                                case .property(let n, _, _, _):
                                    if !isInitReq && baseMemberName(n) == baseNameToCheck { hasMember = true }
                                case .method(let n, _, _):
                                    if !isInitReq && baseMemberName(n) == baseNameToCheck { hasMember = true }
                                case .initializer(let sig):
                                    if isInitReq && initLabelKey(sig) == initKey { hasMember = true }
                                default:
                                    break
                                }
                            }
                            for existingVal in node.extensionMembers.values {
                                switch existingVal {
                                case .property(let n, _, _, _):
                                    if !isInitReq && baseMemberName(n) == baseNameToCheck { hasMember = true }
                                case .method(let n, _, _):
                                    if !isInitReq && baseMemberName(n) == baseNameToCheck { hasMember = true }
                                case .initializer(let sig):
                                    if isInitReq && initLabelKey(sig) == initKey { hasMember = true }
                                default:
                                    break
                                }
                            }
                            
                            let methodLabelKey: (String, String) -> String = { mName, sig in
                                let bName = baseMemberName(mName)
                                guard let openP = sig.firstIndex(of: "("),
                                      let closeP = sig.lastIndex(of: ")"), openP < closeP else { return "\(bName)()" }
                                let inner = sig[sig.index(after: openP)..<closeP]
                                if inner.trimmingCharacters(in: .whitespaces).isEmpty { return "\(bName)()" }
                                var labels = [String]()
                                var depth = 0
                                var current = ""
                                for ch in inner {
                                    if ch == "(" || ch == "<" || ch == "[" { depth += 1; current.append(ch) }
                                    else if ch == ")" || ch == ">" || ch == "]" { depth -= 1; current.append(ch) }
                                    else if ch == "," && depth == 0 {
                                        labels.append(current)
                                        current = ""
                                    } else {
                                        current.append(ch)
                                    }
                                }
                                if !current.isEmpty { labels.append(current) }
                                let labelNames = labels.map { part -> String in
                                    let trimmed = part.trimmingCharacters(in: .whitespaces)
                                    if let colon = trimmed.firstIndex(of: ":") {
                                        let lhs = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
                                        return lhs.split(separator: " ").first.map(String.init) ?? "_"
                                    }
                                    return "_"
                                }
                                return "\(bName)(\(labelNames.map { "\($0):" }.joined()))"
                            }
                            let reqMethodKey: String = {
                                if case .method(let mn, let ms, _) = memberVal {
                                    return methodLabelKey(mn, ms)
                                }
                                return ""
                            }()
                            let protoHasDefaultImpl = protoNode.extensionMembers.values.contains { extVal in
                                switch extVal {
                                case .property(let en, _, _, _): return !isInitReq && baseMemberName(en) == baseNameToCheck
                                case .method(let en, _, _): return !isInitReq && baseMemberName(en) == baseNameToCheck
                                case .initializer(let sig): return isInitReq && initLabelKey(sig) == initKey
                                default: return false
                                }
                            }
                            let protoHasConstrainedDefaultImpl = protoNode.constrainedExtensions.values.contains { extContainer in
                                extContainer.values.contains { extVal in
                                    switch extVal {
                                    case .property(let en, _, _, _): return !isInitReq && baseMemberName(en) == baseNameToCheck
                                    case .method(let en, let esig, _): return !isInitReq && !reqMethodKey.isEmpty && methodLabelKey(en, esig) == reqMethodKey
                                    case .initializer(let sig): return isInitReq && initLabelKey(sig) == initKey
                                    default: return false
                                    }
                                }
                            }
                            let sigText: String
                            switch memberVal {
                            case .property(_, let pt, _, _): sigText = pt
                            case .method(_, let ms, _): sigText = ms
                            case .initializer(let sig): sigText = sig
                            default: sigText = ""
                            }
                            if protoHasConstrainedDefaultImpl && (sigText.contains("A.") || sigText.contains("Self.")) {
                                continue
                            }
                            let hasBareA = sigText.range(of: #"\bA\b"#, options: .regularExpression) != nil
                            let protoHasAssocTypes = protoNode.members.values.contains {
                                if case .associatedType = $0 { return true }
                                return false
                            }
                            let allowPlainMissing = !protoHasDefaultImpl && !hasBareA && !protoHasAssocTypes
                            let isSatisfied = node.satisfiedRequirementNames.contains(nameToCheck) ||
                                              node.satisfiedRequirementNames.contains(baseNameToCheck)
                            if !hasMember && (!isSatisfied || allowPlainMissing) {
                                // The demangler encodes a protocol requirement's implicit `Self`
                                // generic parameter as a bare placeholder ("A") when the
                                // protocol itself isn't generic (e.g. Charts.ChartContent's
                                // `_makeChartContent(content: _GraphValue<Self>, ...)` demangles
                                // with "Self" replaced by "A"). That's fine inside the protocol's
                                // own declaration (where "A" IS in scope, standing for Self), but
                                // copying the raw signature verbatim onto a non-generic
                                // conforming struct/enum leaves "A" referring to nothing.
                                // Scoped to Charts only: a blanket "any bare A means Self"
                                // substitution is unsound in general — some protocols
                                // legitimately use "A" as an associated-type placeholder in a
                                // requirement copied verbatim (e.g. ModelCatalog's
                                // AssetBackedResource.CatalogAssetType), and rewriting those to
                                // the conforming type's name breaks their real semantics.
                                var resolvedVal = memberVal
                                let nodeEnclosing = node.getEnclosingPath()
                                let nodeRelativeName = nodeEnclosing.isEmpty ? node.name : nodeEnclosing + "." + node.name
                                let nodeIsGeneric = node.isGeneric || discoveredGenerics[defaultModule + "." + nodeRelativeName] != nil || discoveredGenerics[nodeRelativeName] != nil
                                if defaultModule == "Charts" || (!nodeIsGeneric && (!protoHasAssocTypes || !sigText.contains("A."))) {
                                    let protoEnclosing = protoNode.getEnclosingPath()
                                    let protoRelativeName = protoEnclosing.isEmpty ? protoNode.name : protoEnclosing + "." + protoNode.name
                                    let protoIsGeneric = discoveredGenerics[defaultModule + "." + protoRelativeName] != nil || discoveredGenerics[protoRelativeName] != nil
                                    if !protoIsGeneric {
                                        let selfName = node.name
                                        switch memberVal {
                                        case .method(let n, let sig, let isStatic):
                                            resolvedVal = .method(name: n, signature: sig.replaceWord("A", with: selfName), isStatic: isStatic)
                                        case .property(let n, let t, let isReadOnly, let isStatic):
                                            resolvedVal = .property(name: n, type: t.replaceWord("A", with: selfName), isReadOnly: isReadOnly, isStatic: isStatic)
                                        default:
                                            break
                                        }
                                    }
                                }
                                node.members[memberKey] = resolvedVal
                            }
                        }
                    }
                }
            }
            for child in node.nestedTypes.values {
                inheritProtocolMembers(node: child)
            }
        }

        for module in modules.values {
            for type in module.nestedTypes.values {
                inheritProtocolMembers(node: type)
            }
        }

        // If a concrete non-ABI local class without a superclass appears in Set<T> or [T : ...],
        // synthesize Hashable conformance (e.g. RealityKit's stubbed Entity).
        if let defaultModNode = modules[defaultModule] {
            var allModSigs = [String]()
            func collectAllSigs(from node: TypeNode) {
                for m in node.members.values {
                    switch m {
                    case .initializer(let s): allModSigs.append(s)
                    case .method(_, let s, _): allModSigs.append(s)
                    case .property(_, let ty, _, _): allModSigs.append(ty)
                    default: break
                    }
                }
                for m in node.extensionMembers.values {
                    switch m {
                    case .initializer(let s): allModSigs.append(s)
                    case .method(_, let s, _): allModSigs.append(s)
                    case .property(_, let ty, _, _): allModSigs.append(ty)
                    default: break
                    }
                }
                for child in node.nestedTypes.values { collectAllSigs(from: child) }
            }
            for t in defaultModNode.nestedTypes.values { collectAllSigs(from: t) }
            let joinedSigs = allModSigs.joined(separator: "\n")
            for node in defaultModNode.nestedTypes.values {
                let nominalDesc = "_$s\(defaultModule.count)\(defaultModule)\(node.name.count)\(node.name)CMn"
                if node.kind == "class" && !tbdSymbols.contains(nominalDesc) && !node.isObjcBridged && node.baseClass == nil && !node.conformances.contains("Hashable") {
                    let escName = NSRegularExpression.escapedPattern(for: node.name)
                    if joinedSigs.range(of: "Set<(?:[A-Za-z_][A-Za-z0-9_]*\\.)?\(escName)>|\\[(?:[A-Za-z_][A-Za-z0-9_]*\\.)?\(escName)\\s*:", options: .regularExpression) != nil {
                        node.conformances.insert("Hashable")
                        conformancesFromTBDByType[node.name, default: []].append("\(node.name):Hashable")
                    }
                }
            }
        }

        if let defaultModNode = modules[defaultModule] {
            for type in defaultModNode.nestedTypes.values where type.hasConformance("NSViewRepresentable") || type.hasConformance("SwiftUI.NSViewRepresentable") {
                for m in type.members.values {
                    if case .method(let mn, let ms, false) = m, mn == "makeNSView",
                       let ar = ms.range(of: "->", options: .backwards) {
                        var retType = String(ms[ar.upperBound...]).trimmingCharacters(in: .whitespaces)
                        if retType.hasPrefix("\(defaultModule).") {
                            retType = String(retType.dropFirst(defaultModule.count + 1))
                        }
                        if let retNode = defaultModNode.nestedTypes[retType],
                           retNode.kind == "class",
                           !retNode.isObjcBridged,
                           retNode.baseClass == nil || retNode.baseClass == "NSObject" {
                            retNode.baseClass = "NSView"
                            retNode.conformances.remove("NSCoding")
                            retNode.conformances.remove("Foundation.NSCoding")
                        }
                    }
                }
            }
        }

        // Automatically set OptionSet conforming types to struct
        func fixOptionSets(node: TypeNode) {
            if node.hasConformance("OptionSet") || node.hasConformance("SetAlgebra") {
                node.kind = "struct"
            }
            for nested in node.nestedTypes.values {
                fixOptionSets(node: nested)
            }
        }
        for module in modules.values {
            for type in module.nestedTypes.values {
                fixOptionSets(node: type)
            }
        }

        // Any local type used as the Success parameter of `Task<T, ...>` must conform to
        // `Sendable` under Swift 6; add `@unchecked Sendable` if missing.
        if let defaultModNode = modules[defaultModule] {
            var allSigs = [String]()
            func collectMemberSigs(node: TypeNode) {
                for m in node.members.values {
                    switch m {
                    case .method(_, let sig, _): allSigs.append(sig)
                    case .property(_, let t, _, _): allSigs.append(t)
                    case .initializer(let sig): allSigs.append(sig)
                    default: break
                    }
                }
                for m in node.extensionMembers.values {
                    switch m {
                    case .method(_, let sig, _): allSigs.append(sig)
                    case .property(_, let t, _, _): allSigs.append(t)
                    case .initializer(let sig): allSigs.append(sig)
                    default: break
                    }
                }
                for (_, extMap) in node.constrainedExtensions {
                    for m in extMap.values {
                        switch m {
                        case .method(_, let sig, _): allSigs.append(sig)
                        case .property(_, let t, _, _): allSigs.append(t)
                        case .initializer(let sig): allSigs.append(sig)
                        default: break
                        }
                    }
                }
                for child in node.nestedTypes.values {
                    collectMemberSigs(node: child)
                }
            }
            for type in defaultModNode.nestedTypes.values {
                collectMemberSigs(node: type)
            }

            if let taskRegex = try? NSRegularExpression(pattern: #"(?:_Concurrency\.)?Task<([^,>]+),"#, options: []) {
                for sig in allSigs where sig.contains("Task<") {
                    let nsSig = sig as NSString
                    for m in taskRegex.matches(in: sig, options: [], range: NSRange(location: 0, length: nsSig.length)) {
                        var successPath = nsSig.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                        if successPath.hasPrefix("\(defaultModule).") {
                            successPath = String(successPath.dropFirst(defaultModule.count + 1))
                        }
                        if successPath.contains("<") {
                            successPath = String(successPath[..<successPath.firstIndex(of: "<")!])
                        }
                        let segments = successPath.components(separatedBy: ".")
                        var curr: TypeNode? = defaultModNode
                        for seg in segments {
                            curr = curr?.nestedTypes[seg]
                        }
                        if let targetNode = curr, targetNode !== defaultModNode, targetNode.kind != "protocol" {
                            if !targetNode.hasConformance("Sendable") &&
                               !targetNode.hasConformance("@unchecked Sendable") &&
                               !targetNode.hasConformance("Swift.Sendable") {
                                targetNode.conformances.insert("@unchecked Sendable")
                            }
                        }
                    }
                }
            }

            // Infer `~Escapable` (and `~Copyable` for mutable spans) on structs/enums that store
            // `Span`/`MutableSpan`/`RawSpan`/`MutableRawSpan`, stripping Codable/Hashable/Equatable.
            func inferEscapability(node: TypeNode) {
                if node.kind == "struct" || node.kind == "enum" {
                    var payloadOrStoredTypes = [String]()
                    for m in node.members.values {
                        switch m {
                        case .enumCase(_, let payload, _):
                            if let p = payload { payloadOrStoredTypes.append(p) }
                        case .property(let n, let t, _, false):
                            if node.storedMembers.contains(n) { payloadOrStoredTypes.append(t) }
                        default:
                            break
                        }
                    }
                    let joined = payloadOrStoredTypes.joined(separator: "\n")
                    let hasNonEscapable = joined.range(of: #"\b(?:Span|MutableSpan)<|\b(?:RawSpan|MutableRawSpan)\b"#, options: .regularExpression) != nil
                    if hasNonEscapable {
                        node.conformances.insert("~Escapable")
                        if joined.range(of: #"\bMutableSpan<|\bMutableRawSpan\b"#, options: .regularExpression) != nil {
                            node.conformances.insert("~Copyable")
                        }
                        for drop in ["Codable", "Decodable", "Encodable", "Hashable", "Equatable"] {
                            node.conformances.remove(drop)
                        }
                    }
                }
                for child in node.nestedTypes.values {
                    inferEscapability(node: child)
                }
            }
            for type in defaultModNode.nestedTypes.values {
                inferEscapability(node: type)
            }
        }
    }

    // Marks node and its nested types isGeneric based on discoveredGenerics (populated by
    // precompute() from real generic-type-application usages seen anywhere in this module's
    // symbols). Uses defaultModule as one of its two lookup key forms, so the caller must have
    // defaultModule already pointing at the module `node` actually belongs to.
    func resolvedRelativePath(for node: TypeNode) -> String {
        let enclosing = node.getEnclosingPath()
        let relativeName = enclosing.isEmpty ? node.name : enclosing + "." + node.name
        let parts = relativeName.components(separatedBy: ".")
        if let first = parts.first, let extInfo = stdlibTypeExtensions[first] {
            let expandedHead = "\(extInfo.stdlibType).\(extInfo.displayName)"
            return parts.count == 1 ? expandedHead : expandedHead + "." + parts.dropFirst().joined(separator: ".")
        }
        return relativeName
    }

    func allMovedFromModules() -> [String] {
        var result = Set<String>()
        for mod in modules.values {
            for type in mod.nestedTypes.values {
                if let moved = type.movedFromModule {
                    result.insert(moved)
                }
            }
        }
        return result.sorted()
    }

    func markGenericRecursive(node: TypeNode) {
        let enclosing = node.getEnclosingPath()
        let relativeName = enclosing.isEmpty ? node.name : enclosing + "." + node.name
        let fullPath1 = defaultModule + "." + relativeName
        let fullPath2 = relativeName
        let resolvedPath = resolvedRelativePath(for: node)
        // scanGenericTypeApplications() stops its name-backtrack at a `>` boundary, so a chained
        // application like "GenerativeStream<A>.Iterator<A1>" only ever records the bare nested
        // name ("Iterator"), never the qualified "GenerativeStream.Iterator" path. Fall back to
        // discoveredNestedGenericPairs (precompute()'s exact "Outer.Inner" pair scan) for nested
        // types so real independent generic-ness on a nested type isn't lost. This is precise —
        // keyed on the EXACT immediate-parent-plus-self pair, not just node.name — so it can't
        // collide with an unrelated type elsewhere sharing the same short name (e.g. HealthKit
        // has both a genuinely non-generic HKAnchoredObjectQueryDescriptor.Result and some other
        // unrelated *.Result<T> elsewhere; a bare "Result" lookup can't tell them apart, but the
        // pair key "HKAnchoredObjectQueryDescriptor.Result" can).
        let pairKey = "\(node.parent?.name ?? "").\(node.name)"
        let pairMatch = !enclosing.isEmpty && discoveredNestedGenericPairs[pairKey] != nil
        let origModMatch: Bool = {
            if let origMod = node.effectiveMovedFromModule() {
                if discoveredGenerics[origMod + "." + relativeName] != nil ||
                   discoveredGenerics[origMod + "." + resolvedPath] != nil {
                    return true
                }
            }
            for om in allMovedFromModules() {
                if discoveredGenerics[om + "." + relativeName] != nil ||
                   discoveredGenerics[om + "." + resolvedPath] != nil {
                    return true
                }
            }
            return false
        }()
        if discoveredGenerics[fullPath1] != nil || discoveredGenerics[fullPath2] != nil ||
           discoveredGenerics[resolvedPath] != nil || discoveredGenerics[defaultModule + "." + resolvedPath] != nil ||
           origModMatch || pairMatch {
             if !node.name.hasPrefix("JSON") {
                  node.isGeneric = true
             }
        }
        for nested in node.nestedTypes.values {
            markGenericRecursive(node: nested)
        }
    }

    private func materializeReferencedDefaultModuleProtocols() {
        guard !defaultModule.isEmpty, let modNode = modules[defaultModule] else { return }
        let sortedPaths = referencedDefaultModuleProtocolPaths.sorted {
            if $0.count != $1.count { return $0.count < $1.count }
            return $0.joined(separator: ".") < $1.joined(separator: ".")
        }
        for path in sortedPaths {
            guard let leaf = path.last, !leaf.isEmpty else { continue }
            if systemTypes.contains(leaf) || leaf == defaultModule || leaf.count == 1 { continue }
            if path.count == 1 && stdlibTypeExtensions[leaf] != nil { continue }
            var parent: TypeNode = modNode
            var missingAncestor = false
            for seg in path.dropLast() {
                if let next = parent.nestedTypes[seg] {
                    parent = next
                } else {
                    missingAncestor = true
                    break
                }
            }
            if missingAncestor { continue }
            if parent.nestedTypes[leaf] != nil { continue }
            if path.count > 1 {
                if parent.kind == "protocol" || parent.isGeneric || parent.getGenericCount(parser: self) > 0 || parent.isObjcBridged {
                    continue
                }
                let hasSameNameMember = parent.members.values.contains {
                    switch $0 {
                    case .property(let n, _, _, _): return n == leaf
                    case .method(let n, _, _): return n == leaf
                    default: return false
                    }
                } || parent.extensionMembers.values.contains {
                    switch $0 {
                    case .property(let n, _, _, _): return n == leaf
                    case .method(let n, _, _): return n == leaf
                    default: return false
                    }
                }
                if hasSameNameMember { continue }
            }
            let protoNode = TypeNode(name: leaf)
            protoNode.kind = "protocol"
            protoNode.parent = (path.count > 1 ? parent : nil)
            parent.nestedTypes[leaf] = protoNode
        }
    }

    func generateAll() -> String {
        materializeReferencedDefaultModuleProtocols()
        applyTypeFixups()

        // systemTypes is defined as class member

        if ConfigManager.verbose { fputs("discoveredProtocols: \(discoveredProtocols)\n", stderr) }
        // Set all referenced but undefined types to struct
        func defaultUnknownTypes(node: TypeNode) {
            if node.kind == "unknown" {
                node.kind = "struct"
                discoveredConcreteTypes.insert(node.name)
            }
            for nested in node.nestedTypes.values {
                defaultUnknownTypes(node: nested)
            }
        }
        for module in modules.values {
            for type in module.nestedTypes.values {
                defaultUnknownTypes(node: type)
            }
        }

        let shimHeader = ""
        var output = shimHeader
        var definedTypes = Set<String>()

        let sortedModuleNames = modules.keys.sorted()
        
        // Phase 0.5: Emit types real ABI proves moved wholesale into defaultModule via
        // @_originallyDefinedIn (movedFromModule, set by discoverNominalTypes) — before Phase 1
        // so these render as defaultModule's OWN top-level declarations under their real bare
        // name (not the "OtherModule_Name" flattened form dependency types normally get), each
        // tagged with the matching attribute so the compiled symbol still mangles under its
        // original (pre-move) module, matching the real target's own ABI exactly. Must happen
        // before Phase 1's per-module `isModuleAvailable` skip below, since these types live
        // under their ORIGINAL module's TypeNode (e.g. modules["TokenGeneration"]), which Phase
        // 1 otherwise skips entirely for a module that isn't defaultModule and IS available.
        // Collected so a reference ANYWHERE else in this same output (e.g. a defaultModule-
        // native type like PromptModule's own "case fullAttention([TokenGeneration.Prompt.
        // RenderedPromptFragment])") can also be stripped of its now-stale pre-move qualifier --
        // see the global sweep after Phase 4 below. Only the exact "OrigModule.TypeName" pairs
        // that actually moved are stripped, never the whole module prefix blanket, so an
        // unrelated, still-real OrigModule.OtherType reference elsewhere is untouched.
        var movedQualifiersToStrip = Set<String>()
        for moduleName in sortedModuleNames {
            guard let module = modules[moduleName] else { continue }
            let movedTypes = module.nestedTypes.values.filter { $0.movedFromModule != nil }.sorted(by: { $0.name < $1.name })
            if movedTypes.isEmpty { continue }
            for type in movedTypes {
                markGenericRecursive(node: type)
            }
            for type in movedTypes {
                let flattenedName = "\(moduleName)_\(type.name)"
                definedTypes.insert(flattenedName)
                let savedDefaultModule = defaultModule
                defaultModule = moduleName
                var body = type.generateCode(indent: "", parser: self)
                if let origModule = type.movedFromModule {
                    if isModuleAvailable(origModule) {
                        for mt in movedTypes.sorted(by: { $0.name.count > $1.name.count }) {
                            let pat = "(?<![A-Za-z0-9_.])\(NSRegularExpression.escapedPattern(for: origModule))\\.\(NSRegularExpression.escapedPattern(for: mt.name))(?![A-Za-z0-9_])"
                            if let reg = try? NSRegularExpression(pattern: pat, options: []) {
                                let nsBody = body as NSString
                                body = reg.stringByReplacingMatches(in: body, options: [], range: NSRange(location: 0, length: nsBody.length), withTemplate: mt.name)
                            }
                        }
                    } else {
                        body = body.replacingOccurrences(of: "\(origModule).", with: "")
                    }
                }
                defaultModule = savedDefaultModule
                guard let origModule = type.movedFromModule else { continue }
                movedQualifiersToStrip.insert("\(origModule).\(type.name)")
                output += "@available(macOS 10.15, iOS 13.0, watchOS 6.0, tvOS 13.0, *)\n"
                output += "@_originallyDefinedIn(module: \"\(origModule)\", macOS 10.15)\n"
                output += body + "\n\n"
            }
        }

        // Phase 1: Generate type/class/enum declarations
        for moduleName in sortedModuleNames {
            if moduleName != defaultModule && ["Swift", "Foundation", "ObjectiveC", "__C"].contains(moduleName) { continue }
            if moduleName != defaultModule && isModuleAvailable(moduleName) {
                continue
            }
            guard let module = modules[moduleName] else { continue }
            
            for type in module.nestedTypes.values {
                markGenericRecursive(node: type)
            }
            
            let sortedTypes = module.nestedTypes.values.sorted(by: { $0.name < $1.name })
            for type in sortedTypes {
                if moduleName == "__C" && systemTypes.contains(type.name) {
                    continue
                }
                let flattenedName = "\(moduleName)_\(type.name)"
                if definedTypes.contains(flattenedName) { continue }
                
                definedTypes.insert(flattenedName)
                let actualName = (moduleName == defaultModule) ? type.name : flattenedName
                if moduleName == defaultModule, let extInfo = stdlibTypeExtensions[type.name] {
                    // Qualify with the extended type's own module (e.g. "TokenGeneration.Prompt"
                    // vs "PromptKit.Prompt") so extending two same-named types from different
                    // modules doesn't produce an ambiguous bare "extension Prompt {". "__C" isn't
                    // a real importable module though (see the "__C." stripping convention in
                    // simplifyType) — an ObjC-bridged type like HKAttachment becomes directly
                    // visible under its bare name, so qualifying with "__C." here would produce
                    // "cannot find type '__C' in scope". A THIRD case: the extended type itself
                    // moved wholesale into defaultModule via @_originallyDefinedIn (Stage F's
                    // movedFromModule) -- e.g. TokenGeneration.Prompt now lives as
                    // defaultModule's own bare "Prompt", so "extension TokenGeneration.Prompt"
                    // would reference a module (TokenGeneration) that no longer declares it,
                    // failing "'RenderedPromptFragment' is not a member type of struct
                    // 'defaultModule.Prompt'" wherever some OTHER real member elsewhere still
                    // references it as "TokenGeneration.Prompt.RenderedPromptFragment" (its
                    // stored signature text was qualified against the type's pre-move home).
                    let extendedTypeMoved = findTypeNode(module: extInfo.module, path: [extInfo.stdlibType])?.movedFromModule != nil
                    let extPrefix = (extInfo.module == "__C" || extendedTypeMoved) ? "" : "\(extInfo.module)."
                    output += "extension \(extPrefix)\(extInfo.stdlibType) {\n"
                    // Replace any bare outer generic-param placeholders (A, B, C…) with Any.
                    // These come from the enclosing stdlib type's own type params (e.g. Optional<Wrapped>
                    // or Result<Success, Failure>), which are not in scope inside the inner struct.
                    var body = type.generateCode(indent: "    ", nameOverride: extInfo.displayName, parser: self)
                    func hasAnyGeneric(_ n: TypeNode) -> Bool {
                        n.isGeneric || n.nestedTypes.values.contains(where: hasAnyGeneric)
                    }
                    let genericStdlibContainers: Set<String> = [
                        "Optional", "Result", "Array", "ArraySlice", "ContiguousArray",
                        "Dictionary", "Set", "Range", "ClosedRange", "Slice"
                    ]
                    if extInfo.module != "__C" && genericStdlibContainers.contains(extInfo.stdlibType) && !hasAnyGeneric(type) {
                        let replacementForB = (extInfo.stdlibType == "Result") ? "any Swift.Error" : "Any"
                        body = body.replacingOccurrences(of: "typealias A =", with: "typealias ___TYPEALIAS_A___ =")
                        body = body.replaceWord("A", with: "Any", allowPrecededByDot: false, allowFollowedByDot: false)
                        body = body.replacingOccurrences(of: "typealias ___TYPEALIAS_A___ =", with: "typealias A =")
                        body = body.replaceWord("B", with: replacementForB, allowPrecededByDot: false, allowFollowedByDot: false)
                        for bare in ["C", "D"] {
                            body = body.replaceWord(bare, with: "Any", allowPrecededByDot: false, allowFollowedByDot: false)
                        }
                    }
                    output += body + "\n"
                    output += "}\n\n"
                } else {
                    output += type.generateCode(indent: "", nameOverride: actualName, parser: self) + "\n\n"
                }
            }
        }

        // Generate top-level (global) members of the default module
        if let defaultModNode = modules[defaultModule] {
            let sortedMembers = defaultModNode.members.values.sorted(by: { 
                switch ($0, $1) {
                case (.property(let n1, _, _, _), .property(let n2, _, _, _)): return n1 < n2
                case (.method(let n1, _, _), .method(let n2, _, _)): return n1 < n2
                default: return false
                }
            })
            for member in sortedMembers {
                switch member {
                case .method(_, let sig, _):
                    var cleanedSig = sig.replacingOccurrences(of: " infix", with: "")
                    // `prefix`/`postfix` are real declaration-site keywords Swift requires on
                    // a unary operator function (e.g. `prefix func -(_: Duration) -> Duration`
                    // for negation) — unlike `infix`, which needs no keyword since it's the
                    // default. Demangled text carries " prefix(...)"/" postfix(...)" as part of
                    // the function name/signature text, not as a separate declaration modifier,
                    // so it must be extracted and re-emitted as a `public prefix func .../public
                    // postfix func ...` declaration instead of being silently dropped (dropping
                    // it produces "prefix unary operator missing 'prefix' modifier").
                    var operatorModifier = ""
                    if cleanedSig.contains(" prefix(") {
                        cleanedSig = cleanedSig.replacingOccurrences(of: " prefix(", with: "(")
                        operatorModifier = "prefix "
                    } else if cleanedSig.contains(" prefix<") {
                        cleanedSig = cleanedSig.replacingOccurrences(of: " prefix<", with: "<")
                        operatorModifier = "prefix "
                    } else if cleanedSig.contains(" postfix(") {
                        cleanedSig = cleanedSig.replacingOccurrences(of: " postfix(", with: "(")
                        operatorModifier = "postfix "
                    } else if cleanedSig.contains(" postfix<") {
                        cleanedSig = cleanedSig.replacingOccurrences(of: " postfix<", with: "<")
                        operatorModifier = "postfix "
                    }
                    cleanedSig = cleanedSig.replaceGenericPlaceholderPathsWithAny()
                    cleanedSig = Parser.fixUnnamedParameters(cleanedSig)
                    var returnType = "Void"
                    if let arrowRange = Parser.topLevelArrowRange(in: cleanedSig) {
                        returnType = String(cleanedSig[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    }
                    let defaultVal = TypeNode.defaultReturnValue(for: returnType)
                    let body = defaultVal.isEmpty ? "{}" : "{ return \(defaultVal) }"
                    let finalBody = defaultVal == "fatalError()" ? "{ fatalError() }" : body
                    output += "public \(operatorModifier)func \(cleanedSig) \(finalBody)\n\n"
                    
                case .property(let n, let t, let isReadOnly, _):
                    if defaultModNode.nestedTypes[n] != nil { continue }
                    var cleanT = t.replaceGenericPlaceholderPathsWithAny()
                    if let brace = cleanT.firstIndex(of: "{") {
                        cleanT = String(cleanT[..<brace]).trimmingCharacters(in: .whitespaces)
                    }
                    cleanT = cleanT.replacingOccurrences(of: "}", with: "")
                    
                    let defaultVal = TypeNode.defaultReturnValue(for: cleanT)
                    let getter = defaultVal == "fatalError()" ? "{ fatalError() }" : (defaultVal.isEmpty ? "{}" : "{ return \(defaultVal) }")
                    let suffix = isReadOnly ? "{ get \(getter) }" : "{ get \(getter) set {} }"
                    output += "public var \(n): \(cleanT) \(suffix)\n\n"
                    
                default:
                    break
                }
            }
        }
        
        // Phase 2: Generate type extensions
        for moduleName in sortedModuleNames {
            guard let module = modules[moduleName] else { continue }
            // Skip system/standard modules and non-default modules without extension members.
            // Exception: external private framework modules that have extension members added
            // by the current defaultModule (e.g. toAIR* properties on IPL enums).
            let systemAndStandardModules: Set<String> = [
                "Swift", "Foundation", "ObjectiveC", "XPC", "UnifiedAssetFramework", "__C",
                "CoreAI", "Dispatch", "os", "Metal", "CoreGraphics", "CoreVideo", "IOSurface",
                "MetricKit", "Combine", "Synchronization", "CoreMedia"
            ]
            // Constrained extensions (e.g. "extension Dictionary where Key == OS, Value ==
            // SemanticVersion") on a stdlib/system type are always safe to emit even though the
            // module itself is in the skip set above — the "could be a protocol" risk that
            // motivated skipping these modules doesn't apply to well-known stdlib structs/enums
            // like Swift.Dictionary.
            let hasConstrainedExtensions = module.nestedTypes.values.contains { !$0.constrainedExtensions.isEmpty }
            let allowOverlayCConformances = moduleName == "__C" && ["CoreGraphics", "CoreMedia"].contains(defaultModule) &&
                module.nestedTypes.values.contains { !$0.conformances.isEmpty || !$0.extensionMembers.isEmpty }
            let isStaticReadOnlyProperty: (MemberKind) -> Bool = { member in
                if case .property(_, _, let isReadOnly, let isStatic) = member {
                    return isReadOnly && isStatic
                }
                return false
            }
            let allowFoundationCocoaErrorCode = moduleName == "Foundation" && defaultModule != "Foundation" &&
                (module.nestedTypes["CocoaError"]?.nestedTypes["Code"]?.extensionMembers.values.contains(where: isStaticReadOnlyProperty) ?? false)
            let allowOsLogger = moduleName == "os" && defaultModule != "os" &&
                (module.nestedTypes["Logger"]?.extensionMembers.values.contains(where: isStaticReadOnlyProperty) ?? false)
            if systemAndStandardModules.contains(moduleName) && !hasConstrainedExtensions && !allowOverlayCConformances && !allowFoundationCocoaErrorCode && !allowOsLogger { continue }
            // For external available modules, only emit extensions when they contain read-only
            // computed properties (toX converters) — not operators or methods, which can fail
            // when the external type turns out to be a protocol — UNLESS the type's real kind
            // is already known (struct/class/enum), in which case that risk doesn't apply (see
            // the matching, more detailed comment on the per-type check below).
            let swiftUIModifierProtocols: Set<String> = ["View", "WidgetConfiguration", "ControlWidgetConfiguration"]
            let isSwiftUIModifierProto: (TypeNode) -> Bool = { node in
                moduleName == "SwiftUI" && swiftUIModifierProtocols.contains(node.name)
            }
            let swiftUIValueStructs: Set<String> = ["EnvironmentValues", "Transaction", "FocusedValues"]
            let isSwiftUIValueStruct: (TypeNode) -> Bool = { node in
                moduleName == "SwiftUI" && swiftUIValueStructs.contains(node.name)
            }
            let isPlainMethod: (MemberKind) -> Bool = { member in
                if case .method(let name, _, _) = member,
                   let first = name.first,
                   (first.isLetter || first == "_"),
                   !name.hasPrefix("__") {
                    return true
                }
                return false
            }
            let hasReadOnlyPropertyExtensions = module.nestedTypes.values.contains { node in
                node.kind == "struct" || node.kind == "class" || node.kind == "enum" ||
                node.extensionMembers.values.contains {
                    if case .property(_, _, let isReadOnly, _) = $0 { return isReadOnly }
                    return false
                } ||
                (isSwiftUIModifierProto(node) && node.extensionMembers.values.contains(where: isPlainMethod)) ||
                (isSwiftUIValueStruct(node) && node.extensionMembers.values.contains {
                    if case .property = $0 { return true }
                    return false
                }) ||
                (moduleName == "Foundation" && node.name == "CocoaError" &&
                    (node.nestedTypes["Code"]?.extensionMembers.values.contains(where: isStaticReadOnlyProperty) ?? false)) ||
                (moduleName == "os" && node.name == "Logger" &&
                    node.extensionMembers.values.contains(where: isStaticReadOnlyProperty))
            }
            let hasMovedTypes = module.nestedTypes.values.contains { $0.movedFromModule != nil }
            if moduleName != defaultModule && isModuleAvailable(moduleName) && !hasReadOnlyPropertyExtensions && !hasConstrainedExtensions && !hasMovedTypes {
                continue
            }
            let isExternalAvailable = moduleName != defaultModule && isModuleAvailable(moduleName)
            let sortedTypes = module.nestedTypes.values.sorted(by: { $0.name < $1.name })
            for type in sortedTypes {
                if systemAndStandardModules.contains(moduleName) && !hasConstrainedExtensions && !allowOverlayCConformances {
                    let isAllowedType = (moduleName == "Foundation" && type.name == "CocoaError") ||
                                        (moduleName == "os" && type.name == "Logger")
                    if !isAllowedType { continue }
                }
                let isScopedCocoaError = moduleName == "Foundation" && type.name == "CocoaError" && defaultModule != "Foundation"
                var hasNestedCocoaErrorCodeExt = false
                if isScopedCocoaError, let codeNode = type.nestedTypes["Code"] {
                    codeNode.extensionMembers = codeNode.extensionMembers.filter { isStaticReadOnlyProperty($0.value) }
                    hasNestedCocoaErrorCodeExt = !codeNode.extensionMembers.isEmpty
                }
                let isScopedOsLogger = moduleName == "os" && type.name == "Logger" && defaultModule != "os"
                if isScopedOsLogger {
                    type.extensionMembers = type.extensionMembers.filter { isStaticReadOnlyProperty($0.value) }
                }
                // For external available modules, only emit types that have read-only property
                // extensions — UNLESS the type's real kind has already been discovered
                // (struct/class/enum, from parsing the dependency module's own ABI symbols, as
                // happens for an explicitly declared dependency like CoreAIRuntime for
                // CoreAIDelegates). The read-only-property-only restriction guards against
                // emitting operators/methods/inits when the external type's kind is unknown to
                // us and could turn out to be a protocol, where those forms don't compile — see
                // commit 24a767e — but that risk doesn't apply once the kind is known.
                let kindIsKnown = type.kind == "struct" || type.kind == "class" || type.kind == "enum"
                if type.movedFromModule == nil && isExternalAvailable && !kindIsKnown && type.constrainedExtensions.isEmpty {
                    let allowMethods = isSwiftUIModifierProto(type)
                    let allowWritableProps = isSwiftUIValueStruct(type)
                    let keepMember: (MemberKind) -> Bool = { member in
                        if case .property(_, _, let isReadOnly, _) = member, (isReadOnly || allowWritableProps) { return true }
                        if allowMethods && isPlainMethod(member) { return true }
                        return false
                    }
                    let hasKept = type.extensionMembers.values.contains(where: keepMember)
                    type.extensionMembers = type.extensionMembers.filter { keepMember($0.value) }
                    if !hasKept && !hasNestedCocoaErrorCodeExt { continue }
                }
                let flattenedName = "\(moduleName)_\(type.name)"
                let hasOverlayCConfs = (moduleName == "__C") && ["CoreGraphics", "CoreMedia"].contains(defaultModule) && !type.conformances.isEmpty
                if !definedTypes.contains(flattenedName) && type.extensionMembers.isEmpty && type.constrainedExtensions.isEmpty && !hasOverlayCConfs && !hasNestedCocoaErrorCodeExt { continue }

                // Emitting "extension Module.Type" requires the module to have a real,
                // compilable .swiftinterface confirming Type actually exists there (e.g.
                // Coherence ships only a .tbd with ABI symbols, no .swiftinterface — its types
                // can't be confirmed real, and "extension Coherence.CRContext" then fails with
                // "no type named 'CRContext' in module 'Coherence'"). Skip such a module/type
                // entirely rather than guessing — UNLESS kind is confirmed from an actual ABI
                // nominal-type-descriptor/type-metadata symbol (kindConfirmedFromABI — NOT the
                // same as `kindIsKnown` above, which can also be true purely because
                // generateAll()'s later "default every still-unknown type to struct" pass ran;
                // that default alone isn't proof the type is real, e.g. a bare, genuinely
                // nonexistent reference like XPC.XPCCodableObject). A real ABI symbol is just as
                // strong a proof the type is real as a .swiftinterface declaration, and for a
                // private ABI-only framework (e.g. TokenGeneration, which ships no
                // .swiftinterface anywhere in the SDK) the isTypeDefinedInFramework check would
                // otherwise ALWAYS fail — even for types this module's own real members
                // legitimately extend — discarding real extensionMembers data and falling back
                // to an empty flattened stub in Phase 4 below.
                let hasPublicInterface = hasPublicSDKInterface(module: moduleName)
                let kindConfirmedForABIOnly = type.kindConfirmedFromABI && !hasPublicInterface
                if type.movedFromModule == nil && isExternalAvailable && moduleName != "Swift" && moduleName != "__C" &&
                   !kindConfirmedForABIOnly && !isTypeDefinedInFramework(module: moduleName, typeName: type.name) {
                    continue
                }

                let pathPrefix: String
                if type.movedFromModule != nil {
                    pathPrefix = ""
                } else if moduleName == "Swift" {
                    pathPrefix = "Swift"
                } else if moduleName == "__C" {
                    pathPrefix = ""
                } else if moduleName == defaultModule {
                    pathPrefix = ""
                } else if isModuleAvailable(moduleName) {
                    // External available module — use dot-qualified path so extensions are
                    // emitted as "extension ModuleName.TypeName { ... }"
                    pathPrefix = moduleName
                } else {
                    pathPrefix = "\(moduleName)_"
                }
                var extOutput = type.generateExtensions(defaultModule: defaultModule, parser: self, path: pathPrefix)
                if let origModule = type.movedFromModule {
                    extOutput = extOutput.replacingOccurrences(of: "\(origModule).", with: "")
                }
                output += extOutput
            }
        }

        // Phase 3: Generate namespace and convenient typealiases
        for moduleName in sortedModuleNames {
            if ["Swift", "Foundation", "ObjectiveC", "__C"].contains(moduleName) { continue }
            if moduleName != defaultModule && isModuleAvailable(moduleName) {
                continue
            }
            if moduleName == defaultModule { continue }
            
            guard let module = modules[moduleName] else { continue }
            let sortedTypes = module.nestedTypes.values.sorted(by: { $0.name < $1.name })
            if sortedTypes.isEmpty { continue }

            output += "public enum \(moduleName)_Namespace {\n"
            for type in sortedTypes {
                let flattenedName = "\(moduleName)_\(type.name)"
                if !definedTypes.contains(flattenedName) { continue }
                output += "    public typealias \(type.name) = \(flattenedName)\n"
            }
            output += "}\n\n"
            
            if !definedTypes.contains(moduleName) {
                output += "public typealias \(moduleName) = \(moduleName)_Namespace\n"
            }
            
            if moduleName == "__C" {
                for type in sortedTypes {
                    let flattenedName = "\(moduleName)_\(type.name)"
                    if !definedTypes.contains(flattenedName) { continue }
                    output += "public typealias \(type.name) = \(flattenedName)\n"
                }
            }
        }
        
        // Phase 4: Generate generic typealiases mapping flattened names to imported module types, OR stubs if missing
        for moduleName in sortedModuleNames {
            if moduleName == defaultModule { continue }
            guard let module = modules[moduleName] else { continue }
            
            if isModuleAvailable(moduleName) {
                // Types whose generic parameters have Comparable/other constraints can't be
                // aliased with <Any> — skip them entirely in Phase 4.
                let constrainedGenericTypes: Set<String> = [
                    "Range", "ClosedRange", "PartialRangeFrom", "PartialRangeThrough", "PartialRangeUpTo"
                ]
                let sortedTypes = module.nestedTypes.values.sorted(by: { $0.name < $1.name })
                for type in sortedTypes {
                    if constrainedGenericTypes.contains(type.name) { continue }
                    let flattenedName = "\(moduleName)_\(type.name)"
                    if !definedTypes.contains(flattenedName) {
                        definedTypes.insert(flattenedName)
                        let gps = genericParamsString(for: type)
                        
                        // Check if type is publicly defined in the SDK or Local framework modules
                        // HealthKit's ObjC bridge header (main.swift) declares HKDataCacheContext/
                        // HKDataCacheProviding/HKWorkoutMetricsDelegate as real @protocol
                        // declarations (they have no Swift-visible ABI symbol at all) — skip the
                        // stub-struct fallback below for them so the bridged protocol declaration
                        // is what "HKDataCacheProviding" resolves to, not a conflicting struct.
                        let hkBridgedProtocolNames: Set<String> = [
                            "HKDataCacheContext", "HKDataCacheProviding", "HKWorkoutMetricsDelegate"
                        ]
                        // A VMn/CMn/OMn-suffixed nominal-type-descriptor symbol (real ABI,
                        // kindConfirmedFromABI — NOT the same as a bare kind == struct/class/enum
                        // check, which can also be true purely from generateAll()'s later
                        // "default every still-unknown type to struct" pass and isn't proof the
                        // type is real, e.g. XPC.XPCCodableObject) is just as strong a proof the
                        // type is real as isTypeDefinedInFramework's .swiftinterface-presence
                        // check — and for a private ABI-only framework (no .swiftinterface
                        // anywhere in the SDK, e.g. TokenGeneration) that check can never
                        // succeed, permanently flattening every such type into an empty,
                        // disconnected struct instead of the correct typealias. See the matching
                        // bypass in Phase 2 above for the fuller rationale.
                        // Scoped to non-"__C" modules: __C's own isTypeDefinedInFramework path
                        // (systemTypes.contains) is a different, already-correct mechanism for
                        // ObjC-bridged types, and a handful of __C names (NSInputStream/
                        // NSOutputStream) are ABI-real but Swift-obsoleted/renamed — bypassing
                        // here would emit a bare typealias to the obsoleted name instead of the
                        // renamed one simplifyType() otherwise produces.
                        let hasPublicInterface = hasPublicSDKInterface(module: moduleName)
                        let kindIsKnownHere = moduleName != "__C" && !hasPublicInterface && type.kindConfirmedFromABI
                        if defaultModule == "HealthKit" && moduleName == "__C" && hkBridgedProtocolNames.contains(type.name) {
                            // no-op: real declaration comes from the bridge header
                        } else if kindIsKnownHere || isTypeDefinedInFramework(module: moduleName, typeName: type.name) {
                            if moduleName == "__C" || moduleName == "Translation" {
                                output += "public typealias \(flattenedName)\(gps) = \(type.name)\(gps)\n"
                            } else {
                                output += "public typealias \(flattenedName)\(gps) = \(moduleName).\(type.name)\(gps)\n"
                            }
                        } else {
                            // Leak/Missing type in dependency - generate local stub to compile
                            let escapedClangName = NSRegularExpression.escapedPattern(for: type.name)
                            let hasOwnExtension = output.contains("extension \(type.name) {") || output.contains("extension \(type.name):")
                            let isClangProtocolInOutput = moduleName == "__C" &&
                                type.nestedTypes.isEmpty &&
                                !hasOwnExtension && (
                                discoveredProtocols.contains("__C.\(type.name)") ||
                                output.range(of: "(?:&\\s*|\\b(?:any|some)\\s+)\(escapedClangName)(?![A-Za-z0-9_])", options: .regularExpression) != nil ||
                                output.range(of: "where\\b[^\\{\\n]*:\\s*\(escapedClangName)(?![A-Za-z0-9_<])", options: .regularExpression) != nil
                            )
                            let isProtoStub = (moduleName != "__C" && (type.kind == "protocol" || discoveredProtocols.contains("\(moduleName).\(type.name)"))) || isClangProtocolInOutput
                            let escapedFlat = NSRegularExpression.escapedPattern(for: flattenedName)
                            let escapedDot = NSRegularExpression.escapedPattern(for: "\(moduleName).\(type.name)")
                            if isProtoStub && gps.isEmpty {
                                if output.range(of: "(?:any|some)\\s+(?:\(escapedFlat)|\(escapedDot))<", options: .regularExpression) != nil {
                                    output += "public protocol \(flattenedName)<_StubParam> { associatedtype _StubParam = Any }\n"
                                } else {
                                    output += "public protocol \(flattenedName) {}\n"
                                }
                            } else if !gps.isEmpty && output.range(of: "where\\b[^\\{\\n]*?:\\s*(?:\(escapedFlat)|\(escapedDot))<", options: .regularExpression) != nil {
                                output += "open class \(flattenedName)\(gps): @unchecked Sendable {}\n"
                            } else {
                                output += "public struct \(flattenedName)\(gps): Hashable, Codable, Sendable {}\n"
                            }
                            // Some "__C" types (real ObjC classes/protocols with no Swift-visible
                            // declaration anywhere in the TBD — not even an objc-classes: entry,
                            // e.g. HealthKit's HKDataCacheContext/HKDataCacheProviding, only ever
                            // seen inside another symbol's signature) are referenced elsewhere in
                            // the generated code under their bare ObjC name, not the flattened
                            // "__C_Name" stub name — expose the stub under that bare name too.
                            // Scoped to defaultModule == "HealthKit" (not every undeclared "__C"
                            // type in any framework) because the bare name can otherwise collide
                            // with an unrelated real system type declared elsewhere (e.g.
                            // MetricKit references Foundation.UnitConverter, which isn't itself
                            // declared in MetricKit's own TBD and would get shadowed by a
                            // same-named stub struct here if this applied unconditionally).
                            let isUnresolvedCrossFrameworkClang =
                                (type.name.hasPrefix("PK") && defaultModule != "PencilKit" && defaultModule != "PassKit" && modules[defaultModule]?.nestedTypes[type.name] == nil && !getFrameworkPubliclyVisibleTypes(module: "PassKit").contains(type.name) && !getFrameworkPubliclyVisibleTypes(module: "PencilKit").contains(type.name)) ||
                                (type.name.hasPrefix("VN") && defaultModule != "Vision" && modules[defaultModule]?.nestedTypes[type.name] == nil && !getFrameworkPubliclyVisibleTypes(module: "Vision").contains(type.name)) ||
                                (type.name.hasPrefix("AVCF") && type.name.hasSuffix("Ref") && !getFrameworkPubliclyVisibleTypes(module: "AVFoundation").contains(type.name)) ||
                                (type.name.hasPrefix("AVPlaybackCoordinat") && !getFrameworkPubliclyVisibleTypes(module: "AVFoundation").contains(type.name)) ||
                                isUnresolvedPrivateIntentsType(type.name) ||
                                (defaultModule == "FinanceKitUI" && type.name.hasPrefix("FK") && !getFrameworkPubliclyVisibleTypes(module: "FinanceKit").contains(type.name))
                            if defaultModule == "HealthKit" && moduleName == "__C" && modules[defaultModule]?.nestedTypes[type.name] == nil {
                                output += "public typealias \(type.name)\(gps) = \(flattenedName)\(gps)\n"
                            } else if moduleName == "__C" && (isSelfOwnedObjCTypeName(type.name) || isUnresolvablePrivateClangType(type.name) || isUnresolvedCrossFrameworkClang) {
                                // Same alias for any framework's own-prefixed undeclared type
                                // (ColorSyncProfileRef, NEProviderStopReason, ...), but deferred:
                                // a hand-written ObjC bridge declaration for the same name (e.g.
                                // MPSGraphNDXRuntime) must win, and the bridge header doesn't
                                // exist yet at this point -- main() decides once it does.
                                selfOwnedAliasCandidates.append((name: type.name, flattenedName: flattenedName, gps: gps))
                            }
                            // Same root cause, different module: any framework can reference bare
                            // XPCCodableObject (Vision's Serialization.decode/encode; also seen
                            // enriching dependency stubs like ModelManagerServices), but the type
                            // doesn't exist anywhere in the real XPC module (checked its
                            // swiftinterface directly) — it's ABI-visible only inside each
                            // framework's own private declarations. Not scoped to a specific
                            // defaultModule since the type is genuinely absent from XPC everywhere.
                            if moduleName == "XPC" && type.name == "XPCCodableObject" {
                                output += "public typealias \(type.name)\(gps) = \(flattenedName)\(gps)\n"
                            }
                        }
                    }
                }
            }
        }

        for qualifier in movedQualifiersToStrip.sorted(by: { $0.count > $1.count }) {
            if let typeName = qualifier.splitOnChar(".").last {
                let pat = "(?<![A-Za-z0-9_.])\(NSRegularExpression.escapedPattern(for: qualifier))(?![A-Za-z0-9_])"
                if let reg = try? NSRegularExpression(pattern: pat, options: []) {
                    let nsOut = output as NSString
                    output = reg.stringByReplacingMatches(in: output, options: [], range: NSRange(location: 0, length: nsOut.length), withTemplate: typeName)
                }
            }
        }

        rewriteMissingPublicModuleSPITypes(in: &output, definedTypes: &definedTypes, candidateModules: sortedModuleNames)

        // Find all referenced but undefined types and generate stubs
        var stubs = ""
        var scanText = output
        if !defaultModule.isEmpty,
           let dmReg = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_.])\(NSRegularExpression.escapedPattern(for: defaultModule))\\.", options: []) {
            let nsScan = scanText as NSString
            scanText = dmReg.stringByReplacingMatches(in: scanText, options: [], range: NSRange(location: 0, length: nsScan.length), withTemplate: "")
        }
        let referenced = scanText.scanReferencedTypes()
        var referencedTypes = Set<String>()
        var protocolRefTypes = Set<String>()
        var genericCounts = [String: Int]()
        
        for item in referenced {
            referencedTypes.insert(item.typeName)
            if item.isProtocol {
                protocolRefTypes.insert(item.typeName)
            }
            if item.genericCount > 0 {
                let currentMax = genericCounts[item.typeName] ?? 0
                genericCounts[item.typeName] = max(currentMax, item.genericCount)
            }
        }
        
        // Find all defined types in output
        let allDefinedInOutput = output.scanFrameworkDefinedTypes()
        
        let sortedTypes = referencedTypes.sorted()
        let selfOwnedAliasNames = Set(selfOwnedAliasCandidates.map { $0.name })
        final class StubChildNode {
            var children: [String: StubChildNode] = [:]
        }
        func renderStubChildren(_ node: StubChildNode, indent: String) -> String {
            var res = ""
            for k in node.children.keys.sorted() {
                if let child = node.children[k] {
                    if child.children.isEmpty {
                        res += "\(indent)public struct \(k): Hashable, Codable, Sendable {}\n"
                    } else {
                        res += "\(indent)public struct \(k): Hashable, Codable, Sendable {\n"
                        res += renderStubChildren(child, indent: indent + "    ")
                        res += "\(indent)}\n"
                    }
                }
            }
            return res
        }
        for type in sortedTypes {
            if Parser.isGenericPlaceholder(type) { continue }
            if type.contains(".") { continue }
            if ["Type", "Element", "Protocol"].contains(type) { continue }
            if selfOwnedAliasNames.contains(type) { continue }
            let isUnresolvedPKOrVNClangType = modules["__C"]?.nestedTypes[type] != nil &&
                ((type.hasPrefix("PK") && defaultModule != "PencilKit" && defaultModule != "PassKit" && modules[defaultModule]?.nestedTypes[type] == nil && !getFrameworkPubliclyVisibleTypes(module: "PassKit").contains(type) && !getFrameworkPubliclyVisibleTypes(module: "PencilKit").contains(type)) ||
                 (type.hasPrefix("VN") && defaultModule != "Vision" && modules[defaultModule]?.nestedTypes[type] == nil && !getFrameworkPubliclyVisibleTypes(module: "Vision").contains(type)) ||
                 (type.hasPrefix("AVCF") && type.hasSuffix("Ref") && !getFrameworkPubliclyVisibleTypes(module: "AVFoundation").contains(type)) ||
                 (type.hasPrefix("AVPlaybackCoordinat") && !getFrameworkPubliclyVisibleTypes(module: "AVFoundation").contains(type)) ||
                 isUnresolvedPrivateIntentsType(type))
            if systemTypes.contains(type) || type == defaultModule || type == "___SHIELDED_\(defaultModule)___" || discoveredNamespaces.contains(type) || isModuleAvailable(type) || ["CatalogAssetType", "LocalService", "RemoteService", "Service", "ModelType", "TokenizerType", "Interface"].contains(type) || (modules["__C"]?.nestedTypes[type] != nil && !isUnresolvedPKOrVNClangType) { continue }
            if type.count == 1 { continue }
            if type.hasPrefix("JSON") { continue }
            
            // Check if defined
            var isDefined = allDefinedInOutput.contains(type)
            if !isDefined {
                if let node = modules[defaultModule]?.nestedTypes[type], node.isObjcBridged {
                    isDefined = true
                }
            }
            if !isDefined && !defaultModule.hasPrefix("_") && (isSelfOwnedObjCTypeName(type) || isUnresolvablePrivateClangType(type)) && clangReferencedTypeNames.contains(type) {
                selfOwnedStubCandidates.append(type)
                continue
            }
            let ownedDetailModules = SwiftInterfaceGen.implementationDetailUmbrellas
                .filter { $0.value == defaultModule }
                .map { $0.key }
            let isFromOwnedDetailModule = ownedDetailModules.contains {
                getFrameworkPubliclyVisibleTypes(module: $0).contains(type)
            }
            if !isDefined && !isFromOwnedDetailModule && !isUndeclaredOwnerPrefixedType(type) && !isUnresolvedPrivateIntentsType(type) && !(type.hasPrefix("AVPlaybackCoordinat") && !getFrameworkPubliclyVisibleTypes(module: "AVFoundation").contains(type)) {
                var searchModules = discoveredNamespaces
                for rm in referencedModules {
                    searchModules.insert(rm)
                }
                for ns in searchModules {
                    if SwiftInterfaceGen.implementationDetailUmbrellas[ns] == defaultModule {
                        continue
                    }
                    if ns == "AVFoundation" && type.hasPrefix("AVPlaybackCoordinat") && !getFrameworkPubliclyVisibleTypes(module: "AVFoundation").contains(type) {
                        continue
                    }
                    if ns == "Intents" && isUnresolvedPrivateIntentsType(type) {
                        continue
                    }
                    if ns != defaultModule && isModuleAvailable(ns) {
                        if isTypeDefinedInFramework(module: ns, typeName: type) {
                            isDefined = true
                            break
                        }
                    }
                }
            }
            if !isDefined {
                // Check if used with "any", ends with "_P", or is in discoveredProtocols
                let flatDiscoveredProtocols = Set(discoveredProtocols.map { $0.replacingOccurrences(of: ".", with: "_") })
                // If the type is a namespace prefix for a known protocol (e.g. `Mod.Source` in discoveredProtocols)
                // then `type` is a namespace/module, not a protocol itself – skip protocol classification.
                let isNamespacePrefixForProtocol = discoveredProtocols.contains(where: { $0.hasPrefix(type + ".") })
                let isProtocolRef = !isNamespacePrefixForProtocol && (
                                    protocolRefTypes.contains(type) || 
                                    type.hasSuffix("_P") || 
                                    discoveredProtocols.contains(type) || 
                                    flatDiscoveredProtocols.contains(type) || 
                                    discoveredProtocols.contains(where: { $0.hasSuffix("." + type) }))
                // If the type is a namespace prefix for a known protocol (e.g. `Mod.Source` in discoveredProtocols)
                // then `type` is an external module/namespace – skip generating any local stub for it.
                if isNamespacePrefixForProtocol {
                    // Skip: this is an external module prefix, not a local type to stub
                } else if isProtocolRef {
                    stubs += "public protocol \(type) {}\n"
                } else {
                    // Check if used as generic in the output
                    let gc = genericCounts[type] ?? 0
                    if gc > 0 {
                        let placeholders = ["T", "U", "V", "W", "X", "Y", "Z"]
                        var params = [String]()
                        for j in 0..<gc {
                            params.append(j < placeholders.count ? placeholders[j] : "T\(j)")
                        }
                        stubs += "public struct \(type)<\(params.joined(separator: ", "))>: Hashable, Codable, Sendable {}\n"
                    } else {
                        let rootChildNode = StubChildNode()
                        let escapedStubType = NSRegularExpression.escapedPattern(for: type)
                        let childPathPat = "(?<![A-Za-z0-9_.])\(escapedStubType)((?:\\.[A-Z][A-Za-z0-9_]*)+)(?![A-Za-z0-9_])"
                        if let childReg = try? NSRegularExpression(pattern: childPathPat, options: []) {
                            let nsOut = output as NSString
                            for cm in childReg.matches(in: output, options: [], range: NSRange(location: 0, length: nsOut.length)) {
                                guard let cr = Range(cm.range(at: 1), in: output) else { continue }
                                var segs = String(output[cr]).split(separator: ".").map(String.init)
                                while let last = segs.last, ["Type", "Protocol", "self"].contains(last) {
                                    segs.removeLast()
                                }
                                guard !segs.isEmpty else { continue }
                                var curr = rootChildNode
                                for seg in segs {
                                    if let existing = curr.children[seg] {
                                        curr = existing
                                    } else {
                                        let next = StubChildNode()
                                        curr.children[seg] = next
                                        curr = next
                                    }
                                }
                            }
                        }
                        if rootChildNode.children.isEmpty {
                            stubs += "public struct \(type): Hashable, Codable, Sendable {}\n"
                        } else {
                            stubs += "public struct \(type): Hashable, Codable, Sendable {\n"
                            stubs += renderStubChildren(rootChildNode, indent: "    ")
                            stubs += "}\n"
                        }
                        if type.hasPrefix("__C_") {
                            let shortName = String(type.dropFirst(4))
                            if !allDefinedInOutput.contains(shortName) && !stubs.contains("public typealias \(shortName) =") {
                                stubs += "public typealias \(shortName) = \(type)\n"
                            }
                        }
                    }
                }
            }
        }
        output += "\n" + stubs

        // Emit nested member stubs on __C stub structs (e.g. WBSSavedAccount.PasskeyRelyingPartyID)
        for cand in selfOwnedAliasCandidates where cand.gps.isEmpty {
            let structDecl = "public struct \(cand.flattenedName): Hashable, Codable, Sendable {}"
            guard output.contains(structDecl) else { continue }
            let escapedCand = NSRegularExpression.escapedPattern(for: cand.name)
            let pat = "(?<![A-Za-z0-9_.])\(escapedCand)\\.([A-Z][A-Za-z0-9_]*)(?![A-Za-z0-9_])"
            if let reg = try? NSRegularExpression(pattern: pat, options: []) {
                let nsOut = output as NSString
                var nestedNames = Set<String>()
                for m in reg.matches(in: output, options: [], range: NSRange(location: 0, length: nsOut.length)) {
                    guard let r = Range(m.range(at: 1), in: output) else { continue }
                    let nestedName = String(output[r])
                    if ["Type", "Protocol", "self"].contains(nestedName) { continue }
                    nestedNames.insert(nestedName)
                }
                if !nestedNames.isEmpty {
                    var extBody = ""
                    for nn in nestedNames.sorted() {
                        if !output.contains("struct \(nn)") && !output.contains("enum \(nn)") && !output.contains("class \(nn)") && !output.contains("typealias \(nn)") {
                            extBody += "    public struct \(nn): Hashable, Codable, Sendable {}\n"
                        }
                    }
                    if !extBody.isEmpty {
                        output += "\nextension \(cand.flattenedName) {\n\(extBody)}\n"
                    }
                }
            }
        }

        return output
    }

    private func scanLocalSwiftFiles(currentModule: String) {
        let fm = FileManager.default
        var filesToScan = [String]()
        
        // 1. Scan tmp_stubs_<currentModule> if it exists
        let stubsDir = "tmp_stubs_\(currentModule)"
        if let subFiles = try? fm.contentsOfDirectory(atPath: stubsDir) {
            for sf in subFiles {
                if sf.hasSuffix(".swift") {
                    filesToScan.append("\(stubsDir)/\(sf)")
                }
            }
        }
        
        // 2. Scan root directory files starting with test_<currentModule>
        if let rootFiles = try? fm.contentsOfDirectory(atPath: fm.currentDirectoryPath) {
            for rf in rootFiles {
                if rf.hasSuffix(".swift") && !rf.hasSuffix("Interface.swift") {
                    let lowerRF = rf.lowercased()
                    let lowerMod = currentModule.lowercased()
                    if lowerRF.contains(lowerMod) || lowerRF == "main.swift" {
                        filesToScan.append(rf)
                    }
                }
            }
        }
        
        for file in filesToScan {
            guard let content = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            
            let genericTypes = content.scanGenericTypeApplications()
            for (typeName, params) in genericTypes {
                let shortName = typeName.splitOnChar(".").last!
                guard let firstChar = shortName.first, firstChar.isUppercase else { continue }
                
                if ["Optional", "Array", "Dictionary", "Set", "UnsafePointer", "UnsafeMutablePointer", "UnsafeRawPointer", "UnsafeMutableRawPointer"].contains(shortName) {
                    continue
                }
                
                let count = countTopLevelCommas(in: params)
                let fullPath = currentModule + "." + typeName
                let currentMax = discoveredGenerics[fullPath] ?? 0
                discoveredGenerics[fullPath] = max(currentMax, count)
                let currentShortMax = discoveredGenerics[typeName] ?? 0
                discoveredGenerics[typeName] = max(currentShortMax, count)
            }
        }
    }

    func discoverNominalTypes(demangledMap: [(mangled: String, demangled: String)], currentModule: String) {
        for (mangled, demangled) in demangledMap {
            var path = ""
            var kind = "unknown"
            
            if demangled.hasPrefix("nominal type descriptor for ") {
                path = demangled.replacingOccurrences(of: "nominal type descriptor for ", with: "")
                if mangled.hasSuffix("OMn") { kind = "enum" }
                else if mangled.hasSuffix("VMn") { kind = "struct" }
                else if mangled.hasSuffix("CMn") { kind = "class" }
            } else if demangled.hasPrefix("type metadata for ") {
                path = demangled.replacingOccurrences(of: "type metadata for ", with: "")
                if mangled.hasSuffix("ON") { kind = "enum" }
                else if mangled.hasSuffix("VN") { kind = "struct" }
                else if mangled.hasSuffix("CN") { kind = "class" }
            } else if demangled.hasPrefix("protocol descriptor for ") {
                path = demangled.replacingOccurrences(of: "protocol descriptor for ", with: "")
                kind = "protocol"
            } else if demangled.contains("enum case for ") {
                let d = demangled.replacingOccurrences(of: "enum case for ", with: "")
                if let openParen = d.firstIndex(of: "(") {
                    let fullPath = String(d[..<openParen]).trimmingCharacters(in: .whitespaces).stripGenericAngles()
                    let parts = fullPath.splitOnChar(".")
                    if parts.count >= 2 {
                        path = parts.dropLast().joined(separator: ".")
                        kind = "enum"
                    } else {
                        continue
                    }
                } else {
                    continue
                }
            } else {
                continue
            }
            
            // "(extension in Combine):Swift.Optional.Publisher" declares a brand-new nested
            // type (Publisher) inside an extension the CURRENT module adds to another module's
            // type (Optional) — this must be emitted as part of the current module's own output
            // (`extension Swift.Optional { struct Publisher {...} }`), not filed under the
            // extended type's own module namespace, where it would either silently vanish
            // (Swift/Foundation are never emitted) or collide with another module's same-named
            // extended type (e.g. TokenGeneration.Prompt vs PromptKit.Prompt both gaining
            // extensions). Route it to currentModule and record the base type being extended,
            // including ITS module, for the emission pass.
            var extendedTypeModule: String? = nil
            var extendedStdlibType: String? = nil
            var displayName: String? = nil
            if let extRange = path.range(of: ".(extension in ") {
                let prefix = String(path[..<extRange.lowerBound])
                let rest = String(path[extRange.upperBound...])
                if let parenIdx = rest.firstIndex(of: ")") {
                    let extModule = String(rest[..<parenIdx])
                    var nestedPath = String(rest[rest.index(after: parenIdx)...])
                    if nestedPath.hasPrefix(".") { nestedPath.removeFirst() }
                    path = "(extension in \(extModule)):\(prefix).\(nestedPath)"
                }
            }
            func stripAngleBrackets(_ s: String) -> String {
                var result = ""
                var depth = 0
                for ch in s {
                    if ch == "<" { depth += 1 }
                    else if ch == ">" { if depth > 0 { depth -= 1 } }
                    else if depth == 0 { result.append(ch) }
                }
                return result
            }
            var pendingConstrainedNestedConstraint: (parentParts: [String], childName: String, constraint: String)? = nil
            if path.hasPrefix("(extension in "), let colonIdx = path.firstIndex(of: ":") {
                let extModule = String(path[path.index(path.startIndex, offsetBy: "(extension in ".count)..<path.index(before: colonIdx)])
                let rawAfterColon = String(path[path.index(after: colonIdx)...])
                if demangled.hasPrefix("nominal type descriptor for "),
                   extModule == currentModule,
                   let whereOpen = rawAfterColon.range(of: "< where ") {
                    var depth = 1
                    var scanIdx = whereOpen.upperBound
                    while scanIdx < rawAfterColon.endIndex && depth > 0 {
                        let ch = rawAfterColon[scanIdx]
                        if ch == "<" { depth += 1 }
                        else if ch == ">" { depth -= 1 }
                        scanIdx = rawAfterColon.index(after: scanIdx)
                    }
                    if depth == 0 && scanIdx < rawAfterColon.endIndex && rawAfterColon[scanIdx] == "." {
                        let closeIdx = rawAfterColon.index(before: scanIdx)
                        let parentStr = stripAngleBrackets(String(rawAfterColon[..<whereOpen.lowerBound]))
                        let rawConstraint = String(rawAfterColon[whereOpen.upperBound..<closeIdx]).trimmingCharacters(in: .whitespaces)
                        let afterDot = String(rawAfterColon[rawAfterColon.index(after: scanIdx)...])
                        let parentParts = parentStr.splitOnChar(".")
                        let directChild = stripAngleBrackets(afterDot).splitOnChar(".").first ?? ""
                        if parentParts.first == currentModule && parentParts.count >= 2 && !directChild.isEmpty {
                            var simplified = simplifyType(rawConstraint)
                            simplified = simplified.replacingOccurrences(of: ": any ", with: ": ")
                            simplified = simplified.replacingOccurrences(of: ":any ", with: ": ")
                            if !simplified.isEmpty &&
                               !simplified.contains("Any") &&
                               !simplified.contains("Self") &&
                               !simplified.contains("Pack{") &&
                               !simplified.contains("each ") &&
                               !simplified.contains("A1") &&
                               !simplified.contains("~") {
                                pendingConstrainedNestedConstraint = (parentParts: parentParts, childName: directChild, constraint: "where " + simplified)
                            }
                        }
                    }
                }
                path = stripAngleBrackets(rawAfterColon)
                let pathParts = path.splitOnChar(".")
                // pathParts[0] is the module the extended type itself belongs to (e.g.
                // "Swift" or "TokenGeneration"), pathParts[1] is the type being extended (e.g.
                // "Optional" or "Prompt"), and the remainder is the new nested type's path
                // (e.g. "Publisher").
                if pathParts.count >= 3 {
                    selfDeclaredExternalExtensionPaths.insert(pathParts.joined(separator: "."))
                    if extModule == currentModule {
                        if pathParts[0] != currentModule {
                            extendedTypeModule = pathParts[0]
                            extendedStdlibType = pathParts[1]
                            let nestedPath = pathParts.dropFirst(2).joined(separator: ".")
                            displayName = pathParts.last
                            // Multiple (module, type) pairs can be extended with a same-named nested
                            // type (e.g. both Optional and Result gain a "Publisher", or unrelated
                            // modules each have their own "Prompt"), so the internal node name must
                            // stay unique per (extended-type-module, extended-type) pair.
                            path = currentModule + "." + "__StdlibExt_\(pathParts[0])_\(pathParts[1])_" + nestedPath
                        }
                    } else {
                        // A symbol demangling as "(extension in Foo):Bar.Baz.Qux" declares Qux as a
                        // NEW nested type Foo adds to Bar.Baz via an extension -- it does not belong
                        // to Bar.Baz's own declaration. Skip registering it as if it were Bar.Baz's own.
                        continue
                    }
                }
            } else if let inIndex = path.range(of: " in ") {
                path = stripAngleBrackets(String(path[..<inIndex.lowerBound]))
            } else {
                path = stripAngleBrackets(path)
            }

            let parts = path.splitOnChar(".")
            guard parts.count >= 2 else { continue }

            let module = parts[0]
            if module != currentModule {
                discoveredNamespaces.insert(module)
            }

            let typePath = Array(parts[1...])

            let node = findOrCreateDiscoveredTypePath(module: module, path: typePath)
            setKind(kind, for: node, force: true)
            if let pending = pendingConstrainedNestedConstraint {
                let parentNode = findOrCreateDiscoveredTypePath(module: pending.parentParts[0], path: Array(pending.parentParts[1...]))
                if parentNode.kind != "protocol" {
                    let childNode = parentNode.nestedTypes[pending.childName] ?? {
                        let n = TypeNode(name: pending.childName)
                        n.parent = parentNode
                        parentNode.nestedTypes[pending.childName] = n
                        return n
                    }()
                    if childNode.enclosingExtensionConstraint == nil {
                        childNode.enclosingExtensionConstraint = pending.constraint
                    }
                }
            }
            if node.name.hasPrefix("__StdlibExt_"),
               let typeModule = extendedTypeModule, let stdlibType = extendedStdlibType, let display = displayName {
                stdlibTypeExtensions[node.name] = (typeModule, stdlibType, display)
            }
            // A type's own nominal-type-descriptor/type-metadata symbol (kind already
            // struct/class/enum here, never protocol/enum-case) appearing directly in the
            // PRIMARY TARGET's own .tbd document (ownTbdSymbols, populated only at depth 0 —
            // see processSymbols) but mangled under a DIFFERENT module than the primary target
            // is real ABI proof the type moved wholesale to the primary target via
            // @_originallyDefinedIn: the type's nominal module only carries this same symbol
            // inside a $ld$previous$ back-deployment string (never a real current export;
            // extractSymbols already excludes those), while the primary target's OWN document
            // exports it as a genuine current symbol. Not restricted to typePath.count == 1 —
            // a NESTED type's own descriptor can move independently of its enclosing type (e.g.
            // GenerativeFunctionsFoundation.RecursiveSchema.Options moved to PromptKit while
            // RecursiveSchema itself stayed put) — Phase 0.5's flattening only ever iterates
            // module.nestedTypes.values (direct children), so marking a deeper nested node here
            // never causes it to be mistakenly flattened as a top-level type; it only makes the
            // member-level originallyDefinedInExtensions gate (node.movedFromModule == symbolModule)
            // fire correctly for members of THIS specific node.
            if module != currentModule, currentModule == primaryTargetModule,
               ["struct", "class", "enum", "protocol"].contains(kind), ownTbdSymbols.contains(mangled) {
                node.movedFromModule = module
            }
        }
    }

    func findOrCreateDiscoveredTypePath(module: String, path: [String]) -> TypeNode {
        if modules[module] == nil {
            modules[module] = TypeNode(name: module)
        }
        
        var current = modules[module]!
        for part in path {
            if current.nestedTypes[part] == nil {
                let newNode = TypeNode(name: part)
                newNode.parent = current
                current.nestedTypes[part] = newNode
            }
            current = current.nestedTypes[part]!
        }
        return current
    }

    private func stripFunctionTypeLabels(_ t: String) -> String {
        var result = ""
        var i = t.startIndex
        while i < t.endIndex {
            if t[i] == "(" {
                // Find matching parenthesis
                var depth = 0
                var j = i
                var found = false
                while j < t.endIndex {
                    if t[j] == "(" {
                        depth += 1
                    } else if t[j] == ")" {
                        depth -= 1
                        if depth == 0 {
                            found = true
                            break
                        }
                    }
                    j = t.index(after: j)
                }
                if found {
                    let inner = String(t[t.index(after: i)..<j])
                    let after = String(t[t.index(after: j)...])
                    
                    // Check if this paren is followed by -> (possibly with throws, async, etc.)
                    let trimmedAfter = after.trimmingCharacters(in: .whitespaces)
                    let isFuncType: Bool
                    if trimmedAfter.hasPrefix("->") {
                        isFuncType = true
                    } else if trimmedAfter.hasPrefix("throws") || trimmedAfter.hasPrefix("async") {
                        // Check if it has -> after throws/async
                        var k = trimmedAfter.startIndex
                        var hasArrow = false
                        while k < trimmedAfter.endIndex {
                            if trimmedAfter[k...].hasPrefix("->") {
                                hasArrow = true
                                break
                            }
                            k = trimmedAfter.index(after: k)
                        }
                        isFuncType = hasArrow
                    } else {
                        isFuncType = false
                    }
                    
                    if isFuncType {
                        // This is a function type!
                        // Recursively clean the inner parameters
                        let cleanedInner = cleanFuncParams(inner)
                        // Also recursively clean the after part (since it contains the return type and rest)
                        let cleanedAfter = stripFunctionTypeLabels(after)
                        result += "(" + cleanedInner + ")" + cleanedAfter
                        return result
                    } else {
                        // Not a function type paren (could be a tuple or grouping)
                        // Recursively clean inside and continue
                        let cleanedInner = stripFunctionTypeLabels(inner)
                        result += "(" + cleanedInner + ")"
                        i = t.index(after: j)
                        continue
                    }
                }
            }
            result.append(t[i])
            i = t.index(after: i)
        }
        return result
    }

    private func cleanFuncParams(_ s: String) -> String {
        // Split s by commas at depth 0 of nested structures
        var params = [String]()
        var current = ""
        var pDepth = 0
        var aDepth = 0
        var sDepth = 0
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "(" { pDepth += 1 }
            else if c == ")" { pDepth -= 1 }
            else if c == "<" { aDepth += 1 }
            else if c == ">" { aDepth -= 1 }
            else if c == "[" { sDepth += 1 }
            else if c == "]" { sDepth -= 1 }
            
            if c == "," && pDepth == 0 && aDepth == 0 && sDepth == 0 {
                params.append(current)
                current = ""
            } else {
                current.append(c)
            }
            i = s.index(after: i)
        }
        params.append(current)
        
        // Clean each param
        let cleanedParams = params.map { param -> String in
            let trimmed = param.trimmingCharacters(in: .whitespaces)
            // Find colon at depth 0 in this parameter
            var colonIndex: String.Index? = nil
            var pDepth = 0
            var aDepth = 0
            var sDepth = 0
            var j = trimmed.startIndex
            while j < trimmed.endIndex {
                let c = trimmed[j]
                if c == "(" { pDepth += 1 }
                else if c == ")" { pDepth -= 1 }
                else if c == "<" { aDepth += 1 }
                else if c == ">" { aDepth -= 1 }
                else if c == "[" { sDepth += 1 }
                else if c == "]" { sDepth -= 1 }
                
                if c == ":" && pDepth == 0 && aDepth == 0 && sDepth == 0 {
                    colonIndex = j
                    break
                }
                j = trimmed.index(after: j)
            }
            
            if let colon = colonIndex {
                // Strip label and recursively clean the type part
                let typePart = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                return stripFunctionTypeLabels(typePart)
            } else {
                return stripFunctionTypeLabels(trimmed)
            }
        }
        
        return cleanedParams.joined(separator: ", ")
    }

    private func stripLabelsFromMethodSignature(_ t: String) -> String {
        var openParenIdx: String.Index? = nil
        var genericDepth = 0
        for (idx, char) in t.enumerated() {
            if char == "<" {
                genericDepth += 1
            } else if char == ">" {
                genericDepth = max(0, genericDepth - 1)
            } else if char == "(" && genericDepth == 0 {
                openParenIdx = t.index(t.startIndex, offsetBy: idx)
                break
            }
        }
        
        guard let openParen = openParenIdx else { return stripFunctionTypeLabels(t) }
        
        // Find matching parenthesis for the top-level parameters
        var depth = 0
        var matchingIndex: String.Index? = nil
        let rest = String(t[t.index(after: openParen)...])
        for (idx, char) in rest.enumerated() {
            if char == "(" {
                depth += 1
            } else if char == ")" {
                if depth == 0 {
                    matchingIndex = rest.index(rest.startIndex, offsetBy: idx)
                    break
                }
                depth -= 1
            }
        }
        guard let closeParen = matchingIndex else { return stripFunctionTypeLabels(t) }
        
        let prefix = String(t[..<openParen]) + "("
        let paramsPart = String(rest[..<closeParen])
        let afterPart = String(rest[rest.index(after: closeParen)...])
        
        let cleanedAfter = stripFunctionTypeLabels(afterPart)
        let cleanedParams = cleanMethodParams(paramsPart)
        
        return prefix + cleanedParams + ")" + cleanedAfter
    }

    private func cleanMethodParams(_ s: String) -> String {
        var params = [String]()
        var current = ""
        var pDepth = 0
        var aDepth = 0
        var sDepth = 0
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "(" { pDepth += 1 }
            else if c == ")" { pDepth -= 1 }
            else if c == "<" { aDepth += 1 }
            else if c == ">" { aDepth -= 1 }
            else if c == "[" { sDepth += 1 }
            else if c == "]" { sDepth -= 1 }
            
            if c == "," && pDepth == 0 && aDepth == 0 && sDepth == 0 {
                params.append(current)
                current = ""
            } else {
                current.append(c)
            }
            i = s.index(after: i)
        }
        params.append(current)
        
        let cleaned = params.map { param -> String in
            let trimmed = param.trimmingCharacters(in: .whitespaces)
            var colonIndex: String.Index? = nil
            var pDepth = 0
            var aDepth = 0
            var sDepth = 0
            var j = trimmed.startIndex
            while j < trimmed.endIndex {
                let c = trimmed[j]
                if c == "(" { pDepth += 1 }
                else if c == ")" { pDepth -= 1 }
                else if c == "<" { aDepth += 1 }
                else if c == ">" { aDepth -= 1 }
                else if c == "[" { sDepth += 1 }
                else if c == "]" { sDepth -= 1 }
                
                if c == ":" && pDepth == 0 && aDepth == 0 && sDepth == 0 {
                    colonIndex = j
                    break
                }
                j = trimmed.index(after: j)
            }
            
            if let colon = colonIndex {
                let labelPart = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                let typePart = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                let cleanedType = stripFunctionTypeLabels(typePart)
                return labelPart + ": " + cleanedType
            } else {
                return stripFunctionTypeLabels(trimmed)
            }
        }
        return cleaned.joined(separator: ", ")
    }

    static func isNonOptionalFunctionType(_ typeStr: String) -> Bool {
        let clean = typeStr.trimmingCharacters(in: .whitespaces)
        if clean.hasSuffix("?") || clean.hasPrefix("Optional<") || clean.hasSuffix("!") {
            return false
        }
        var depth_p = 0
        var depth_a = 0
        var depth_s = 0
        var i = clean.index(before: clean.endIndex)
        while i >= clean.startIndex {
            let c = clean[i]
            if c == ")" { depth_p += 1 }
            else if c == "(" { depth_p -= 1 }
            else if c == ">" { depth_a += 1 }
            else if c == "<" { depth_a -= 1 }
            else if c == "]" { depth_s += 1 }
            else if c == "[" { depth_s -= 1 }
            else if c == ">" && i > clean.startIndex && clean[clean.index(before: i)] == "-" {
                if depth_p == 0 && depth_a == 0 && depth_s == 0 {
                    return true
                }
            }
            if i == clean.startIndex { break }
            i = clean.index(before: i)
        }
        return false
    }

    static func escapeClosures(in typeStr: String, isTopLevelParameter: Bool = false, isEscaping: Bool = true) -> String {
        let trimmed = typeStr.trimmingCharacters(in: .whitespaces)
        
        if trimmed.hasSuffix("?") || trimmed.hasPrefix("Optional<") || trimmed.hasSuffix("!") {
            if trimmed.hasSuffix("?") {
                let inner = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                let processedInner = escapeClosures(in: inner, isTopLevelParameter: isTopLevelParameter, isEscaping: isEscaping)
                // The demangler prints a whole-closure-is-Optional type as a bare trailing "?"
                // with no enclosing parens, e.g. "(String) -> Int?" -- this actually means
                // "the closure itself is Optional", not "the closure's return type is
                // Optional", so the "?" must bind to the whole (parenthesized) closure type.
                if isNonOptionalFunctionType(inner) {
                    return "(" + processedInner + ")?"
                }
                return processedInner + "?"
            }
            if trimmed.hasSuffix("!") {
                let inner = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                let processedInner = escapeClosures(in: inner, isTopLevelParameter: isTopLevelParameter, isEscaping: isEscaping)
                if isNonOptionalFunctionType(inner) {
                    return "(" + processedInner + ")!"
                }
                return processedInner + "!"
            }
            if trimmed.hasPrefix("Optional<") && trimmed.hasSuffix(">") {
                let inner = String(trimmed.dropFirst(9).dropLast()).trimmingCharacters(in: .whitespaces)
                return "Optional<" + escapeClosures(in: inner, isTopLevelParameter: isTopLevelParameter, isEscaping: isEscaping) + ">"
            }
        }
        
        var depth_p = 0
        var depth_a = 0
        var depth_s = 0
        var arrowIdx: String.Index? = nil
        
        var i = trimmed.index(before: trimmed.endIndex)
        while i >= trimmed.startIndex {
            let c = trimmed[i]
            if c == ">" && i > trimmed.startIndex && trimmed[trimmed.index(before: i)] == "-" {
                if depth_p == 0 && depth_a == 0 && depth_s == 0 {
                    arrowIdx = trimmed.index(before: i)
                    break
                }
                i = trimmed.index(before: i)
            }
            else if c == ")" { depth_p += 1 }
            else if c == "(" { depth_p -= 1 }
            else if c == ">" { depth_a += 1 }
            else if c == "<" { depth_a -= 1 }
            else if c == "]" { depth_s += 1 }
            else if c == "[" { depth_s -= 1 }
            if i == trimmed.startIndex { break }
            i = trimmed.index(before: i)
        }
        
        guard let arrow = arrowIdx else {
            if let openAngle = trimmed.firstIndex(of: "<"), trimmed.hasSuffix(">") {
                let prefix = trimmed[..<openAngle]
                let inner = String(trimmed[trimmed.index(after: openAngle)..<trimmed.index(before: trimmed.endIndex)])
                var args = [String]()
                var current = ""
                var pD = 0
                var aD = 0
                var sD = 0
                for c in inner {
                    if c == "(" { pD += 1 }
                    else if c == ")" { pD -= 1 }
                    else if c == "<" { aD += 1 }
                    else if c == ">" { aD -= 1 }
                    else if c == "[" { sD += 1 }
                    else if c == "]" { sD -= 1 }
                    if c == "," && pD == 0 && aD == 0 && sD == 0 {
                        args.append(current)
                        current = ""
                    } else {
                        current.append(c)
                    }
                }
                args.append(current)
                let escapedArgs = args.map { escapeClosures(in: $0) }
                return "\(prefix)<\(escapedArgs.joined(separator: ", "))>"
            }
            return trimmed
        }
        
        var leftPart = String(trimmed[..<arrow]).trimmingCharacters(in: .whitespaces)
        let rightPart = String(trimmed[trimmed.index(arrow, offsetBy: 2)...]).trimmingCharacters(in: .whitespaces)
        
        var throwsModifier = ""
        while true {
            if leftPart.hasSuffix("throws") {
                leftPart = String(leftPart.dropLast(6)).trimmingCharacters(in: .whitespaces)
                throwsModifier = "throws " + throwsModifier
            } else if leftPart.hasSuffix("async") {
                leftPart = String(leftPart.dropLast(5)).trimmingCharacters(in: .whitespaces)
                throwsModifier = "async " + throwsModifier
            } else if leftPart.hasSuffix("rethrows") {
                leftPart = String(leftPart.dropLast(8)).trimmingCharacters(in: .whitespaces)
                throwsModifier = "rethrows " + throwsModifier
            } else {
                break
            }
        }
        if !throwsModifier.isEmpty {
            throwsModifier = throwsModifier.trimmingCharacters(in: .whitespaces) + " "
        }
        
        var attrs = ""
        var paramsString = leftPart
        if leftPart.hasSuffix(")") {
            var depth = 0
            var paramStartIdx: String.Index? = nil
            var i = leftPart.index(before: leftPart.endIndex)
            while i >= leftPart.startIndex {
                let c = leftPart[i]
                if c == ")" {
                    depth += 1
                } else if c == "(" {
                    depth -= 1
                    if depth == 0 {
                        paramStartIdx = i
                        break
                    }
                }
                if i == leftPart.startIndex { break }
                i = leftPart.index(before: i)
            }
            if let startIdx = paramStartIdx {
                attrs = String(leftPart[..<startIdx]).trimmingCharacters(in: .whitespaces)
                // A leading ownership-convention token (e.g. from the demangled
                // "__owned nonisolated(nonsending) (Transcript.ToolCall) async throws -> ()")
                // describes the ENCLOSING parameter's calling convention, not the closure type
                // itself -- `__owned`/`__shared` aren't valid Swift-source closure attributes at
                // all, so they must be stripped here rather than carried through into `attrs`
                // (the caller already handles the enclosing parameter's own ownership via the
                // `hasOwnership`/`borrowing` prepend logic, keyed off the escaped result).
                // `nonisolated(nonsending)` (caller-isolation inheritance) is the same shape of
                // problem: valid on some declarations, but not glued onto a bare closure type
                // alongside @escaping/@Sendable -- strip it the same way. Loop since both an
                // ownership token and nonisolated(...) can appear together, in either order.
                var strippedAttrsToken = true
                while strippedAttrsToken {
                    strippedAttrsToken = false
                    for ownershipToken in ["__owned", "__shared", "consuming", "borrowing", "inout"] {
                        if attrs.hasPrefix(ownershipToken + " ") {
                            attrs = String(attrs.dropFirst(ownershipToken.count + 1)).trimmingCharacters(in: .whitespaces)
                            strippedAttrsToken = true
                            break
                        }
                    }
                    if attrs.hasPrefix("nonisolated(") {
                        if let closeIdx = attrs.firstIndex(of: ")") {
                            attrs = String(attrs[attrs.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
                            strippedAttrsToken = true
                        }
                    } else if attrs.hasPrefix("nonisolated ") {
                        attrs = String(attrs.dropFirst("nonisolated".count)).trimmingCharacters(in: .whitespaces)
                        strippedAttrsToken = true
                    }
                }
                if !attrs.isEmpty {
                    attrs = attrs + " "
                }
                paramsString = String(leftPart[startIdx...]).trimmingCharacters(in: .whitespaces)
            }
        }
        
        var enclosingParens = false
        if paramsString.hasPrefix("(") && paramsString.hasSuffix(")") {
            var depth = 0
            var matchedLast = true
            let paramsChars = Array(paramsString)
            for (idx, char) in paramsChars.enumerated() {
                if char == "(" {
                    depth += 1
                } else if char == ")" {
                    depth -= 1
                    if depth == 0 && idx < paramsChars.count - 1 {
                        matchedLast = false
                        break
                    }
                }
            }
            if depth == 0 && matchedLast {
                enclosingParens = true
            }
        }
        
        if enclosingParens {
            paramsString.removeFirst()
            paramsString.removeLast()
        } else {
            let escaped = escapeClosures(in: paramsString)
            let isFunc = escaped.contains("->")
            let isOpt: Bool
            if isFunc {
                isOpt = escaped.hasPrefix("Optional<") || escaped.hasSuffix(")?") || escaped.hasSuffix(")?!")
            } else {
                isOpt = escaped.hasSuffix("?") || escaped.hasPrefix("Optional<") || escaped.hasSuffix("!")
            }
            let hasEsc = escaped.contains("@escaping")
            let escPrefix = (isFunc && !isOpt && !hasEsc && isEscaping) ? "@escaping " : ""
            // `paramsString` reaching here had no enclosing "(...)" at all -- a demangled
            // closure type whose sole unnamed parameter simplified to a bare type (e.g. "Any"),
            // dropping the parens the real declaration always has. Swift requires parens around
            // a function type's parameter list even for exactly one argument ("single argument
            // function types require parentheses"), so wrap it here rather than emitting the
            // bare "Any -> AnyObject" shape.
            let finalType = attrs + escPrefix + "(" + escaped + ")" + " " + throwsModifier + "-> " + escapeClosures(in: rightPart)
            return (isTopLevelParameter && isEscaping) ? "@escaping " + finalType : finalType
        }
        
        var paramList = [String]()
        var current = ""
        var pD = 0
        var aD = 0
        var sD = 0
        for c in paramsString {
            if c == "(" { pD += 1 }
            else if c == ")" { pD -= 1 }
            else if c == "<" { aD += 1 }
            else if c == ">" { aD -= 1 }
            else if c == "[" { sD += 1 }
            else if c == "]" { sD -= 1 }
            if c == "," && pD == 0 && aD == 0 && sD == 0 {
                paramList.append(current)
                current = ""
            } else {
                current.append(c)
            }
        }
        paramList.append(current)
        
        var escapedParams = [String]()
        for p in paramList {
            let trimmedP = p.trimmingCharacters(in: .whitespaces)
            if trimmedP.isEmpty { continue }
            
            var label = ""
            var type = trimmedP
            var pD2 = 0
            var aD2 = 0
            var sD2 = 0
            for (index, char) in trimmedP.enumerated() {
                if char == "(" { pD2 += 1 }
                else if char == ")" { pD2 -= 1 }
                else if char == "<" { aD2 += 1 }
                else if char == ">" { aD2 -= 1 }
                else if char == "[" { sD2 += 1 }
                else if char == "]" { sD2 -= 1 }
                if char == ":" && pD2 == 0 && aD2 == 0 && sD2 == 0 {
                    let cIdx = trimmedP.index(trimmedP.startIndex, offsetBy: index)
                    label = String(trimmedP[..<cIdx]) + ": "
                    type = String(trimmedP[trimmedP.index(after: cIdx)...]).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            
            let escapedType = escapeClosures(in: type)
            let cleanEscType = escapedType.trimmingCharacters(in: .whitespaces)
            let isFunc = cleanEscType.contains("->")
            let isOpt: Bool
            if isFunc {
                isOpt = cleanEscType.hasPrefix("Optional<") || cleanEscType.hasSuffix(")?") || cleanEscType.hasSuffix(")?!")
            } else {
                isOpt = cleanEscType.hasSuffix("?") || cleanEscType.hasPrefix("Optional<") || cleanEscType.hasSuffix("!")
            }
            let hasEsc = cleanEscType.contains("@escaping")
            
            let finalType: String
            if isFunc && !isOpt && !hasEsc {
                finalType = "@escaping " + cleanEscType
            } else {
                finalType = cleanEscType
            }
            escapedParams.append(label + finalType)
        }
        
        let finalType = attrs + "(" + escapedParams.joined(separator: ", ") + ") " + throwsModifier + "-> " + escapeClosures(in: rightPart)
        return (isTopLevelParameter && isEscaping) ? "@escaping " + finalType : finalType
    }

    func findTypeNode(module: String, path: [String]) -> TypeNode? {
        guard let root = modules[module] else { return nil }
        var current = root
        for part in path {
            if let child = current.nestedTypes[part] {
                current = child
            } else {
                return nil
            }
        }
        return current
    }

    func isConcreteTypeNonGeneric(shortName: String) -> Bool {
        // Collects EVERY node across every module sharing this short name, not just the first —
        // multiple unrelated types can share a short name (e.g. CoreAIRuntime has both a generic
        // NDArrayDescriptor.MutableView<A> and a non-generic InferenceValue.MutableView). Only
        // the first match used to be checked, so which one "won" depended on nondeterministic
        // dictionary iteration order over modules.values — when the generic one won, this
        // wrongly reported the UNRELATED non-generic type as "not concrete-non-generic" too,
        // causing applyDiscoveredGenerics' bare-word scan to inject a bogus "<Any>" onto every
        // bare occurrence of the short name, including the genuinely non-generic type's own
        // synthesized `==` operator (producing an uncompilable "MutableView<Any>" reference to
        // a type declared with no generic parameters at all).
        func collect(node: TypeNode, into results: inout [Bool]) {
            if node.name == shortName {
                results.append(node.isGeneric)
            }
            for child in node.nestedTypes.values {
                collect(node: child, into: &results)
            }
        }
        var results = [Bool]()
        for module in modules.values {
            for type in module.nestedTypes.values {
                collect(node: type, into: &results)
            }
        }
        guard !results.isEmpty else { return false }
        // If every same-named node agrees, trust that verdict. If they disagree (the ambiguous
        // multi-type case), return true ("treat as non-generic concrete") so the caller SKIPS
        // adding this short name to flatGenerics/shortGenerics entirely — the bare-word scan
        // must never touch a short name that's ambiguous between a generic and a non-generic
        // type, since it can't tell which occurrence is which.
        return results.allSatisfy { !$0 } || (results.contains(true) && results.contains(false))
    }
}

