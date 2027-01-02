import Foundation

struct Symbol {
    let mangled: String
    let demangled: String
}

enum MemberKind {
    case initializer(String)
    case property(name: String, type: String, isReadOnly: Bool, isStatic: Bool)
    case method(name: String, signature: String, isStatic: Bool)
    case enumCase(name: String, payload: String?, hasLabel: Bool)
    case associatedType(String)
    case other(String)
}

class TypeNode {
    // Primitive types Swift allows as an enum's raw type (`enum Foo: <this>`). Used in two
    // places in generateCode to decide whether a real `rawType` string is one of these (so it
    // can be emitted as `: Int` inheritance) or something else (an NS-bridged/custom
    // RawRepresentable conformance, which needs an explicit synthesized `rawValue` property
    // instead) -- shared here instead of two identical literal Set copies.
    static let primitiveRawTypes: Set<String> = [
        "Int", "Int8", "Int16", "Int32", "Int64",
        "UInt", "UInt8", "UInt16", "UInt32", "UInt64",
        "Double", "Float", "Float16", "String", "Character"
    ]

    let name: String
    var kind: String = "unknown"
    var members: [String: MemberKind] = [:]
    var extensionMembers: [String: MemberKind] = [:]
    var constrainedExtensions: [String: [String: MemberKind]] = [:]
    var originallyDefinedInExtensions: [String: [String: MemberKind]] = [:]
    var nestedTypes: [String: TypeNode] = [:]
    var conformances: Set<String> = []
    var isGeneric: Bool = false
    var hasConstrainedBaseGenericInABI: Bool = false
    var baseClass: String?
    var rawType: String?
    var finalMembers: Set<String> = []
    var isObjcBridged: Bool = false  // true when this is an ObjC class extended in Swift (So-prefix symbols)
    // Set when a native Swift class also appears in the TBD's objc-classes: list with this
    // plain (unmangled) name -- without an explicit @objc(name), Swift emits the ObjC class
    // record under its auto-mangled _TtC<module><Class> name instead of the real ABI's plain one.
    var objcExplicitName: String? = nil
    var hasDeinit: Bool = false  // true when the ABI has a "...deinit" (VfD/Cfd) symbol for this type
    var hasIsolatedDeinit: Bool = false  // true when the ABI has a "...__isolated_deallocating_deinit" (CfZ) symbol
    var classDynamicMembers: Set<String> = [] // static methods on classes with a Tj dispatch thunk (`class func`)
    var asyncGetterMembers: Set<String> = []  // properties with an async getter (`vgTu`/`vgTjTu`)
    weak var parent: TypeNode? = nil
    // Names of protocol requirements this type is KNOWN to implement via a "protocol witness
    // for ... in conformance" ABI thunk, even though that thunk's demangled text isn't itself
    // parsed as a member (it carries the REQUIREMENT's own signature, using the protocol's own
    // generic placeholder like bare "A", which is meaningless on a non-generic conforming type).
    // Populated so inheritProtocolMembers (Parser.swift) doesn't think the requirement is
    // missing and copy the protocol's raw (unresolvable) signature onto this type.
    var satisfiedRequirementNames: Set<String> = []
    // Property storage keys (matching .property's node.members key, e.g. "static foo" or "foo")
    // confirmed genuinely stored by a "direct field offset for"/"unsafeMutableAddressor" ABI
    // symbol (Parser.swift) — such a property must be emitted as a real stored var/let, not
    // the default computed-property rendering, or its accessor/addressor ABI won't match.
    var storedMembers: Set<String> = []
    var silgenSymbols: Set<String> = []
    // True only when `kind` was set from an actual ABI nominal-type-descriptor/type-metadata
    // symbol (setKind, Parser.swift) — as opposed to generateAll()'s later, unconditional
    // "default every still-unknown type to struct" pass, which also leaves `kind` as
    // struct/class/enum but for a type that may genuinely not exist anywhere (e.g. a bare
    // reference like XPC.XPCCodableObject with no real declaration in the XPC module at all).
    // Needed so Parser.swift's Phase 2/4 "is this type real" gates can trust `kind` alone for
    // a private ABI-only framework (no .swiftinterface to fall back on) without also trusting
    // it for a type that was merely defaulted.
    var kindConfirmedFromABI: Bool = false
    // Set when this type's own nominal-type-descriptor/type-metadata symbol (a VMn/CMn/OMn or
    // VN/CN/ON suffix) is found directly in the PRIMARY TARGET's own .tbd document (not a
    // dependency's), but mangled under a DIFFERENT module than the primary target itself (e.g.
    // TokenGenerationCore's own .tbd directly, non-compatibility-shim-wrapped, exports
    // _$s15TokenGeneration6PromptVMn). This is Apple's real ABI signal that the type has been
    // moved wholesale from its nominal module to the primary target via
    // @_originallyDefinedIn — the nominal module's own .tbd only carries the moved type's
    // symbols inside $ld$previous$ back-deployment compatibility strings, not as real current
    // exports. Stores the nominal (pre-move) module name so generateAll() can render the type
    // as one of the primary target's own real declarations, tagged with the matching
    // @_originallyDefinedIn attribute, instead of leaving it to the dependency-stub path (which
    // would only ever produce an empty/dynamic_lookup-satisfied reference and never actually
    // compile the type's own ABI into the primary target's binary).
    var movedFromModule: String? = nil
    var enclosingExtensionConstraint: String? = nil

    func effectiveEnclosingExtensionConstraint() -> String? {
        var cur: TypeNode? = self
        while let c = cur {
            if let ec = c.enclosingExtensionConstraint { return ec }
            cur = c.parent
        }
        return nil
    }

    private func extraAllowedAssocTypes(for sig: String, parser: Parser?) -> Set<String> {
        guard parser?.defaultModule == "AppIntents" || parser?.referencedModules.contains("AppIntents") == true else {
            return []
        }
        var allowed: Set<String> = []
        let intentValueTypes: Set<String> = [
            "IntentParameter", "EntityProperty", "IntentParameterContext",
            "_IntentUpdatableEntityProperty", "_UpdatableEntityProperty"
        ]
        if parser?.defaultModule == "AppIntents" && intentValueTypes.contains(self.name) || sig.contains("_IntentValue") {
            allowed.insert("UnwrappedType")
            allowed.insert("ValueType")
        }
        if sig.contains("DynamicOptionsProvider") {
            allowed.insert("DefaultValue")
            allowed.insert("ValueType")
        }
        if sig.contains("EntityQuery") {
            allowed.insert("Entity")
            allowed.insert("ValueType")
        }
        return allowed
    }

    // Manually-confirmed generic-parameter letters (and, where known, their constraint) for
    // private-framework types whose real declaration's own generic signature can't be inferred
    // from ABI symbols alone -- genuine private-ABI knowledge, not derivable any other way.
    // Shared by generateCode()'s two separate rendering sites that both need this same fact:
    // once to build the constrained declaration header (e.g. "<A: XPCService, B: XPCService>"),
    // once to build a bare unconstrained reference (e.g. "<A, B>") for the synthesized `==`
    // operator's parameter types.
    static let manualGenericParameters: [String: [(letter: String, constraint: String)]] = [
        "BidirectionalXPCServiceClientConnection": [("A", "XPCService"), ("B", "XPCService")],
        "CatalogAsset": [("A", "AssetMetadata"), ("B", "AssetContents")],
        "SupportedArgument": [("A", "Equatable")],
        "ResourceBundleIdentifier": [("A", "ResourceBundle")],
        "MLShapedArray": [("A", "MLShapedArrayScalar")],
        "MLShapedArraySlice": [("A", "MLShapedArrayScalar")],
        "XPCServiceClientConnection": [("A", "XPCService")],
        "MultiplexedDatagramFlow": [("A", "ManyToManyProtocolHandler")],
        "MultiplexedStreamFlow": [("A", "ManyToManyProtocolHandler")],
        "MultiplexingDatagramPath": [("A", "ManyToManyProtocolHandler")],
        "MultiplexingStreamPath": [("A", "ManyToManyProtocolHandler")],
    ]

    private func isLifetimeSpanType(_ type: String, parser: Parser? = nil) -> Bool {
        var clean = type.replacingOccurrences(of: "Optional<", with: "")
                        .replacingOccurrences(of: ">", with: "")
                        .trimmingCharacters(in: .whitespaces)
        while clean.hasSuffix("?") || clean.hasSuffix("!") {
            clean = String(clean.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        if clean.contains("Span<") || clean == "RawSpan" || clean == "MutableRawSpan" || clean.contains("MutableSpan<") {
            return true
        }
        let baseName = clean.splitOnChar("<").first?.splitOnChar(".").last?.trimmingCharacters(in: .whitespaces) ?? clean
        if let parser = parser, let mod = parser.modules[parser.defaultModule] {
            func hasNonescapableNode(_ node: TypeNode) -> Bool {
                if node.name == baseName && (node.conformances.contains("~Escapable") || node.conformances.contains("Swift.~Escapable")) {
                    return true
                }
                return node.nestedTypes.values.contains(where: hasNonescapableNode)
            }
            if mod.nestedTypes.values.contains(where: hasNonescapableNode) {
                return true
            }
        }
        return false
    }

    private func isNoncopyablePropertyType(_ type: String, parser: Parser?) -> Bool {
        var clean = type.trimmingCharacters(in: .whitespaces)
        while clean.hasSuffix("?") || clean.hasSuffix("!") {
            clean = String(clean.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        for optPrefix in ["Swift.Optional<", "Optional<"] {
            if clean.hasPrefix(optPrefix) && clean.hasSuffix(">") {
                clean = String(clean.dropFirst(optPrefix.count).dropLast()).trimmingCharacters(in: .whitespaces)
            }
        }
        if let lt = clean.firstIndex(of: "<") {
            clean = String(clean[..<lt]).trimmingCharacters(in: .whitespaces)
        }
        let baseName = clean.split(separator: ".").last.map(String.init) ?? clean
        let knownNoncopyable: Set<String> = [
            "CVMutablePixelBuffer", "Mutex", "Atomic",
            "Span", "MutableSpan", "RawSpan", "MutableRawSpan", "OutputSpan"
        ]
        if knownNoncopyable.contains(baseName) { return true }
        if let parser = parser, let mod = parser.modules[parser.defaultModule] {
            func hasNoncopyableNode(_ node: TypeNode) -> Bool {
                if node.name == baseName && (node.conformances.contains("~Copyable") || node.conformances.contains("Swift.~Copyable")) {
                    return true
                }
                return node.nestedTypes.values.contains(where: hasNoncopyableNode)
            }
            if mod.nestedTypes.values.contains(where: hasNoncopyableNode) {
                return true
            }
        }
        return false
    }

    func hasConformance(_ proto: String) -> Bool {
        return conformances.contains(proto) ||
               conformances.contains("Swift.\(proto)") ||
               conformances.contains("any \(proto)") ||
               conformances.contains("any Swift.\(proto)") ||
               conformances.contains(where: { $0.hasSuffix(".\(proto)") })
    }

    // A real ABI-enriched member can land in extensionMembers/originallyDefinedInExtensions
    // instead of `members` (e.g. Codable/Hashable synthesis on a dependency-stub type whose
    // descriptor moved via @_originallyDefinedIn) -- checking only `members` would miss it and
    // synthesize a duplicate declaration. constrainedExtensions is excluded by default: a member
    // declared there only exists under an ADDITIONAL generic constraint (e.g. "extension
    // PubSub.Completion where A: Decodable") and does NOT satisfy the type's own unconditional
    // conformance for every A -- pass `includingConstrained: true` only when that distinction
    // genuinely doesn't matter for the caller's check.
    func gatherMemberContainers(includingConstrained: Bool = false) -> [[String: MemberKind]] {
        var containers: [[String: MemberKind]] = [members, extensionMembers] + Array(originallyDefinedInExtensions.values)
        if includingConstrained {
            containers += Array(constrainedExtensions.values)
        }
        return containers
    }

    // Whether any gathered container already has a `rawValue` property, and the signature of a
    // real `init(rawValue:)` if one exists -- shared by the enum-RawRepresentable and generic
    // OptionSet/SetAlgebra rawValue-synthesis blocks below, which otherwise duplicate this same
    // container scan with slightly different container scopes.
    func rawValueMemberInfo(in containers: [[String: MemberKind]]) -> (hasProp: Bool, initSignature: String?) {
        let hasProp = containers.contains {
            $0.values.contains { if case .property(let pname, _, _, _) = $0, pname == "rawValue" { return true }; return false }
        }
        var initSignature: String? = nil
        outer: for container in containers {
            for member in container.values {
                if case .initializer(let s) = member, s.contains("rawValue:") {
                    initSignature = s
                    break outer
                }
            }
        }
        return (hasProp, initSignature)
    }

    // Parses the raw type out of a real `init(rawValue: <Type>)` signature (e.g. "Swift.Int" from
    // "init(rawValue: Swift.Int)"), stopping at the first top-level comma/closing bracket so a
    // multi-parameter initializer's trailing params aren't swept in. Returns nil if `rawValue:`
    // isn't present or has no type text after it.
    static func parseRawValueType(from signature: String) -> String? {
        guard let range = signature.range(of: "rawValue:") else { return nil }
        let scanner = String(signature[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        var typeStr = ""
        var depth = 0
        for char in scanner {
            if char == "(" || char == "<" {
                depth += 1
            } else if char == ")" || char == ">" {
                depth -= 1
                if depth < 0 { break }
            } else if char == "," && depth == 0 {
                break
            }
            typeStr.append(char)
        }
        let trimmed = typeStr.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    func effectiveMovedFromModule() -> String? {
        var cur: TypeNode? = self
        while let node = cur {
            if let moved = node.movedFromModule {
                return moved
            }
            cur = node.parent
        }
        return nil
    }

    func getGenericCount(parser: Parser?) -> Int {
        // A non-generic type has 0 generic params — used as the base case when walking
        // up the parent chain (e.g. a top-level type's "parent" is the module, which is
        // never generic). Only fall back to the historical default of 1 when the type
        // IS marked generic but we can't find a discovered count for it.
        guard isGeneric else { return 0 }
        guard let parser = parser else { return 1 }
        let enclosing = getEnclosingPath()
        let relativeName = enclosing.isEmpty ? name : enclosing + "." + name
        let fullPath1 = parser.defaultModule + "." + relativeName
        let fullPath2 = relativeName
        let resolvedPath = parser.resolvedRelativePath(for: self)
        if let inferredCount = parser.discoveredGenerics[fullPath1] {
            return inferredCount
        } else if let inferredCount = parser.discoveredGenerics[fullPath2] {
            return inferredCount
        } else if let inferredCount = parser.discoveredGenerics[parser.defaultModule + "." + resolvedPath] {
            return inferredCount
        } else if let inferredCount = parser.discoveredGenerics[resolvedPath] {
            return inferredCount
        } else if let origMod = effectiveMovedFromModule() {
            if let inferredCount = parser.discoveredGenerics[origMod + "." + relativeName] {
                return inferredCount
            } else if let inferredCount = parser.discoveredGenerics[origMod + "." + resolvedPath] {
                return inferredCount
            }
        }
        for origMod in parser.allMovedFromModules() {
            if let inferredCount = parser.discoveredGenerics[origMod + "." + relativeName] {
                return inferredCount
            } else if let inferredCount = parser.discoveredGenerics[origMod + "." + resolvedPath] {
                return inferredCount
            }
        }
        return 1
    }

    func getOwnGenericCount(parser: Parser?) -> Int {
        let total = getGenericCount(parser: parser)
        if let parentNode = parent {
            return max(0, total - parentNode.getGenericCount(parser: parser))
        }
        return total
    }

    func getParentGenericCount(parser: Parser?) -> Int {
        if let parentNode = parent {
            return parentNode.getGenericCount(parser: parser)
        }
        return 0
    }

    static func getDefaultValue(for type: String) -> String {
        var cleanType = type.trimmingCharacters(in: .whitespaces)
        // Strip @escaping / @autoclosure / @Sendable attributes
        while cleanType.hasPrefix("@") {
            if let spaceIdx = cleanType.firstIndex(of: " ") {
                cleanType = String(cleanType[cleanType.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            } else { break }
        }
        if cleanType.hasPrefix("Swift.") {
            cleanType = String(cleanType.dropFirst(6))
        }
        if cleanType.hasPrefix("Optional<") && cleanType.hasSuffix(">") || cleanType == "Any?" {
            return "nil"
        }
        // A trailing "?" is only the whole type's own optionality if it isn't actually
        // the optionality of a bare (unwrapped) function type's RETURN type, e.g.
        // "(String) -> [String: Int]?" is a non-optional closure returning an optional
        // dictionary, not an optional closure -- only "((String) -> Int)?" (paren-wrapped)
        // is genuinely an optional function type. Defer the decision to the closure-type
        // handling below when the type starts with "(".
        if cleanType.hasSuffix("?") && !cleanType.hasPrefix("(") {
            return "nil"
        }
        if cleanType == "Bool" {
            return "false"
        }
        if cleanType == "Int" || cleanType == "Double" || cleanType == "Float" || cleanType == "UInt64" || cleanType == "Int64" || cleanType == "UInt32" || cleanType == "Int32" {
            return "0"
        }
        if cleanType == "String" {
            return "\"\""
        }
        if cleanType.hasPrefix("Array<") || (cleanType.hasPrefix("[") && cleanType.hasSuffix("]") && !cleanType.contains(":")) {
            return "[]"
        }
        if cleanType.hasPrefix("Dictionary<") || (cleanType.hasPrefix("[") && cleanType.contains(":")) {
            return "[:]"
        }
        if cleanType.hasPrefix("Set<") {
            return "[]"
        }
        if cleanType == "()" || cleanType == "Void" || cleanType == "Swift.Void" {
            return ""
        }
        // Closure types: "(Args) -> ReturnType" or "(Args) throws -> ReturnType"
        if cleanType.hasPrefix("(") {
            // Find the matching closing paren for the argument list
            var depth = 0
            var closeParenIdx: String.Index? = nil
            var i = cleanType.startIndex
            while i < cleanType.endIndex {
                let ch = cleanType[i]
                if ch == "(" { depth += 1 }
                else if ch == ")" {
                    depth -= 1
                    if depth == 0 {
                        closeParenIdx = i
                        break
                    }
                }
                i = cleanType.index(after: i)
            }
            if let closeParen = closeParenIdx {
                let argsPart = String(cleanType[cleanType.index(after: cleanType.startIndex)..<closeParen])
                    .trimmingCharacters(in: .whitespaces)
                let afterParen = String(cleanType[cleanType.index(after: closeParen)...]).trimmingCharacters(in: .whitespaces)
                // A paren-wrapped function type immediately followed by "?"/"!" (e.g.
                // "((String) -> Int)?") is itself Optional, regardless of what's inside --
                // no need to unwrap further.
                if afterParen == "?" || afterParen == "!" {
                    return "nil"
                }
                // afterParen is "-> ReturnType" or "throws -> ReturnType"
                var retType = "Void"
                if let arrowRange = afterParen.range(of: "->") {
                    retType = String(afterParen[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
                let retDefault = getDefaultValue(for: retType)
                if retDefault.isEmpty {
                    return argsPart.isEmpty ? "{}" : "{ _ in }"
                } else if argsPart.isEmpty {
                    return "{ \(retDefault) }"
                } else {
                    return "{ _ in \(retDefault) }"
                }
            }
        }
        // Protocol existential: "any ProtocolName" or "any Module.ProtocolName"
        // Use a sentinel struct _Default_ProtocolName that will be emitted by postProcess.
        // A constrained existential ("any Protocol<Self.Assoc == Type>") carries a trailing
        // `<...>` clause that isn't part of the protocol's own name -- drop it first, or
        // splitting on "." picks up a piece of the constraint clause instead (e.g. "Content").
        if cleanType.hasPrefix("any ") {
            let rest = String(cleanType.dropFirst(4))
            let parts = rest.components(separatedBy: "&").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var bareType = parts.first(where: { $0 != "Sendable" && $0 != "Swift.Sendable" }) ?? parts.first ?? rest
            if let ltIdx = bareType.firstIndex(of: "<") {
                bareType = String(bareType[bareType.startIndex..<ltIdx])
            }
            let protoName = bareType.components(separatedBy: ".").last ?? bareType
            return "_Default_\(protoName)()"
        }
        return "dummyDefaultValue()"
    }

    init(name: String) {
        self.name = name
    }

    func getEnclosingPath() -> String {
        var path = [String]()
        var curr = parent
        while let p = curr {
            if p.parent != nil {
                path.insert(p.name, at: 0)
            }
            curr = p.parent
        }
        return path.joined(separator: ".")
    }

    func injectDefaultArguments(signature: String, methodName: String, isStatic: Bool, parser: Parser?) -> String {
        guard let parser = parser else { return signature }
        guard let openParen = signature.firstIndex(of: "(") else { return signature }
        // Find the matching close paren by depth to avoid matching tuple return types
        var depth = 0
        var closeParen: String.Index? = nil
        var idx = openParen
        while idx < signature.endIndex {
            if signature[idx] == "(" { depth += 1 }
            else if signature[idx] == ")" {
                depth -= 1
                if depth == 0 { closeParen = idx; break }
            }
            idx = signature.index(after: idx)
        }
        guard let closeParen = closeParen, openParen < closeParen else { return signature }

        let paramsStr = String(signature[signature.index(after: openParen)..<closeParen])
        // Split parameters by top-level commas
        let params = parser.splitTopLevelCommas(paramsStr)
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
        
        let defaultModule = parser.defaultModule
        let topMod = parser.getTopLevelModule(for: self)
        let enc = getEnclosingPath()
        let typeSuffix = (enc.isEmpty ? "" : enc + ".") + self.name
        let labelSuffix = "(\(labels.joined(separator: ":"))\(labels.isEmpty ? "" : ":"))"

        let candidateKeys = [
            "\(topMod).\(typeSuffix).\(methodName)\(labelSuffix)",
            "\(defaultModule).\(typeSuffix).\(methodName)\(labelSuffix)",
            "\(typeSuffix).\(methodName)\(labelSuffix)",
            "\(self.name).\(methodName)\(labelSuffix)"
        ]

        var indicesOpt: Set<Int>? = nil
        var matchedKey = ""
        for k in candidateKeys {
            if let idxs = parser.defaultArguments[k] {
                indicesOpt = idxs
                matchedKey = k
                break
            }
        }

        guard let indices = indicesOpt else {
            return signature
        }
        
        var newParams = [String]()
        for (i, param) in params.enumerated() {
            let trimmed = param.trimmingCharacters(in: .whitespaces)
            if indices.contains(i) {
                var defaultValue = "dummyDefaultValue()"
                if let colonIdx = trimmed.firstIndex(of: ":") {
                    let typePart = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                    defaultValue = TypeNode.getDefaultValue(for: typePart)
                    if ConfigManager.verbose { fputs("applyDefaultArguments key: \(matchedKey) typePart: '\(typePart)' resolved: '\(defaultValue)'\n", stderr) }
                }
                newParams.append("\(trimmed) = \(defaultValue)")
            } else {
                newParams.append(trimmed)
            }
        }
        
        let prefix = signature[...openParen]
        let suffix = signature[closeParen...]
        return String(prefix) + newParams.joined(separator: ", ") + String(suffix)
    }

    func escapeKeyword(_ name: String) -> String {
        let swiftKeywords: Set<String> = [
            "associatedtype", "class", "deinit", "enum", "extension", "fileprivate",
            "func", "import", "init", "inout", "internal", "let", "open", "operator",
            "private", "protocol", "public", "reinit", "static", "struct", "subscript",
            "typealias", "var", "break", "case", "continue", "default", "defer",
            "do", "else", "fallthrough", "for", "guard", "if", "in", "is", "repeat",
            "return", "switch", "where", "while", "as", "Any", "AnyObject", "catch",
            "false", "is", "nil", "rethrows", "super", "self", "Self", "throw", "throws",
            "true", "try", "Type", "Protocol"
        ]
        if swiftKeywords.contains(name) {
            return "`\(name)`"
        }
        return name
    }

    static func disambiguateDuplicateParameterNames(in signature: String) -> String {
        var angleDepth = 0
        var openParen: String.Index? = nil
        var idx = signature.startIndex
        while idx < signature.endIndex {
            let ch = signature[idx]
            if ch == "<" { angleDepth += 1 }
            else if ch == ">", angleDepth > 0 { angleDepth -= 1 }
            else if ch == "(" && angleDepth == 0 { openParen = idx; break }
            idx = signature.index(after: idx)
        }
        guard let open = openParen else { return signature }
        var pDepth = 0
        var aDepth = 0
        var bDepth = 0
        var closeParen: String.Index? = nil
        var scan = open
        while scan < signature.endIndex {
            let ch = signature[scan]
            if ch == "(" { pDepth += 1 }
            else if ch == ")" {
                pDepth -= 1
                if pDepth == 0 { closeParen = scan; break }
            } else if ch == "<" { aDepth += 1 }
            else if ch == ">", aDepth > 0 { aDepth -= 1 }
            else if ch == "[" { bDepth += 1 }
            else if ch == "]", bDepth > 0 { bDepth -= 1 }
            scan = signature.index(after: scan)
        }
        guard let close = closeParen else { return signature }
        let inner = String(signature[signature.index(after: open)..<close])
        if inner.trimmingCharacters(in: .whitespaces).isEmpty { return signature }

        // Split top-level commas
        var params = [String]()
        var start = inner.startIndex
        pDepth = 0; aDepth = 0; bDepth = 0
        var j = inner.startIndex
        while j < inner.endIndex {
            let ch = inner[j]
            if ch == "(" { pDepth += 1 }
            else if ch == ")", pDepth > 0 { pDepth -= 1 }
            else if ch == "<" { aDepth += 1 }
            else if ch == ">", aDepth > 0 { aDepth -= 1 }
            else if ch == "[" { bDepth += 1 }
            else if ch == "]", bDepth > 0 { bDepth -= 1 }
            else if ch == "," && pDepth == 0 && aDepth == 0 && bDepth == 0 {
                params.append(String(inner[start..<j]))
                start = inner.index(after: j)
            }
            j = inner.index(after: j)
        }
        params.append(String(inner[start..<inner.endIndex]))

        var seenBareLabels = Set<String>()
        var changed = false
        var newParams = [String]()
        for (pIdx, param) in params.enumerated() {
            let leadSpace = String(param.prefix(while: { $0 == " " || $0 == "\t" }))
            let trimmed = String(param.dropFirst(leadSpace.count))
            if let colonIdx = trimmed.firstIndex(of: ":") {
                let lhs = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                let rest = String(trimmed[colonIdx...])
                if !lhs.isEmpty && lhs != "_" && !lhs.contains(" ") && !lhs.contains("(") && !lhs.contains("<") {
                    if seenBareLabels.contains(lhs) {
                        newParams.append("\(leadSpace)\(lhs) _p\(pIdx)\(rest)")
                        changed = true
                        continue
                    }
                    seenBareLabels.insert(lhs)
                }
            }
            newParams.append(param)
        }
        guard changed else { return signature }
        return String(signature[...open]) + newParams.joined(separator: ",") + String(signature[close...])
    }

    static func defaultReturnValue(for type: String) -> String {
        var t = type.trimmingCharacters(in: .whitespaces)
        if let whereRange = t.range(of: " where ") {
            t = String(t[..<whereRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        if t == "Bool" { return "false" }
        if ["Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64"].contains(t) { return "0" }
        if ["Double", "Float", "Float16", "CGFloat"].contains(t) { return "0.0" }
        if t == "String" { return "\"\"" }
        if t == "StaticString" { return "\"\"" }
        if t.contains("->") {
            if (t.starts(with: "Optional<") && t.hasSuffix(">")) || t.hasSuffix(")?") {
                return "nil"
            }
            return "fatalError()"
        }
        if t.contains("some ") && ((t.starts(with: "Optional<") && t.hasSuffix(">")) || t.hasSuffix("?")) { return "fatalError()" }
        if (t.starts(with: "Optional<") && t.hasSuffix(">")) || t.hasSuffix("?") { return "nil" }
        if t.contains("some Sendable") {
            if t.starts(with: "[") && t.contains(":") && !t.starts(with: "[(") && t.hasSuffix("]") {
                return "[:] as \(t.replacingOccurrences(of: "some Sendable", with: "Int"))"
            }
            if t.starts(with: "[") && t.hasSuffix("]") {
                return "[] as \(t.replacingOccurrences(of: "some Sendable", with: "Int"))"
            }
        }
        if t.starts(with: "[[") && t.hasSuffix("]]") { return "[]" }
        if (t.starts(with: "Dictionary<") && t.hasSuffix(">")) || (t.starts(with: "[") && t.contains(":") && !t.starts(with: "[(") && t.hasSuffix("]")) { return "[:]" }
        // A "[" prefix normally means Array<...>, but a bracketed type can also be followed by
        // a member access, e.g. "[Any]?.Publisher" (Combine's Optional<[Any]>.Publisher) — that
        // is NOT itself an array literal type, so only match when the brackets are genuinely
        // the outermost/entire type (nothing trails the closing bracket but an optional "?").
        if (t.starts(with: "Array<") && t.hasSuffix(">")) || (t.starts(with: "[") && (t.hasSuffix("]") || t.hasSuffix("]?"))) { return "[]" }
        if t.starts(with: "Set<") && t.hasSuffix(">") { return "[]" }
        if t == "Void" || t == "()" { return "" }
        if t == "Data" { return "Data()" }
        if t.hasPrefix("AnySequence") { return "AnySequence([])" }
        return "fatalError()"
    }

    static let systemAssociatedTypes: [String: [String]] = [
        "Publisher": ["Output", "Failure"],
        "Subscriber": ["Input", "Failure"],
        "Subject": ["Output", "Failure"],
        "Scheduler": ["SchedulerTimeType", "SchedulerOptions"],
        "Collection": ["Element", "Index", "Iterator", "SubSequence"],
        "Sequence": ["Element", "Iterator"],
        "IteratorProtocol": ["Element"],
        "AsyncSequence": ["Element", "AsyncIterator"],
        "AsyncIteratorProtocol": ["Element"],
        "RawRepresentable": ["RawValue"],
        "Identifiable": ["ID"],
        "FormatStyle": ["FormatInput", "FormatOutput"],
        "_ObjectiveCBridgeable": ["_ObjectiveCType"],
        "DecodableWithConfiguration": ["DecodingConfiguration"],
        "DecodingConfigurationProviding": ["DecodingConfiguration"],
        "EncodableWithConfiguration": ["EncodingConfiguration"],
        "EncodingConfigurationProviding": ["EncodingConfiguration"],
        "DistributedActor": ["ActorSystem", "ID"],
        "SortComparator": ["Compared"],
        "TabContent": ["TabValue", "Body"],
        "TableRowContent": ["TableRowValue"],
        "ParseableFormatStyle": ["Strategy", "FormatInput", "FormatOutput"],
        "ParseStrategy": ["ParseInput", "ParseOutput"],
        "AppIntent": ["PerformResult"],
        "AppEntity": ["DefaultQuery", "ID"],
        "EntityQuery": ["Entity"],
        "DynamicOptionsProvider": ["DefaultValue", "Result"],
        "_IntentValue": ["ValueType", "UnwrappedType"]
    ]

    private func allowedAssocTypesByParam(for sig: String, constraintSuffix: String = "", parser: Parser?) -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        var combinedParts = [String]()
        if !constraintSuffix.isEmpty { combinedParts.append(constraintSuffix) }
        if let ec = effectiveEnclosingExtensionConstraint(), !ec.isEmpty { combinedParts.append(ec) }
        if !sig.isEmpty { combinedParts.append(sig) }
        if let manual = Self.manualGenericParameters[self.name] {
            for p in manual {
                combinedParts.append("\(p.letter): \(p.constraint)")
            }
        }
        let combined = combinedParts.joined(separator: " ")
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Z][0-9]?)\s*:\s*([A-Za-z_][A-Za-z0-9_.]*)"#, options: []) else {
            return result
        }
        let skipProtos: Set<String> = ["any", "some", "Sendable", "Copyable", "Escapable", "Equatable", "Hashable", "Codable", "AnyObject"]
        let ns = combined as NSString
        for match in regex.matches(in: combined, options: [], range: NSRange(location: 0, length: ns.length)) {
            let param = ns.substring(with: match.range(at: 1))
            let protoPath = ns.substring(with: match.range(at: 2))
            if skipProtos.contains(protoPath) { continue }
            let shortProto = protoPath.components(separatedBy: ".").last ?? protoPath
            if shortProto == "Identifiable" { continue }
            if let sys = Self.systemAssociatedTypes[shortProto] {
                result[param, default: []].formUnion(sys)
            }
            if let parser = parser, !parser.defaultModule.isEmpty,
               let modNode = parser.modules[parser.defaultModule] {
                if !protoPath.contains(".") || protoPath.hasPrefix(parser.defaultModule + ".") {
                    var segments = protoPath.components(separatedBy: ".")
                    if segments.first == parser.defaultModule {
                        segments.removeFirst()
                    }
                    var cur: TypeNode? = modNode
                    for seg in segments {
                        cur = cur?.nestedTypes[seg]
                    }
                    if let protoNode = cur, protoNode.kind == "protocol" {
                        result[param, default: []].formUnion(protoNode.getAllAssociatedTypes(parser: parser))
                    }
                }
            }
        }
        return result
    }

    static func localPropertyWrapperNames(in parser: Parser?) -> Set<String> {
        guard let parser = parser, !parser.defaultModule.isEmpty,
              let modNode = parser.modules[parser.defaultModule] else { return [] }
        let modPrefix = parser.defaultModule + "."
        var referencedDollarBases = Set<String>()
        func collectDollarBases(_ node: TypeNode) {
            for (k, m) in node.members {
                if case .property(let n, let t, _, _) = m, n.hasPrefix("$") || k.hasPrefix("$") || k.hasPrefix("static $") {
                    var base = t.trimmingCharacters(in: .whitespaces)
                    if let lt = base.firstIndex(of: "<") {
                        base = String(base[..<lt])
                    }
                    if base.hasPrefix(modPrefix) {
                        base = String(base.dropFirst(modPrefix.count))
                    }
                    if !base.isEmpty && !base.contains(".") {
                        referencedDollarBases.insert(base)
                    }
                }
            }
            for child in node.nestedTypes.values {
                collectDollarBases(child)
            }
        }
        collectDollarBases(modNode)

        var wrappers = Set<String>()
        func collectWrappers(_ node: TypeNode) {
            let hasWrappedInit = node.members.keys.contains { $0.hasPrefix("init(wrappedValue:") }
            if (node.kind == "struct" || node.kind == "class") &&
               hasWrappedInit &&
               node.members["wrappedValue"] != nil &&
               node.members["projectedValue"] != nil &&
               referencedDollarBases.contains(node.name) {
                wrappers.insert(node.name)
            }
            for child in node.nestedTypes.values {
                collectWrappers(child)
            }
        }
        collectWrappers(modNode)
        return wrappers
    }

    private func synthesizedPropertyWrapper(
        for propName: String,
        propType cleanT: String,
        isReadOnly: Bool,
        isStatic: Bool,
        finalKind: String,
        parser: Parser?
    ) -> (attr: String, initializer: String?)? {
        guard propName != "subscript", propName != "`subscript`" else { return nil }
        guard !cleanT.contains("some "), !cleanT.contains("repeat each "), !cleanT.contains("~") else { return nil }
        guard !self.storedMembers.contains(propName) else { return nil }
        let dollarKey = isStatic ? "static $\(propName)" : "$\(propName)"
        guard case .property(_, let rawProjType, _, let projStatic)? = self.members[dollarKey],
              projStatic == isStatic else {
            return nil
        }
        let projType = rawProjType.trimmingCharacters(in: .whitespaces)
        if isStatic {
            if projType.hasPrefix("Swift.TaskLocal<") || projType.hasPrefix("TaskLocal<") {
                let def = TypeNode.defaultReturnValue(for: cleanT)
                guard def != "fatalError()" && !def.isEmpty else { return nil }
                let baseT = cleanT.hasSuffix("?") ? String(cleanT.dropLast()) : cleanT
                let knownSendable: Set<String> = [
                    "Bool", "Swift.Bool", "Int", "Swift.Int", "Int8", "Int16", "Int32", "Int64",
                    "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "Double", "Swift.Double",
                    "Float", "Swift.Float", "String", "Swift.String", "UUID", "Foundation.UUID",
                    "Date", "Foundation.Date", "URL", "Foundation.URL", "Data", "Foundation.Data"
                ]
                let isLocalSendable = parser?.modules[parser?.defaultModule ?? ""]?.nestedTypes[baseT]?.hasConformance("Sendable") == true
                guard knownSendable.contains(baseT) || isLocalSendable else { return nil }
                return ("@TaskLocal", def)
            }
            return nil
        }
        let hasInit = self.members.values.contains {
            if case .initializer = $0 { return true }
            return false
        }
        if parser?.defaultModule != "Combine" && finalKind == "class" && hasInit &&
           (projType.hasPrefix("Combine.Published<") || projType.hasPrefix("Published<")) &&
           projType.hasSuffix(".Publisher") {
            return ("@Combine.Published", nil)
        }
        guard finalKind == "struct" || (finalKind == "class" && hasInit) else { return nil }
        if parser?.defaultModule != "SwiftUI" {
            if (projType.hasPrefix("SwiftUI.Binding<") || projType.hasPrefix("Binding<")) && !isReadOnly {
                return ("@SwiftUI.Binding", nil)
            }
            if (projType.hasPrefix("SwiftUI.ObservedObject<") || projType.hasPrefix("ObservedObject<")) &&
               projType.hasSuffix(".Wrapper") {
                return ("@SwiftUI.ObservedObject", nil)
            }
            if (projType.hasPrefix("SwiftUI.EnvironmentObject<") || projType.hasPrefix("EnvironmentObject<")) &&
               projType.hasSuffix(".Wrapper") {
                return ("@SwiftUI.EnvironmentObject", nil)
            }
        }
        if parser?.defaultModule != "AppIntents" {
            if projType.hasPrefix("AppIntents.EntityProperty<") || projType.hasPrefix("EntityProperty<") {
                return ("@AppIntents.EntityProperty", nil)
            }
            if projType.hasPrefix("AppIntents.IntentParameter<") || projType.hasPrefix("IntentParameter<") {
                return ("@AppIntents.IntentParameter", nil)
            }
        }
        if !projType.hasSuffix(".Publisher") && !projType.hasSuffix(".Wrapper"),
           let lt = projType.firstIndex(of: "<") {
            var baseName = String(projType[..<lt])
            let modPrefix = (parser?.defaultModule ?? "") + "."
            if !modPrefix.isEmpty && modPrefix != "." && baseName.hasPrefix(modPrefix) {
                baseName = String(baseName.dropFirst(modPrefix.count))
            }
            if !baseName.contains(".") && Self.localPropertyWrapperNames(in: parser).contains(baseName) {
                return ("@\(baseName)", nil)
            }
        }
        return nil
    }

    func getAllAssociatedTypes(parser: Parser?) -> Set<String> {
        var result = Set<String>()
        let shortName = name.components(separatedBy: ".").last ?? name
        if let systemTypes = TypeNode.systemAssociatedTypes[shortName] {
            result.formUnion(systemTypes)
        }
        
        for member in members.values {
            if case .associatedType(let code) = member {
                let parts = code.components(separatedBy: " ")
                if parts.count >= 2 {
                    let name = parts[1].replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces)
                    result.insert(name)
                }
            }
        }
        
        for conf in conformances {
            let cleanConf = conf.components(separatedBy: ".").last ?? conf
            if let systemTypes = TypeNode.systemAssociatedTypes[cleanConf] {
                result.formUnion(systemTypes)
            }
            if let parser = parser, let parentNode = parser.modules[parser.defaultModule]?.nestedTypes[cleanConf] {
                result.formUnion(parentNode.getAllAssociatedTypes(parser: parser))
            }
        }
        return result
    }

    // Infers a generic Publisher/Subscriber conformance's associated-type aliases (Output,
    // Failure, Input) from the same-type constraints already present on its own `receive`
    // method's where-clause — e.g. `receive<S>(subscriber: S) where S: Subscriber,
    // A.Failure == S.Failure, A.Output == S.Input` tells us `Output = A.Output` and
    // `Failure = A.Failure`. This generalizes the old Record-only hardcode to every Combine
    // Publisher/Subscriber type without needing a per-type-name table.
    func inferReceiveAssociatedTypes() -> [String: String] {
        var result = [String: String]()
        for member in members.values {
            guard case .method(let mName, let sig, _) = member, mName == "receive" || mName.hasPrefix("receive<") else { continue }
            guard sig.contains("subscriber:") else { continue }
            guard let whereRange = sig.range(of: " where ") else { continue }
            guard let subRange = sig.range(of: "subscriber: ") else { continue }
            var subParamStart = subRange.upperBound
            let modifiers = ["__owned ", "shared ", "inout "]
            for modifier in modifiers {
                if sig[subParamStart...].hasPrefix(modifier) {
                    subParamStart = sig.index(subParamStart, offsetBy: modifier.count)
                    break
                }
            }
            var subParam = ""
            for ch in sig[subParamStart...] {
                if ch.isLetter || ch.isNumber || ch == "_" { subParam.append(ch) } else { break }
            }
            guard !subParam.isEmpty else { continue }

            let whereClause = String(sig[whereRange.upperBound...])
            let constraints = splitWhereClauseConstraints(whereClause)
            for rawConstraint in constraints {
                let constraint = rawConstraint.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let eqRange = constraint.range(of: " == ") else { continue }
                let lhs = String(constraint[..<eqRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rhs = String(constraint[eqRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                for (assoc, other) in [(lhs, rhs), (rhs, lhs)] {
                    guard assoc.hasPrefix("\(subParam).") else { continue }
                    let subscriberAssoc = String(assoc.dropFirst(subParam.count + 1))
                    guard subscriberAssoc == "Input" || subscriberAssoc == "Failure" else { continue }
                    let ourAssoc = subscriberAssoc == "Input" ? "Output" : "Failure"
                    if result[ourAssoc] == nil, !other.isEmpty, other != subParam,
                       !other.contains(subParam) {
                        result[ourAssoc] = other
                    }
                }
            }
        }
        return result
    }

    func inferSubscriberAssociatedTypes() -> [String: String] {
        var result = [String: String]()
        for member in members.values {
            guard case .method(let mName, let sig, _) = member, mName == "receive" else { continue }
            if sig.contains("-> Subscribers.Demand") {
                if let openParen = sig.firstIndex(of: "("),
                   let closeParen = sig.firstIndex(of: ")"),
                   openParen < closeParen {
                    let paramList = String(sig[sig.index(after: openParen)..<closeParen])
                    let parts = paramList.components(separatedBy: ":")
                    let typePart = parts.last?.trimmingCharacters(in: .whitespaces) ?? paramList.trimmingCharacters(in: .whitespaces)
                    if !typePart.isEmpty && typePart != "Self" {
                        result["Input"] = typePart
                    }
                }
            }
            if sig.contains("completion:") {
                if let openAngle = sig.firstIndex(of: "<"),
                   let closeAngle = sig[openAngle...].firstIndex(of: ">") {
                    let failureType = String(sig[sig.index(after: openAngle)..<closeAngle]).trimmingCharacters(in: .whitespaces)
                    if !failureType.isEmpty && failureType != "Self" {
                        result["Failure"] = failureType
                    }
                }
            }
        }
        return result
    }

    private func splitWhereClauseConstraints(_ whereClause: String) -> [String] {
        var constraints = [String]()
        var current = ""
        var depth = 0
        for char in whereClause {
            if char == "(" || char == "<" || char == "[" {
                depth += 1
                current.append(char)
            } else if char == ")" || char == ">" || char == "]" {
                depth -= 1
                current.append(char)
            } else if char == "," && depth == 0 {
                constraints.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        if !current.isEmpty {
            constraints.append(current)
        }
        return constraints
    }

    func pruneInvalidSelfConstraints(from sig: String, parser: Parser?) -> String {
        guard sig.contains("Self.") else { return sig }
        
        let validAssoc = getAllAssociatedTypes(parser: parser)
        
        var baseSig = sig
        var whereClause = ""
        if let range = sig.range(of: " where ") {
            baseSig = String(sig[..<range.lowerBound])
            whereClause = String(sig[range.upperBound...])
        } else if let range = sig.range(of: "where ") {
            baseSig = String(sig[..<range.lowerBound])
            whereClause = String(sig[range.upperBound...])
        }
        
        guard !whereClause.isEmpty else { return sig }
        
        let constraints = whereClause.splitByCommaRespectingBrackets()
        var keptConstraints = [String]()
        for constraint in constraints {
            let trimmed = constraint.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            
            var hasInvalidSelf = false
            var searchRange = trimmed.startIndex..<trimmed.endIndex
            while let selfRange = trimmed.range(of: "Self.", options: [], range: searchRange) {
                let afterSelf = String(trimmed[selfRange.upperBound...])
                var assocName = ""
                for char in afterSelf {
                    if char.isLetter || char.isNumber || char == "_" {
                        assocName.append(char)
                    } else {
                        break
                    }
                }
                if !assocName.isEmpty && !validAssoc.contains(assocName) {
                    hasInvalidSelf = true
                    break
                }
                searchRange = selfRange.upperBound..<trimmed.endIndex
            }
            
            if !hasInvalidSelf {
                keptConstraints.append(trimmed)
            }
        }
        
        if keptConstraints.isEmpty {
            return baseSig
        } else {
            return baseSig + " where " + keptConstraints.joined(separator: ", ")
        }
    }

    // Scans `node`'s own members and recursively every nested type's members, collecting each
    // member's raw (un-simplified) type/signature string. Used by generateCode to detect implicit
    // protocol usage (e.g. a generic placeholder used as `<param>.Input`) across a type's entire
    // declared surface, not just its top-level members.
    private func collectRawSignatures(node: TypeNode) -> [String] {
        var sigs = [String]()
        for member in node.members.values {
            switch member {
            case .method(_, let sig, _): sigs.append(sig)
            case .property(_, let t, _, _): sigs.append(t)
            case .initializer(let sig): sigs.append(sig)
            case .associatedType(let sig): sigs.append(sig)
            case .enumCase(_, let payload, _):
                if let p = payload { sigs.append(p) }
            default: break
            }
        }
        for extMap in node.originallyDefinedInExtensions.values {
            for member in extMap.values {
                switch member {
                case .method(_, let sig, _): sigs.append(sig)
                case .property(_, let t, _, _): sigs.append(t)
                case .initializer(let sig): sigs.append(sig)
                case .associatedType(let sig): sigs.append(sig)
                case .enumCase(_, let payload, _):
                    if let p = payload { sigs.append(p) }
                default: break
                }
            }
        }
        for child in node.nestedTypes.values {
            sigs.append(contentsOf: collectRawSignatures(node: child))
        }
        return sigs
    }

    // True if some class anywhere under `node` (recursively) declares `name` as its base class --
    // i.e. this type (by that short `name`) has a known subclass somewhere in the parsed module
    // tree, so generateCode must not mark it `final`.
    private func hasKnownSubclass(named name: String, in node: TypeNode) -> Bool {
        if node.kind == "class", let base = node.baseClass {
            let cleanBase = base.components(separatedBy: ".").last ?? ""
            if cleanBase == name { return true }
        }
        for nested in node.nestedTypes.values {
            if hasKnownSubclass(named: name, in: nested) { return true }
        }
        return false
    }

    // True if any member container in `containers` has a member satisfying `predicate`. Shared by
    // generateCode's protocol-driven-synthesis checks, which differ only in which containers they
    // scan (`gatherMemberContainers()` vs. `gatherMemberContainers(includingConstrained: true)`).
    private func containerListHas(_ containers: [[String: MemberKind]], _ predicate: (MemberKind) -> Bool) -> Bool {
        containers.contains { $0.values.contains(where: predicate) }
    }

    static func findNestedType(path: String, in modNode: TypeNode, defaultModule: String) -> TypeNode? {
        var clean = path.trimmingCharacters(in: .whitespaces)
        if !defaultModule.isEmpty && clean.hasPrefix("\(defaultModule).") {
            clean = String(clean.dropFirst(defaultModule.count + 1))
        }
        let parts = clean.split(separator: ".").map(String.init)
        guard !parts.isEmpty else { return nil }
        var cur: TypeNode? = modNode
        for p in parts {
            cur = cur?.nestedTypes[p]
            if cur == nil { return nil }
        }
        return cur
    }

    static func findConformer(forProtocol rawProto: String, in container: TypeNode, defaultModule: String, prefix: String = "") -> String? {
        var cleanProto = rawProto.trimmingCharacters(in: .whitespaces)
        if !defaultModule.isEmpty && cleanProto.hasPrefix("\(defaultModule).") {
            cleanProto = String(cleanProto.dropFirst(defaultModule.count + 1))
        }
        let shortProto = cleanProto.components(separatedBy: ".").last ?? cleanProto
        for key in container.nestedTypes.keys.sorted() {
            guard let child = container.nestedTypes[key] else { continue }
            let path = prefix.isEmpty ? child.name : "\(prefix).\(child.name)"
            let matchesProto = child.conformances.contains { rawConf in
                var c = rawConf.trimmingCharacters(in: .whitespaces)
                while c.hasPrefix("any ") {
                    c = String(c.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                }
                return c == cleanProto ||
                       c == "\(defaultModule).\(cleanProto)" ||
                       c == shortProto ||
                       c.hasSuffix(".\(shortProto)")
            }
            if (child.kind == "struct" || child.kind == "enum" || child.kind == "class"),
               !child.isObjcBridged,
               !child.isGeneric,
               matchesProto {
                return path
            }
            if let nested = findConformer(forProtocol: cleanProto, in: child, defaultModule: defaultModule, prefix: path) {
                return nested
            }
        }
        return nil
    }

    // Replaces any of `placeholders` not present in `inScope` with `Any` in `s`. Generic
    // placeholder letters (A, B, C, ...) that escaped their originating type/method's own scope
    // (e.g. copied into a nested type's or default-argument's own signature text) have no meaning
    // there and must be erased rather than left dangling. Shared by generateCode's and
    // generateExtensions' several near-identical local "cleanScope" closures.
    private var hasStoredPropertiesForInit: Bool {
        !storedMembers.isEmpty || members.values.contains {
            if case .property(_, let ty, _, false) = $0 {
                return ty.contains("Mutex<") || ty.contains("Atomic<")
            }
            return false
        }
    }

    static let placeholderAlphabet = [
        "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
        "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z"
    ]

    static func genericPlaceholder(at index: Int) -> String {
        guard index >= 0 else { return "A" }
        if index < placeholderAlphabet.count { return placeholderAlphabet[index] }
        return "T\(index)"
    }

    private func eraseOutOfScopePlaceholders(_ s: String, inScope: Set<String>, placeholders: [String] = ["A", "B", "C", "D", "E", "F", "G"]) -> String {
        var res = s
        for p in placeholders {
            if !inScope.contains(p) {
                res = res.replaceWord(p, with: "Any")
            }
        }
        return res
    }

    // Precomputed once at the top of generateCode: the type's basic shape (kind, generic
    // scope, inheritance list, display name with generic params) before any member/body
    // rendering happens. Returns nil for generateCode's two early-return-"" cases (a name
    // containing a space, or an ObjC-bridged enum). Still mutates `self.members`/
    // `self.conformances` exactly as this logic always has -- only the *rendering* of that
    // state into `lines` moves to generateCode itself.
    private struct GenerateCodeHeader {
        let n: String
        let actualKind: String
        let finalKind: String
        let isProtocol: Bool
        let isEnum: Bool
        let inScope: Set<String>
        let selfReplaceWith: String
        let hasCases: Bool
        let hasPayloadCase: Bool
        let inheritance: String
        let typeName: String
        let displayTypeName: String
    }

    private func computeGenerateCodeHeader(nameOverride: String?, parser: Parser?) -> GenerateCodeHeader? {
        let n = nameOverride ?? name
        if n.contains(" ") { return nil }
        let actualKind = kind == "unknown" ? "struct" : kind
        var finalKind = actualKind
        if actualKind == "class" && (hasConformance("Actor") || hasConformance("Swift.Actor")) {
            finalKind = "actor"
        }
        if isObjcBridged && finalKind == "enum" {
            return nil
        }
        let isProtocol = actualKind == "protocol"
        let isEnum = actualKind == "enum"

        // Swift 6: protocols used as `any P` associated values in Sendable enums/structs
        // must themselves inherit Sendable. If this protocol is nested inside a Sendable
        // parent, propagate Sendable into the protocol's conformance list.
        if isProtocol, let parentNode = parent, parentNode.hasConformance("Sendable") {
            conformances.insert("Sendable")
        }
        
        if !isProtocol && !isEnum {
            var hasCatalogResource = false
            var hasManagedResource = false
            var hasIdentifiable = false
            for conf in conformances {
                let cleanConf = conf.trimmingCharacters(in: .whitespaces)
                if cleanConf == "CatalogResource" || cleanConf.hasPrefix("CatalogResource<") || cleanConf.hasPrefix("any CatalogResource") {
                    hasCatalogResource = true
                }
                if cleanConf == "ManagedResource" || cleanConf.hasPrefix("ManagedResource<") || cleanConf.hasPrefix("any ManagedResource") {
                    hasManagedResource = true
                }
                if cleanConf == "Identifiable" || cleanConf.hasPrefix("any Identifiable") {
                    hasIdentifiable = true
                }
            }
            if hasCatalogResource {
                if members["typealias A"] == nil && members["A"] == nil {
                    members["typealias A"] = .associatedType("public typealias A = Any")
                }
                if members["id"] == nil {
                    members["id"] = .property(name: "id", type: "String", isReadOnly: true, isStatic: false)
                }
                if members["inferenceProviders"] == nil {
                    members["inferenceProviders"] = .property(name: "inferenceProviders", type: "Set<InferenceProvider>", isReadOnly: true, isStatic: false)
                }
            }
            if hasManagedResource {
                if members["typealias A"] == nil && members["A"] == nil {
                    members["typealias A"] = .associatedType("public typealias A = Any")
                }
                if members["cost"] == nil {
                    members["cost"] = .property(name: "cost", type: "CostProfile", isReadOnly: true, isStatic: false)
                }
                if members["executionContexts"] == nil {
                    members["executionContexts"] = .property(name: "executionContexts", type: "Set<ExecutionContext>", isReadOnly: false, isStatic: false)
                }
                if members["dependencies"] == nil {
                    members["dependencies"] = .property(name: "dependencies", type: "Array<any ManagedResource>", isReadOnly: true, isStatic: false)
                }
                if members["runtimeInformation"] == nil {
                    members["runtimeInformation"] = .property(name: "runtimeInformation", type: "Array<ManagedRuntimeInformation>", isReadOnly: true, isStatic: false)
                }
            }
            if hasIdentifiable {
                if members["id"] == nil {
                    members["id"] = .property(name: "id", type: "String", isReadOnly: true, isStatic: false)
                }
            }
        }
        
        var inScope = Set<String>()
        var parentNode = parent
        while let currParent = parentNode {
            let parentOwnCount = currParent.getOwnGenericCount(parser: parser)
            let parentParentCount = currParent.getParentGenericCount(parser: parser)
            for i in 0..<parentOwnCount {
                let p = Self.genericPlaceholder(at: parentParentCount + i)
                inScope.insert(p)
            }
            parentNode = currParent.parent
        }
        var genericParamsList = ""
        if isGeneric {
            let ownCount = getOwnGenericCount(parser: parser)
            let parentCount = getParentGenericCount(parser: parser)
            if ownCount > 0 {
                var params = [String]()
                for i in 0..<ownCount {
                    let p = Self.genericPlaceholder(at: parentCount + i)
                    inScope.insert(p)
                    params.append(p)
                }
                genericParamsList = "<\(params.joined(separator: ", "))>"
            }
        }
        let selfReplaceWith = isProtocol ? "Self" : name + (isGeneric ? genericParamsList : "")
        for member in members.values {
            if case .associatedType(let code) = member {
                let parts = code.components(separatedBy: " ")
                if parts.count >= 2 {
                    inScope.insert(parts[1].replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces))
                }
            }
        }

        var inherits = [String]()
        if let base = baseClass {
            if (base == n || base == escapeKeyword(n)) && parent != nil && parent?.parent != nil,
               let dm = parser?.defaultModule, !dm.isEmpty {
                inherits.append("___SHIELDED_\(dm)___.\(base)")
            } else {
                inherits.append(base)
            }
        }
        
        var hasCases = false
        var hasPayloadCase = false
        for member in members.values {
            if case .enumCase(_, let payload, _) = member {
                hasCases = true
                if payload != nil { hasPayloadCase = true }
            }
        }

        // A `rawValue` member alone doesn't mean the enum has a compiler-synthesized raw
        // type: real protobuf-style enums (e.g. InternalSwiftProtobuf's
        // Google_Protobuf_NullValue) declare a case with an associated value (`UNRECOGNIZED
        // (_: Int)`) alongside a manually-implemented `rawValue`/`init(rawValue:)` pair —
        // Swift rejects `: Int, RawRepresentable` on such an enum outright ("enum with raw
        // type cannot have cases with arguments"), since raw-type inheritance requires EVERY
        // case to carry no payload. Confirmed via the real ABI: Google_Protobuf_NullValue's
        // conformance-descriptor set has no RawRepresentable witness table at all — rawValue
        // there is just an ordinary computed property.
        if isEnum, hasPayloadCase, let raw = rawType {
            conformances.remove(raw)
            let rawValueName = "rawValue"
            if !members.values.contains(where: {
                if case .property(let n, _, _, _) = $0 { return n == rawValueName }
                return false
            }) {
                members[rawValueName] = .property(name: rawValueName, type: raw, isReadOnly: true, isStatic: false)
            }
        } else if isEnum, let raw = rawType {
            var cleanRaw = raw.trimmingCharacters(in: .whitespaces)
            if cleanRaw.hasPrefix("any ") {
                cleanRaw = String(cleanRaw.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            }
            if cleanRaw.hasPrefix("Swift.") {
                cleanRaw = String(cleanRaw.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            }
            if Self.primitiveRawTypes.contains(cleanRaw) {
                inherits.append(raw)
            } else {
                // Non-primitive raw types (e.g., NSString in WorkoutKit) cannot appear in the enum
                // inheritance clause unless they are first; emit them as explicit RawRepresentable
                // with a `rawValue` property instead.
                conformances.remove(raw)
                let rawValueName = "rawValue"
                if !members.values.contains(where: {
                    if case .property(let n, _, _, _) = $0 { return n == rawValueName }
                    return false
                }) {
                    members[rawValueName] = .property(name: rawValueName, type: raw, isReadOnly: true, isStatic: false)
                }
            }
        }
        
        var cleanConformances = Set<String>()
        for conf in conformances {
            var clean = conf.trimmingCharacters(in: .whitespaces)
            var changed = true
            while changed {
                changed = false
                if clean.hasPrefix("any ") {
                    clean = String(clean.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    changed = true
                }
                if clean.hasPrefix("Swift.") {
                    clean = String(clean.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    changed = true
                }
            }
            if let parser = parser {
                let baseName = clean.stripGenericAngles()
                if parser.discoveredProtocols.contains(baseName) || 
                   parser.discoveredProtocols.contains(where: { $0.hasSuffix("." + baseName) }) ||
                   baseName.hasSuffix("_P") {
                    clean = baseName
                }
            }
            cleanConformances.insert(clean)
        }
        
        if cleanConformances.contains("Codable") {
            cleanConformances.remove("Decodable")
            cleanConformances.remove("Encodable")
        }
        if cleanConformances.contains("Decodable") && cleanConformances.contains("Encodable") {
            cleanConformances.remove("Decodable")
            cleanConformances.remove("Encodable")
            cleanConformances.insert("Codable")
        }
        if cleanConformances.contains("Hashable") {
            cleanConformances.remove("Equatable")
        }
        if baseClass == "NSObject" || baseClass == "NSManagedObject" {
            cleanConformances.remove("Equatable")
            cleanConformances.remove("Hashable")
        }
        if isEnum && !hasCases {
            cleanConformances.remove("Codable")
            cleanConformances.remove("Decodable")
            cleanConformances.remove("Encodable")
        }
        if cleanConformances.contains("~Copyable") || cleanConformances.contains("Swift.~Copyable") ||
           cleanConformances.contains("~Escapable") || cleanConformances.contains("Swift.~Escapable") {
            cleanConformances.remove("Codable")
            cleanConformances.remove("Decodable")
            cleanConformances.remove("Encodable")
            cleanConformances.remove("Hashable")
            cleanConformances.remove("Equatable")
            cleanConformances.remove("Comparable")
        }
        if actualKind == "protocol" &&
           self.constrainedExtensions.keys.contains(where: { $0.contains("~Copyable") || $0.contains("~Swift.Copyable") }) &&
           !cleanConformances.contains("~Copyable") && !cleanConformances.contains("Swift.~Copyable") {
            cleanConformances.insert("~Copyable")
        }
        self.conformances = cleanConformances
        inherits.append(contentsOf: cleanConformances.sorted())
        
        var inheritsList = inherits.map { t in
            var clean = t.trimmingCharacters(in: .whitespaces)
            if clean == "Error" || clean == "Swift.Error" {
                return "Swift.Error"
            }
            var changed = true
            while changed {
                changed = false
                if clean.hasPrefix("any ") {
                    clean = String(clean.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    changed = true
                }
                if clean.hasPrefix("Swift.") {
                    clean = String(clean.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    changed = true
                }
            }
            if let parser = parser {
                let baseName = clean.stripGenericAngles()
                if parser.discoveredProtocols.contains(baseName) ||
                   parser.discoveredProtocols.contains(where: { $0.hasSuffix("." + baseName) }) ||
                   baseName.hasSuffix("_P") {
                    clean = baseName
                }
                // simplifyType() (Parser.swift) strips a "defaultModule." prefix from a
                // conformance PERMANENTLY into this cached TypeNode's stored string, at the
                // module identity active when this type was FIRST parsed/enriched. When the same
                // cached node is later rendered again under a DIFFERENT defaultModule (a
                // dependency stub enriched once while building module X, then re-rendered while
                // building module Y — Stage B/C's state-swapped re-parse is reused across
                // multiple target builds), a now-bare name that isn't actually declared in Y's
                // own module needs its real qualifier restored, or it's unresolvable. Only the
                // BASE type name (no generics) is looked up; re-attach any stripped angle-bracket
                // suffix afterward.
                let bareBase = clean.stripGenericAngles()
                let ownModuleTypeExists = parser.modules[parser.defaultModule]?.nestedTypes[bareBase] != nil
                // A stdlib protocol name (e.g. "Sequence") is discovered under many modules'
                // own `discoveredProtocols` entries during a single generator run (its protocol
                // descriptor symbol appears in every framework that references it) -- picking
                // whichever module happened to be first in that set as the "owning module" would
                // wrongly qualify a bare stdlib name that should stay bare/Swift-prefixed only
                // via the ordinary stdlib-handling path below, not this cross-module lookup.
                let isWellKnownStdlibProtocol: Set<String> = ["Equatable", "Hashable", "Codable", "Decodable", "Encodable", "Sendable", "Error", "CustomStringConvertible", "Comparable", "Sequence", "Collection", "Strideable", "Numeric", "SignedNumeric", "AdditiveArithmetic", "FloatingPoint", "BinaryFloatingPoint", "LosslessStringConvertible", "CaseIterable", "RawRepresentable", "CodingKey", "LocalizedError", "~Copyable", "~Escapable", "IteratorProtocol", "AsyncSequence", "AsyncIteratorProtocol", "Actor", "AnyObject", "Identifiable", "AttributedStringKey"]
                if !ownModuleTypeExists, !isWellKnownStdlibProtocol.contains(bareBase), !bareBase.isEmpty, bareBase.first?.isUppercase == true,
                   let qualifiedMatch = parser.discoveredProtocols.first(where: { $0.hasSuffix("." + bareBase) }) {
                    let owningModule = String(qualifiedMatch.dropLast(bareBase.count + 1))
                    if !owningModule.isEmpty, owningModule != parser.defaultModule {
                        let suffix = clean.dropFirst(bareBase.count)
                        clean = "\(owningModule).\(bareBase)\(suffix)"
                    }
                }
            }
            if clean == "Error" {
                return "Swift.Error"
            }
            let cleanShort = clean.split(separator: ".").last.map(String.init) ?? clean
            let cleanOwner = clean.firstIndex(of: ".").map { String(clean[..<$0]) } ?? ""
            let isMovedLocal = !cleanOwner.isEmpty && (
                parser?.modules[cleanOwner]?.nestedTypes[cleanShort]?.movedFromModule == cleanOwner ||
                parser?.modules[parser?.defaultModule ?? ""]?.nestedTypes[cleanShort]?.movedFromModule == cleanOwner
            )
            let isSameModuleProto = cleanOwner.isEmpty ||
                cleanOwner == parser?.defaultModule ||
                cleanOwner == parser?.primaryTargetModule ||
                isMovedLocal
            if isSameModuleProto && (clean == n || clean == escapeKeyword(n) || cleanShort == n || cleanShort == escapeKeyword(n)) && parent != nil && parent?.parent != nil,
               let pm = parser, !pm.primaryTargetModule.isEmpty || !pm.defaultModule.isEmpty {
                let shieldMod = !pm.primaryTargetModule.isEmpty ? pm.primaryTargetModule : pm.defaultModule
                return "___SHIELDED_\(shieldMod)___.\(cleanShort)"
            }
            return clean
        }
        var seen = Set<String>()
        inheritsList = inheritsList.filter { seen.insert($0).inserted }
        if actualKind == "struct" || actualKind == "class" || actualKind == "enum" {
            // For custom float types (Float4, Float8, BFloat16) that explicitly conform to
            // numeric protocols in the TBD, we keep those conformances so the protocol
            // conformance descriptor symbols are generated. For all other types, these
            // protocols cause compiler errors because they require many protocol requirements
            // that our stubs cannot satisfy.
            let isCustomFloatType = ["Float4", "Float8", "BFloat16"].contains(n)
            let isSchedulerTimeType = n == "SchedulerTimeType" || n.hasSuffix(".SchedulerTimeType")
            let isStride = n == "Stride" || n.hasSuffix(".Stride")
            let isIterator = n == "Iterator" || n.hasSuffix(".Iterator") || n == "AsyncIterator" || n.hasSuffix(".AsyncIterator")
            var forbiddenProtocols: Set<String> = ["AdditiveArithmetic", "BinaryFloatingPoint",
                   "FloatingPoint", "Numeric", "SignedNumeric", "Strideable",
                   "BinaryInteger", "FixedWidthInteger", "SignedInteger", "UnsignedInteger",
                   "AsyncSequence", "AsyncIteratorProtocol", "IteratorProtocol",
                   "Sequence", "Collection", "BidirectionalCollection", "RandomAccessCollection", "MutableCollection", "RangeReplaceableCollection"]
            if isCustomFloatType {
                forbiddenProtocols = []
            } else if isSchedulerTimeType {
                forbiddenProtocols.remove("Strideable")
            } else if isStride {
                forbiddenProtocols.remove("SignedNumeric")
                forbiddenProtocols.remove("AdditiveArithmetic")
            } else if isIterator {
                forbiddenProtocols.remove("IteratorProtocol")
                forbiddenProtocols.remove("AsyncIteratorProtocol")
            }
            // Precompute the set of protocol-name suffixes TBD-recorded as conforming for OUR
            // type once, instead of rescanning parser.conformancesFromTBD (accumulated across the
            // WHOLE dependency-parse loop -- potentially thousands of entries) inside the filter
            // closure below, once per protocol in inheritsList. conformancesFromTBD entries are
            // always exactly "ShortType:ShortProto" (single colon, see Parser.swift's
            // conformancesFromTBD.insert("\(shortType):\(shortProto)")) with shortType always a
            // single dot-free segment (Parser.swift's own splitOnChar(".").last), so the old
            // `c.contains(".\(n):")` disjunct here could never actually match anything -- dead
            // code. Profiling found this scan itself (still O(all TBD conformances) despite the
            // once-per-type precompute) as generateCode's biggest remaining cost: even one pass
            // per type over a set that grows to thousands of entries across the whole dependency
            // parse loop adds up over every type rendered. conformancesFromTBDByType turns this
            // into an O(1) dictionary lookup instead.
            var matchingConformanceProtoNames = Set<String>()
            if let parser = parser {
                for c in parser.conformancesFromTBDByType[n] ?? [] {
                    if let colonIdx = c.lastIndex(of: ":") {
                        matchingConformanceProtoNames.insert(String(c[c.index(after: colonIdx)...]))
                    }
                }
            }
            inheritsList = inheritsList.filter { proto in
                let base = proto.replacingOccurrences(of: "Swift.", with: "").replacingOccurrences(of: "_Concurrency.", with: "")
                if matchingConformanceProtoNames.contains(base) || matchingConformanceProtoNames.contains(proto) {
                    return true
                }
                return !forbiddenProtocols.contains(proto) && !forbiddenProtocols.contains(base)
            }
            if isIterator {
                let hasAsyncNext = self.members.values.contains {
                    if case .method(let name, let sig, _) = $0 {
                        return name == "next" && sig.contains("async")
                    }
                    return false
                }
                let hasSyncNext = self.members.values.contains {
                    if case .method(let name, let sig, _) = $0 {
                        return name == "next" && !sig.contains("async")
                    }
                    return false
                }
                if hasAsyncNext || inheritsList.contains("AsyncIteratorProtocol") {
                    inheritsList = inheritsList.filter { $0 != "IteratorProtocol" && $0 != "Swift.IteratorProtocol" }
                    if !inheritsList.contains("AsyncIteratorProtocol") {
                        inheritsList.append("AsyncIteratorProtocol")
                    }
                } else if hasSyncNext && !inheritsList.contains("IteratorProtocol") {
                    inheritsList.append("IteratorProtocol")
                }
            }
        }
        if actualKind == "class" {
            // Strip Equatable, Hashable, and Codable — these generate extra conformance descriptors
            // that the TBD does not export for most class types.
            // Exception: keep them if the TBD actually exports the conformance Mc symbols.
            let ownConformanceEntries = parser?.conformancesFromTBDByType[n] ?? []
            let hasCodableMc = ownConformanceEntries.contains(where: { $0.hasSuffix(":Encodable") || $0.hasSuffix(":Decodable") })
            let hasHashableMc = ownConformanceEntries.contains("\(n):Hashable")
            let hasEquatableMc = ownConformanceEntries.contains("\(n):Equatable")
            var toStrip: Set<String> = ["Sendable"]
            if !hasHashableMc { toStrip.insert("Hashable") }
            if !hasEquatableMc { toStrip.insert("Equatable") }
            if !hasCodableMc { toStrip.formUnion(["Codable", "Encodable", "Decodable"]) }
            // NSObject already conforms to these via Foundation's own extension, so restating
            // them on a subclass is a redundant-conformance compile error, not just a stub gap.
            if baseClass == "NSObject" {
                toStrip.formUnion(["CustomStringConvertible", "CustomDebugStringConvertible"])
            }
            inheritsList = inheritsList.filter { !toStrip.contains($0.replacingOccurrences(of: "Swift.", with: "")) }
            
            let isActorReferencedProtocol: (String) -> Bool = { protoName in
                guard let parser = parser, let modNode = parser.modules[parser.defaultModule] else { return false }
                return modNode.nestedTypes.values.contains { actorNode in
                    guard actorNode.kind == "actor" || actorNode.hasConformance("Actor") || actorNode.hasConformance("Swift.Actor") else { return false }
                    return actorNode.conformances.contains { conf in
                        let confName = conf.replacingOccurrences(of: "any ", with: "").components(separatedBy: ".").last ?? conf
                        guard let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol" else { return false }
                        return pNode.members.values.contains { m in
                            switch m {
                            case .method(_, let sig, false):
                                return (sig.contains(" async ") || sig.contains(") async")) && sig.containsWord(protoName)
                            case .property(_, let ty, _, false):
                                return ty.containsWord(protoName)
                            default:
                                return false
                            }
                        }
                    }
                }
            }
            var needsUncheckedSendable = false
            for inheritsType in inheritsList {
                if inheritsType == "Sendable" || inheritsType.hasSuffix("Error") {
                    needsUncheckedSendable = true
                }
                if let parser = parser, let protoNode = parser.modules[parser.defaultModule]?.nestedTypes[inheritsType],
                   protoNode.conformances.contains("Sendable") || protoNode.conformsTransitively(to: "Sendable", parser: parser) || isActorReferencedProtocol(inheritsType) {
                    needsUncheckedSendable = true
                }
            }
            if needsUncheckedSendable {
                inheritsList.append("@unchecked Sendable")
            }
        }
        
        if let idx = inheritsList.firstIndex(of: "Sendable") {
            if !isProtocol {
                inheritsList[idx] = "@unchecked Sendable"
            }
        }
        if finalKind == "actor" {
            inheritsList = inheritsList.filter { $0 != "Actor" && $0 != "Swift.Actor" }
        }
        if (finalKind == "enum" || isProtocol) && !hasConformance("Sendable"),
           let parser = parser, let modNode = parser.modules[parser.defaultModule] {
            let referencedByActorAsyncProto: Bool
            if isProtocol {
                referencedByActorAsyncProto = modNode.nestedTypes.values.contains { actorNode in
                    guard actorNode.kind == "actor" || actorNode.hasConformance("Actor") || actorNode.hasConformance("Swift.Actor") else { return false }
                    return actorNode.conformances.contains { conf in
                        let confName = conf.replacingOccurrences(of: "any ", with: "").components(separatedBy: ".").last ?? conf
                        guard let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol" else { return false }
                        return pNode.members.values.contains { m in
                            switch m {
                            case .method(_, let sig, false):
                                return (sig.contains(" async ") || sig.contains(") async")) && sig.containsWord(self.name)
                            case .property(_, let ty, _, false):
                                return ty.containsWord(self.name)
                            default:
                                return false
                            }
                        }
                    }
                }
            } else {
                referencedByActorAsyncProto = modNode.nestedTypes.values.contains { actorNode in
                    guard actorNode.kind == "actor" || actorNode.hasConformance("Actor") || actorNode.hasConformance("Swift.Actor") else { return false }
                    return actorNode.conformances.contains { conf in
                        let confName = conf.replacingOccurrences(of: "any ", with: "").components(separatedBy: ".").last ?? conf
                        guard let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol" else { return false }
                        return pNode.members.values.contains { m in
                            if case .method(_, let sig, false) = m {
                                return (sig.contains(" async ") || sig.contains(") async")) && sig.containsWord(self.name)
                            }
                            return false
                        }
                    }
                }
            }
            if referencedByActorAsyncProto && !inheritsList.contains(where: { $0.contains("Sendable") }) {
                inheritsList.append(isProtocol ? "Sendable" : "@unchecked Sendable")
            }
        }
        let inheritance = inheritsList.isEmpty ? "" : ": " + inheritsList.joined(separator: ", ")
        
        let typeName = nameOverride ?? name
        var displayTypeName = escapeKeyword(typeName)
        if let manualParams = Self.manualGenericParameters[typeName],
           (typeName != "CatalogAsset" || parser?.defaultModule == "ModelCatalog") {
            let params = manualParams.map { "\($0.letter): \($0.constraint)" }
            displayTypeName += "<\(params.joined(separator: ", "))>"
            for p in manualParams { inScope.insert(p.letter) }
        } else if parser?.defaultModule == "Combine" && isGeneric && (typeName.contains("Sink") || typeName.contains("Record") || typeName.contains("Zip") || typeName.contains("CombineLatest") || typeName.contains("Merge") || typeName.contains("Sequence")) {
            let short = typeName.components(separatedBy: ".").last ?? typeName
            if short == "Sink" {
                displayTypeName += "<A, B: Error>"
                inScope.insert("A"); inScope.insert("B")
            } else if short == "Record" {
                displayTypeName += "<A, B: Error>"
                inScope.insert("A"); inScope.insert("B")
            } else if short.starts(with: "Zip") || short.starts(with: "CombineLatest") || short.starts(with: "Merge") {
                let count = getGenericCount(parser: parser)
                let placeholders = ["A", "B", "C", "D", "E", "F", "G", "H"]
                var params = [String]()
                for i in 0..<min(count, placeholders.count) {
                    let p = placeholders[i]
                    params.append("\(p): Publisher")
                    inScope.insert(p)
                }
                displayTypeName += "<\(params.joined(separator: ", "))>"
            } else if short == "Sequence" {
                // Qualified as Swift.Sequence (not bare "Sequence") so applyDiscoveredGenerics'
                // bare-word scanner — which sees a same-named struct declared elsewhere in the
                // generated code and treats every bare "Sequence" occurrence as a use site
                // needing <Any> args — skips this one (its dot-preceded-word guard).
                displayTypeName += "<A: Swift.Sequence, B: Error>"
                inScope.insert("A"); inScope.insert("B")
            } else {
                let count = getGenericCount(parser: parser)
                let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
                var params = [String]()
                for i in 0..<min(count, placeholders.count) {
                    let p = placeholders[i]
                    params.append(p)
                    inScope.insert(p)
                }
                displayTypeName += "<\(params.joined(separator: ", "))>"
            }
        } else if isProtocol && !displayTypeName.contains("<"), let parser = parser, let primaryAssoc = parser.primaryAssociatedTypeNames[name] ?? parser.primaryAssociatedTypeNames[name.components(separatedBy: ".").last ?? name] {
            displayTypeName += "<\(primaryAssoc)>"
            inScope.insert(primaryAssoc)
        } else if isGeneric && !isProtocol && !displayTypeName.contains("<") {
            let count = getGenericCount(parser: parser)

            var assocTypes = [String]()
            for member in members.values {
                if case .associatedType(let code) = member {
                    let parts = code.components(separatedBy: " ")
                    if parts.count >= 2 {
                        let cleaned = parts[1].components(separatedBy: ":").first!.trimmingCharacters(in: .whitespaces)
                        assocTypes.append(cleaned)
                    }
                }
            }
            let sortedAssoc = assocTypes.sorted()

            // A generic param used elsewhere in this type's own (raw, pre-cleanup) member
            // signatures as `<param>.Output` or `<param>.Failure` must itself conform to
            // Publisher for those associated-type accesses to resolve — this is how Combine's
            // publisher-wrapping types (RemoveDuplicates<A>, ReplaceEmpty<A>, Reduce<A, B>, ...)
            // constrain their upstream generic params without a per-type-name table. Likewise
            // `<param>.Input` implies Subscriber. This applies even to internal helper types
            // that don't themselves declare a Publisher/Subscriber conformance (e.g.
            // AnySubscriberBox<A> uses A.Input/A.Failure without conforming to anything).
            var placeholdersNeedingPublisher = Set<String>()
            var placeholdersNeedingSubscriber = Set<String>()
            var placeholdersNeedingScheduler = Set<String>()
            // TabularData's FilledColumn<A> uses A.WrappedElement/A.Index without declaring
            // `where A: OptionalColumnProtocol` anywhere reconstructable from demangled symbol
            // text (the constraint lives in generic-requirement metadata swift-demangle doesn't
            // surface) — same inference approach as Publisher/Subscriber/Scheduler above.
            var placeholdersNeedingOptionalColumnProtocol = Set<String>()
            // Network's UpperHarness<A>/LowerHarness<A> use A.PairedLinkage (the associated type
            // declared on ProtocolLinkage) without a reconstructable `where A: ...` clause — same
            // inference approach as Publisher/Subscriber/Scheduler above. Which protocol A must
            // conform to depends on which handler protocol this type itself conforms to: a type
            // conforming to UpperProtocolHandler needs its own PairedLinkage-referencing param to
            // be UpperProtocolLinkage (UpperProtocolHandler.LowerProtocol: LowerProtocolLinkage is
            // UpperProtocolLinkage.PairedLinkage), while LowerProtocolHandler/BottomProtocolHandler
            // needs LowerProtocolLinkage (mirror relationship). Fall back to the common ancestor
            // ProtocolLinkage when neither conformance is present.
            let protocolLinkageBound: String
            if hasConformance("UpperProtocolHandler") {
                protocolLinkageBound = "UpperProtocolLinkage"
            } else if hasConformance("LowerProtocolHandler") || hasConformance("BottomProtocolHandler") {
                protocolLinkageBound = "LowerProtocolLinkage"
            } else {
                protocolLinkageBound = "ProtocolLinkage"
            }
            var placeholdersNeedingProtocolLinkage = Set<String>()
            let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
            var placeholdersInferredBounds: [String: String] = [:]
            func addBound(_ param: String, _ bound: String) {
                let cleanBound = bound.trimmingCharacters(in: .whitespaces)
                guard !cleanBound.isEmpty else { return }
                let shortNew = cleanBound.components(separatedBy: ".").last ?? cleanBound
                if let existing = placeholdersInferredBounds[param] {
                    let existingParts = existing.components(separatedBy: "&").map { $0.trimmingCharacters(in: .whitespaces) }
                    let existingShorts = existingParts.map { $0.components(separatedBy: ".").last ?? $0 }
                    if existingParts.contains(cleanBound) || existingShorts.contains(shortNew) {
                        return
                    }
                    if shortNew == "Equatable" && (existingShorts.contains("Hashable") || existingShorts.contains("Comparable")) {
                        return
                    }
                    placeholdersInferredBounds[param] = "\(existing) & \(cleanBound)"
                } else {
                    placeholdersInferredBounds[param] = cleanBound
                }
            }
            let localProtocols: [TypeNode] = {
                guard let parser = parser, parser.defaultModule != "Combine",
                      let modNode = parser.modules[parser.defaultModule] else { return [] }
                return modNode.nestedTypes.values.filter { $0.kind == "protocol" }
            }()
            let hasLocalInputOutputProtocols = localProtocols.contains { pNode in
                let assocs = pNode.getAllAssociatedTypes(parser: parser)
                return assocs.contains("Input") && assocs.contains("Output")
            }
            var allRawSigs = collectRawSignatures(node: self)
            for child in nestedTypes.values {
                allRawSigs.append(contentsOf: collectRawSignatures(node: child))
            }
            for rawSig in allRawSigs {
                for p in placeholders {
                    if rawSig.contains("\(p).Output") || rawSig.contains("\(p).Failure") {
                        if !hasLocalInputOutputProtocols || hasConformance("Publisher") || rawSig.contains("\(p).Failure") {
                            placeholdersNeedingPublisher.insert(p)
                        }
                    }
                    if rawSig.contains("\(p).Input") {
                        if !hasLocalInputOutputProtocols || hasConformance("Subscriber") || rawSig.contains("\(p).Failure") {
                            placeholdersNeedingSubscriber.insert(p)
                        }
                    }
                    if rawSig.contains("\(p).SchedulerTimeType") || rawSig.contains("\(p).SchedulerOptions") {
                        placeholdersNeedingScheduler.insert(p)
                    }
                    if rawSig.contains("\(p).WrappedElement") {
                        placeholdersNeedingOptionalColumnProtocol.insert(p)
                    }
                    if rawSig.contains("\(p).PairedLinkage") {
                        placeholdersNeedingProtocolLinkage.insert(p)
                    }
                    if rawSig.contains("Measurement<\(p)>") && placeholdersInferredBounds[p] == nil {
                        placeholdersInferredBounds[p] = "Foundation.Unit"
                    }
                    if rawSig.range(of: "(?<![A-Za-z0-9_])\(p)\\.ContentState(?![A-Za-z0-9_])", options: .regularExpression) != nil &&
                       placeholdersInferredBounds[p] == nil &&
                       (parser?.referencedModules.contains("ActivityKit") == true || parser?.defaultModule == "ActivityKit") {
                        placeholdersInferredBounds[p] = "ActivityKit.ActivityAttributes"
                    }
                    if (rawSig.contains("Set<\(p)>") || rawSig.contains("Swift.Set<\(p)>") ||
                        rawSig.contains("Set<\(p)?>") || rawSig.contains("Swift.Set<\(p)?>") ||
                        rawSig.contains("[\(p) :") || rawSig.contains("[\(p):") ||
                        rawSig.contains("[\(p)? :") || rawSig.contains("[\(p)?:") ||
                        rawSig.contains("Dictionary<\(p),") || rawSig.contains("Swift.Dictionary<\(p),") ||
                        rawSig.contains("Dictionary<\(p)?,") || rawSig.contains("Swift.Dictionary<\(p)?,")) &&
                       placeholdersInferredBounds[p] == nil {
                        placeholdersInferredBounds[p] = "Swift.Hashable"
                    }
                    if (rawSig.contains("Range<\(p)>") || rawSig.contains("ClosedRange<\(p)>") ||
                        rawSig.contains("PartialRangeFrom<\(p)>") || rawSig.contains("PartialRangeThrough<\(p)>") ||
                        rawSig.contains("PartialRangeUpTo<\(p)>")) &&
                       placeholdersInferredBounds[p] == nil {
                        placeholdersInferredBounds[p] = "Swift.Comparable"
                    }
                    if rawSig.range(of: "(?<![A-Za-z0-9_])\(p)\\.(?:Swift\\.(?:Collection|Sequence)\\.)?Element(?![A-Za-z0-9_])", options: .regularExpression) != nil &&
                       placeholdersInferredBounds[p] == nil {
                        placeholdersInferredBounds[p] = hasConformance("AsyncSequence") ? "Swift.AsyncSequence" : "Swift.Sequence"
                    }
                    if rawSig.range(of: "(?<![A-Za-z0-9_])\(p)\\.(?:Swift\\.Collection\\.)?Index(?![A-Za-z0-9_])", options: .regularExpression) != nil &&
                       (placeholdersInferredBounds[p] == nil || placeholdersInferredBounds[p] == "Swift.Sequence") {
                        placeholdersInferredBounds[p] = "Swift.Collection"
                    }
                    if placeholdersInferredBounds[p] == nil, let parser = parser, !parser.defaultModule.isEmpty,
                       let modNode = parser.modules[parser.defaultModule] {
                        let refRegex = try? NSRegularExpression(pattern: "\\b([A-Za-z_][A-Za-z0-9_.]*)<\(p)>", options: [])
                        let nsSig = rawSig as NSString
                        for m in refRegex?.matches(in: rawSig, options: [], range: NSRange(location: 0, length: nsSig.length)) ?? [] {
                            let refName = nsSig.substring(with: m.range(at: 1))
                            let lastSeg = refName.split(separator: ".").last.map(String.init) ?? refName
                            func findLocal(_ name: String, in parent: TypeNode) -> TypeNode? {
                                if let direct = parent.nestedTypes[name] { return direct }
                                for child in parent.nestedTypes.values {
                                    if let found = findLocal(name, in: child) { return found }
                                }
                                return nil
                            }
                            if let targetNode = findLocal(lastSeg, in: modNode), targetNode.name != self.name {
                                let targetSigs = targetNode.members.values.compactMap { m -> String? in
                                    switch m {
                                    case .property(_, let ty, _, _): return ty
                                    case .method(_, let sg, _): return sg
                                    case .initializer(let sg): return sg
                                    default: return nil
                                    }
                                }.joined(separator: " ")
                                if targetSigs.contains("Set<A>") || targetSigs.contains("Dictionary<A,") || targetSigs.contains("[A :") || targetSigs.contains("[A:") {
                                    placeholdersInferredBounds[p] = "Swift.Hashable"
                                    break
                                }
                            }
                        }
                    }
                }
                for errWrapper in ["Result<", "CheckedContinuation<", "UnsafeContinuation<", "AsyncThrowingStream<", "ThrowingTaskGroup<"] {
                    guard rawSig.contains(errWrapper) else { continue }
                    var resSearch = rawSig.startIndex
                    while let resRange = rawSig.range(of: errWrapper, range: resSearch..<rawSig.endIndex) {
                        // Ensure word boundary before the wrapper name (avoid matching e.g. `MyResult<`).
                        if resRange.lowerBound > rawSig.startIndex {
                            let prev = rawSig[rawSig.index(before: resRange.lowerBound)]
                            if prev.isLetter || prev.isNumber || prev == "_" {
                                resSearch = resRange.upperBound
                                continue
                            }
                        }
                        let openAngle = rawSig.index(before: resRange.upperBound)
                        var depth = 0
                        var scan = openAngle
                        var closeIdx: String.Index? = nil
                        while scan < rawSig.endIndex {
                            if rawSig[scan] == "<" { depth += 1 }
                            else if rawSig[scan] == ">" {
                                depth -= 1
                                if depth == 0 { closeIdx = scan; break }
                            }
                            scan = rawSig.index(after: scan)
                        }
                        if let close = closeIdx {
                            let argsStr = String(rawSig[rawSig.index(after: openAngle)..<close])
                            let args = argsStr.splitByCommaRespectingBrackets().map { $0.trimmingCharacters(in: .whitespaces) }
                            if args.count == 2 {
                                let errArg = args[1]
                                if placeholders.contains(errArg) && placeholdersInferredBounds[errArg] == nil {
                                    placeholdersInferredBounds[errArg] = "Swift.Error"
                                }
                            }
                        }
                        resSearch = resRange.upperBound
                    }
                }
                if let parser = parser {
                    var searchIdx = rawSig.startIndex
                    while let dotIdx = rawSig[searchIdx...].firstIndex(of: ".") {
                        var modStart = dotIdx
                        while modStart > rawSig.startIndex {
                            let prev = rawSig.index(before: modStart)
                            let c = rawSig[prev]
                            if c.isLetter || c.isNumber || c == "_" { modStart = prev } else { break }
                        }
                        let modName = String(rawSig[modStart..<dotIdx])
                        var typeEnd = rawSig.index(after: dotIdx)
                        while typeEnd < rawSig.endIndex {
                            let c = rawSig[typeEnd]
                            if c.isLetter || c.isNumber || c == "_" { typeEnd = rawSig.index(after: typeEnd) } else { break }
                        }
                        let extTypeName = String(rawSig[rawSig.index(after: dotIdx)..<typeEnd])
                        if !modName.isEmpty && !extTypeName.isEmpty && modName != parser.defaultModule && modName != "Swift" && typeEnd < rawSig.endIndex && rawSig[typeEnd] == "<" {
                            var depth = 0
                            var scan = typeEnd
                            var closeIdx: String.Index? = nil
                            while scan < rawSig.endIndex {
                                if rawSig[scan] == "<" { depth += 1 }
                                else if rawSig[scan] == ">" {
                                    depth -= 1
                                    if depth == 0 { closeIdx = scan; break }
                                }
                                scan = rawSig.index(after: scan)
                            }
                            if let close = closeIdx {
                                let argsStr = String(rawSig[rawSig.index(after: typeEnd)..<close])
                                let args = argsStr.splitByCommaRespectingBrackets().map { $0.trimmingCharacters(in: .whitespaces) }
                                if let info = parser.externalTypeGenericInfo(module: modName, typeName: extTypeName) {
                                    for (argIdx, arg) in args.enumerated() where placeholders.contains(arg) {
                                        if let bounds = info.constraints[argIdx],
                                           let firstBound = bounds.first(where: { $0 != "Swift.Sendable" && $0 != "Sendable" }) {
                                            if placeholdersInferredBounds[arg] == nil {
                                                let boundMod = firstBound.components(separatedBy: ".").first ?? ""
                                                if boundMod == "SwiftUICore" && !parser.referencedModules.contains("SwiftUICore") {
                                                    placeholdersInferredBounds[arg] = firstBound.replacingOccurrences(of: "SwiftUICore.", with: "SwiftUI.")
                                                } else {
                                                    placeholdersInferredBounds[arg] = firstBound
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        searchIdx = rawSig.index(after: dotIdx)
                    }
                }
            }
            if let parser = parser, !conformances.isEmpty {
                for conf in conformances {
                    var protoName = conf.trimmingCharacters(in: .whitespaces)
                    if protoName.hasPrefix("any ") { protoName = String(protoName.dropFirst(4)) }
                    if !parser.defaultModule.isEmpty && protoName.hasPrefix("\(parser.defaultModule).") {
                        protoName = String(protoName.dropFirst(parser.defaultModule.count + 1))
                    }
                    if let protoNode = parser.modules[parser.defaultModule]?.nestedTypes[protoName], protoNode.kind == "protocol" {
                        var assocBounds = [String: String]()
                        for pMember in protoNode.members.values {
                            guard case .associatedType(let assoc) = pMember else { continue }
                            var decl = assoc.trimmingCharacters(in: .whitespaces)
                            if decl.hasPrefix("associatedtype ") {
                                decl = String(decl.dropFirst("associatedtype ".count))
                            }
                            if let whereRange = decl.range(of: " where ") {
                                decl = String(decl[..<whereRange.lowerBound])
                            }
                            if let colonIdx = decl.firstIndex(of: ":") {
                                let aName = String(decl[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                                let aBound = String(decl[decl.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                                if !aName.isEmpty && !aBound.isEmpty {
                                    assocBounds[aName] = aBound
                                }
                            }
                        }
                        if !assocBounds.isEmpty {
                            func findLocalNode(_ name: String, in parent: TypeNode) -> TypeNode? {
                                if let direct = parent.nestedTypes[name] { return direct }
                                for child in parent.nestedTypes.values {
                                    if let found = findLocalNode(name, in: child) { return found }
                                }
                                return nil
                            }
                            func propagateContainerBounds(_ retType: String, bound: String) {
                                let t = retType.trimmingCharacters(in: .whitespaces)
                                if placeholders.contains(t) {
                                    addBound(t, bound)
                                    return
                                }
                                if t.hasPrefix("[") && t.hasSuffix("]") {
                                    let inner = String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                                    if let colon = inner.firstIndex(of: ":") {
                                        let k = String(inner[..<colon]).trimmingCharacters(in: .whitespaces)
                                        let v = String(inner[inner.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                                        if placeholders.contains(k) { addBound(k, "Swift.Hashable"); addBound(k, bound) }
                                        if placeholders.contains(v) { addBound(v, bound) }
                                    } else if placeholders.contains(inner) {
                                        addBound(inner, bound)
                                    }
                                    return
                                }
                                if let lt = t.firstIndex(of: "<"), t.hasSuffix(">") {
                                    let base = String(t[..<lt]).trimmingCharacters(in: .whitespaces)
                                    let shortBase = base.split(separator: ".").last.map(String.init) ?? base
                                    let argStr = String(t[t.index(after: lt)..<t.index(before: t.endIndex)]).trimmingCharacters(in: .whitespaces)
                                    if (shortBase == "Set" || shortBase == "Array") && placeholders.contains(argStr) {
                                        if shortBase == "Set" { addBound(argStr, "Swift.Hashable") }
                                        addBound(argStr, bound)
                                        return
                                    }
                                    if shortBase == "EffectiveActivityCategoryPolicy" && placeholders.contains(argStr) {
                                        addBound(argStr, "Swift.Hashable")
                                    }
                                    if placeholders.contains(argStr),
                                       let modNode = parser.modules[parser.defaultModule],
                                       let targetNode = findLocalNode(shortBase, in: modNode) {
                                        for extKey in targetNode.constrainedExtensions.keys where extKey.contains(bound) {
                                            let boundRegex = try? NSRegularExpression(pattern: #":\s*([A-Za-z_][A-Za-z0-9_.]*)"#, options: [])
                                            let nsKey = extKey as NSString
                                            for m in boundRegex?.matches(in: extKey, options: [], range: NSRange(location: 0, length: nsKey.length)) ?? [] {
                                                let b = nsKey.substring(with: m.range(at: 1))
                                                addBound(argStr, b)
                                            }
                                        }
                                        let targetSigs = targetNode.members.values.compactMap { m -> String? in
                                            switch m {
                                            case .property(_, let ty, _, _): return ty
                                            case .method(_, let sg, _): return sg
                                            default: return nil
                                            }
                                        }.joined(separator: " ")
                                        if targetSigs.contains("Set<") || targetSigs.contains("Dictionary<") || targetSigs.contains("Token<A>") {
                                            addBound(argStr, "Swift.Hashable")
                                        }
                                        if targetSigs.contains("A.Element") || (targetNode.hasConformance("IteratorProtocol") && targetSigs.contains(".Element")) {
                                            addBound(argStr, "Swift.Sequence")
                                        }
                                    }
                                }
                            }
                            func extractWrapperSpecs(from sig: String) -> [(wrapper: String, args: [String])] {
                                guard let whereRange = sig.range(of: " where ") else { return [] }
                                let clause = String(sig[whereRange.upperBound...])
                                var specs = [(wrapper: String, args: [String])]()
                                for constraint in clause.splitByCommaRespectingBrackets() {
                                    guard let eqRange = constraint.range(of: "==") else { continue }
                                    let sides = [
                                        String(constraint[..<eqRange.lowerBound]).trimmingCharacters(in: .whitespaces),
                                        String(constraint[eqRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                                    ]
                                    for side in sides {
                                        guard let lt = side.firstIndex(of: "<"), side.hasSuffix(">") else { continue }
                                        let wrapper = String(side[..<lt]).trimmingCharacters(in: .whitespaces)
                                        let shortWrapper = wrapper.components(separatedBy: ".").last ?? wrapper
                                        let argBody = String(side[side.index(after: lt)..<side.index(before: side.endIndex)])
                                        let args = argBody.splitByCommaRespectingBrackets().map { $0.trimmingCharacters(in: .whitespaces) }
                                        if !shortWrapper.isEmpty && !args.isEmpty {
                                            specs.append((wrapper: shortWrapper, args: args))
                                        }
                                    }
                                }
                                return specs
                            }
                            for pMember in protoNode.members.values {
                                switch pMember {
                                case .method(let pmName, let pmSig, let pmStatic):
                                    if let arrow = pmSig.range(of: "->", options: .backwards) {
                                        var pRet = String(pmSig[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
                                        if pRet.hasPrefix("Self.") { pRet = String(pRet.dropFirst(5)) }
                                        else if pRet.hasPrefix("A.") { pRet = String(pRet.dropFirst(2)) }
                                        if let bound = assocBounds[pRet] {
                                            for sMember in self.members.values {
                                                if case .method(let smName, let smSig, let smStatic) = sMember,
                                                   smName == pmName && smStatic == pmStatic,
                                                   let sArrow = smSig.range(of: "->", options: .backwards) {
                                                    let sRet = String(smSig[sArrow.upperBound...]).trimmingCharacters(in: .whitespaces)
                                                    propagateContainerBounds(sRet, bound: bound)
                                                }
                                            }
                                        }
                                    }
                                    let pSpecs = extractWrapperSpecs(from: pmSig)
                                    if !pSpecs.isEmpty {
                                        let pmBase = pmName.split(separator: "<", maxSplits: 1).first.map(String.init) ?? pmName
                                        for pSpec in pSpecs {
                                            for (argIdx, pArg) in pSpec.args.enumerated() {
                                                var strippedArg = pArg
                                                if strippedArg.hasPrefix("Self.") { strippedArg = String(strippedArg.dropFirst(5)) }
                                                else if strippedArg.hasPrefix("A.") { strippedArg = String(strippedArg.dropFirst(2)) }
                                                guard let bound = assocBounds[strippedArg] else { continue }
                                                for sMember in self.members.values {
                                                    guard case .method(let smName, let smSig, let smStatic) = sMember,
                                                          smStatic == pmStatic,
                                                          (smName.split(separator: "<", maxSplits: 1).first.map(String.init) ?? smName) == pmBase else { continue }
                                                    for sSpec in extractWrapperSpecs(from: smSig) where sSpec.wrapper == pSpec.wrapper && argIdx < sSpec.args.count {
                                                        let cArg = sSpec.args[argIdx]
                                                        if placeholders.contains(cArg) {
                                                            addBound(cArg, bound)
                                                        } else if (bound == "Equatable" || bound == "Swift.Equatable"),
                                                                  let lt = cArg.firstIndex(of: "<"), cArg.hasSuffix(">") {
                                                            let innerBody = String(cArg[cArg.index(after: lt)..<cArg.index(before: cArg.endIndex)])
                                                            for innerArg in innerBody.splitByCommaRespectingBrackets() {
                                                                let trimmedInner = innerArg.trimmingCharacters(in: .whitespaces)
                                                                if placeholders.contains(trimmedInner) {
                                                                    addBound(trimmedInner, bound)
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                case .property(let ppName, var ppType, _, let ppStatic):
                                    var initPPType = ppType
                                    if initPPType.hasPrefix("Self.") { initPPType = String(initPPType.dropFirst(5)) }
                                    else if initPPType.hasPrefix("A.") { initPPType = String(initPPType.dropFirst(2)) }
                                    if ppType.hasPrefix("Self.") { ppType = String(ppType.dropFirst(5)) }
                                    if let bound = assocBounds[ppType] {
                                        for sMember in self.members.values {
                                            if case .property(let spName, let spType, _, let spStatic) = sMember,
                                               spName == ppName && spStatic == ppStatic {
                                                propagateContainerBounds(spType, bound: bound)
                                            }
                                        }
                                    }
                                    let hasOwnMatchingProp = self.members.values.contains {
                                        if case .property(let spName, _, _, let spStatic) = $0 { return spName == ppName && !spStatic }
                                        return false
                                    }
                                    if !ppStatic && (!hasOwnMatchingProp || self.kind == "class"), let initBound = assocBounds[initPPType] {
                                        for sMember in self.members.values {
                                            if case .initializer(let initSig) = sMember,
                                               let openP = initSig.firstIndex(of: "("),
                                               let closeP = initSig.lastIndex(of: ")"),
                                               openP < closeP {
                                                let args = String(initSig[initSig.index(after: openP)..<closeP]).splitByCommaRespectingBrackets()
                                                for arg in args {
                                                    let parts = arg.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                                                    if parts.count == 2 && parts[0].components(separatedBy: .whitespaces).last == ppName {
                                                        propagateContainerBounds(parts[1], bound: initBound)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                default:
                                    break
                                }
                            }
                        }
                    }
                }
                if hasConformance("Tool") {
                    for sMember in self.members.values {
                        if case .method(let smName, let smSig, false) = sMember, smName == "call",
                           let sArrow = smSig.range(of: "->", options: .backwards) {
                            let sRet = String(smSig[sArrow.upperBound...]).trimmingCharacters(in: .whitespaces)
                            if placeholders.contains(sRet) && placeholdersInferredBounds[sRet] == nil {
                                placeholdersInferredBounds[sRet] = "FoundationModels.PromptRepresentable"
                            }
                        }
                    }
                }
                if let modNode = parser.modules[parser.defaultModule],
                   let refReg = try? NSRegularExpression(pattern: #"([A-Za-z_][A-Za-z0-9_.]*)\s*<\s*([A-G])\s*>"#, options: []) {
                    for sMember in self.members.values {
                        let sigText: String
                        switch sMember {
                        case .property(_, let ty, _, _): sigText = ty
                        case .method(_, let sg, _): sigText = sg
                        default: sigText = ""
                        }
                        guard !sigText.isEmpty else { continue }
                        let nsText = sigText as NSString
                        for m in refReg.matches(in: sigText, options: [], range: NSRange(location: 0, length: nsText.length)) {
                            let tName = nsText.substring(with: m.range(at: 1))
                            let p = nsText.substring(with: m.range(at: 2))
                            guard placeholders.contains(p), placeholdersInferredBounds[p] == nil,
                                  let targetNode = Self.findNestedType(path: tName, in: modNode, defaultModule: parser.defaultModule) ?? modNode.nestedTypes[tName.components(separatedBy: ".").last ?? tName],
                                  targetNode.hasConformance("IteratorProtocol") else { continue }
                            let targetSigs = targetNode.members.values.compactMap { tm -> String? in
                                switch tm {
                                case .property(_, let ty, _, _): return ty
                                case .method(_, let sg, _): return sg
                                default: return nil
                                }
                            }.joined(separator: " ")
                            if targetSigs.contains("A.Element") || targetSigs.contains(".Element") {
                                placeholdersInferredBounds[p] = "Swift.Sequence"
                            }
                        }
                    }
                }
            }
            // A generic param inferred as this type's own Failure (e.g. `B` in AnyPublisher<A, B>,
            // via inferReceiveAssociatedTypes/inferSubscriberAssociatedTypes below) must conform to Error —
            // Publisher.Failure/Subscriber.Failure requires it, and a bare placeholder has no constraint otherwise.
            var placeholdersNeedingError = Set<String>()
            if hasConformance("Publisher") || hasConformance("Subscriber") {
                let inferred = hasConformance("Publisher") ? inferReceiveAssociatedTypes() : inferSubscriberAssociatedTypes()
                if let failure = inferred["Failure"], placeholders.contains(failure) {
                    placeholdersNeedingError.insert(failure)
                }
            }
            if let errReg = try? NSRegularExpression(pattern: #"\b(?:PassthroughSubject|CurrentValueSubject|AnyPublisher|Future)<[^<>]+,\s*([A-Z])\s*>"#, options: []) {
                for container in gatherMemberContainers(includingConstrained: false) {
                    for m in container.values {
                        let text: String
                        switch m {
                        case .initializer(let s): text = s
                        case .method(_, let s, _): text = s
                        case .property(_, let ty, _, _): text = ty
                        default: continue
                        }
                        let nsT = text as NSString
                        for match in errReg.matches(in: text, options: [], range: NSRange(location: 0, length: nsT.length)) {
                            let ep = nsT.substring(with: match.range(at: 1))
                            if placeholders.contains(ep) { placeholdersNeedingError.insert(ep) }
                        }
                    }
                }
            }

            // Offset by the enclosing type's own generic-param count so a nested generic type
            // (e.g. GenerativeStream<A>.Iterator<A1>) doesn't reuse a placeholder letter already
            // bound by an outer type — Swift rejects a nested generic param shadowing an outer one.
            let parentPlaceholderOffset = getParentGenericCount(parser: parser)
            let ownUpper = min(placeholders.count, parentPlaceholderOffset + count)
            let ownPlaceholders = (parentPlaceholderOffset < ownUpper) ? Array(placeholders[parentPlaceholderOffset..<ownUpper]) : []
            if let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                func qualifyLocalProto(_ protoName: String) -> String {
                    let clean = protoName.trimmingCharacters(in: .whitespaces)
                    if clean == "Transformer" {
                        return "\(parser.defaultModule).Transformer"
                    }
                    return clean
                }
                func protoRefines(_ sub: String, _ base: String, visited: inout Set<String>) -> Bool {
                    let sShort = sub.components(separatedBy: ".").last ?? sub
                    let bShort = base.components(separatedBy: ".").last ?? base
                    if sShort == bShort { return false }
                    guard !visited.contains(sShort), let sNode = modNode.nestedTypes[sShort] else { return false }
                    visited.insert(sShort)
                    for conf in sNode.conformances {
                        let cShort = conf.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "any ", with: "").components(separatedBy: ".").last ?? conf
                        if cShort == bShort || protoRefines(cShort, bShort, visited: &visited) {
                            return true
                        }
                    }
                    return false
                }
                func pickBaseProtocol(from candidates: [String]) -> String? {
                    let unique = Array(Set(candidates)).sorted()
                    guard !unique.isEmpty else { return nil }
                    if unique.count == 1 { return unique[0] }
                    let nonRefining = unique.filter { cand in
                        !unique.contains { other in
                            var vis = Set<String>()
                            return protoRefines(cand, other, visited: &vis)
                        }
                    }
                    return nonRefining.first ?? unique.first
                }
                if !localProtocols.isEmpty {
                let localProtocolInferenceAssocs: Set<String> = ["Input", "Output", "OutputSequence", "Transformer", "Annotation", "Feature"]
                func placeholderHasAssocAccess(_ p: String) -> Bool {
                    let escP = NSRegularExpression.escapedPattern(for: p)
                    return localProtocolInferenceAssocs.contains { assoc in
                        let pat = "(?<![A-Za-z0-9_])\(escP)\\.\(assoc)(?![A-Za-z0-9_])"
                        return allRawSigs.contains { $0.range(of: pat, options: .regularExpression) != nil }
                    }
                }

                // (b) Local protocol extension return types (e.g., extension Transformer { func appending<A1>(...) -> ComposedTransformer<Self, A1> where A1: Transformer })
                var extCandidates: [String: [String]] = [:]
                let selfPrefixes = ["\(self.name)<", "\(parser.defaultModule).\(self.name)<"]
                for pNode in localProtocols {
                    let extContainers: [[String: MemberKind]] = [pNode.extensionMembers] + Array(pNode.constrainedExtensions.values)
                    for container in extContainers {
                        for member in container.values {
                            guard case .method(_, let sig, false) = member,
                                  let arrow = sig.range(of: "->", options: .backwards) else { continue }
                            let rawRet = String(sig[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
                            let ret = rawRet.range(of: " where ").map { String(rawRet[..<$0.lowerBound]).trimmingCharacters(in: .whitespaces) } ?? rawRet
                            guard let matchedPrefix = selfPrefixes.first(where: { ret.hasPrefix($0) }),
                                  ret.hasSuffix(">") else { continue }
                            let openAngle = ret.index(ret.startIndex, offsetBy: matchedPrefix.count - 1)
                            var depth = 0
                            var scan = openAngle
                            var closeAngle: String.Index? = nil
                            while scan < ret.endIndex {
                                if ret[scan] == "<" { depth += 1 }
                                else if ret[scan] == ">" {
                                    depth -= 1
                                    if depth == 0 { closeAngle = scan; break }
                                }
                                scan = ret.index(after: scan)
                            }
                            guard let ca = closeAngle, ca == ret.index(before: ret.endIndex) else { continue }
                            let argStr = String(ret[ret.index(after: openAngle)..<ca])
                            let args = argStr.splitByCommaRespectingBrackets().map { $0.trimmingCharacters(in: .whitespaces) }
                            var whereBounds: [String: [String]] = [:]
                            if let wr = sig.range(of: " where ") {
                                let wBody = String(sig[wr.upperBound...])
                                for wc in wBody.splitByCommaRespectingBrackets() {
                                    let trimmed = wc.trimmingCharacters(in: .whitespaces)
                                    if let colon = trimmed.firstIndex(of: ":"), !trimmed.contains("==") {
                                        let lhs = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                                        let rhs = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                                        let rhsShort = rhs.components(separatedBy: ".").last ?? rhs
                                        if rhsShort != "Sendable" && modNode.nestedTypes[rhsShort]?.kind == "protocol" {
                                            whereBounds[lhs, default: []].append(rhsShort)
                                        }
                                    }
                                }
                            }
                            for (k, arg) in args.enumerated() {
                                let idx = k + parentPlaceholderOffset
                                guard idx < placeholders.count else { continue }
                                let p = placeholders[idx]
                                guard ownPlaceholders.contains(p), placeholderHasAssocAccess(p) else { continue }
                                if arg == "Self" || (arg == "A" && whereBounds["A"] == nil) {
                                    extCandidates[p, default: []].append(pNode.name)
                                } else if let bs = whereBounds[arg] {
                                    for b in bs {
                                        extCandidates[p, default: []].append(b)
                                    }
                                }
                            }
                        }
                    }
                }
                for p in ownPlaceholders {
                    if let cands = extCandidates[p], let chosen = pickBaseProtocol(from: cands) {
                        addBound(p, qualifyLocalProto(chosen))
                    }
                }

                // (c) Standalone P.<Assoc> fallback for remaining unbounded generic params
                let assocAccessReg = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])([A-G])\.([A-Z][A-Za-z0-9_]*)"#, options: [])
                for p in ownPlaceholders where placeholdersInferredBounds[p] == nil {
                    var neededAssocs = Set<String>()
                    for rawSig in allRawSigs {
                        let nsSig = rawSig as NSString
                        for m in assocAccessReg?.matches(in: rawSig, options: [], range: NSRange(location: 0, length: nsSig.length)) ?? [] {
                            let gp = nsSig.substring(with: m.range(at: 1))
                            let assoc = nsSig.substring(with: m.range(at: 2))
                            if gp == p && localProtocolInferenceAssocs.contains(assoc) {
                                neededAssocs.insert(assoc)
                            }
                        }
                    }
                    guard !neededAssocs.isEmpty else { continue }
                    // 1. Check self.constrainedExtensions for `where ... p: SubProto`
                    var matchedProto: String? = nil
                    for extKey in self.constrainedExtensions.keys.sorted() {
                        let pat = "(?<![A-Za-z0-9_])\(NSRegularExpression.escapedPattern(for: p))\\s*:\\s*([A-Za-z_][A-Za-z0-9_.]*)"
                        if let reg = try? NSRegularExpression(pattern: pat, options: []) {
                            let nsKey = extKey as NSString
                            for m in reg.matches(in: extKey, options: [], range: NSRange(location: 0, length: nsKey.length)) {
                                let subName = nsKey.substring(with: m.range(at: 1)).components(separatedBy: ".").last ?? ""
                                if let subNode = modNode.nestedTypes[subName], subNode.kind == "protocol" {
                                    // Prefer a direct parent protocol defining all neededAssocs
                                    let parentMatches = subNode.conformances.compactMap { conf -> String? in
                                        let cShort = conf.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "any ", with: "").components(separatedBy: ".").last ?? conf
                                        if let cNode = modNode.nestedTypes[cShort], cNode.kind == "protocol",
                                           neededAssocs.isSubset(of: cNode.getAllAssociatedTypes(parser: parser)) {
                                            return cShort
                                        }
                                        return nil
                                    }
                                    if let chosenParent = parentMatches.sorted().first {
                                        matchedProto = chosenParent
                                        break
                                    } else if neededAssocs.isSubset(of: subNode.getAllAssociatedTypes(parser: parser)) {
                                        matchedProto = subName
                                        break
                                    }
                                }
                            }
                        }
                        if matchedProto != nil { break }
                    }
                    // 2. Check self's own conformed local protocols
                    if matchedProto == nil {
                        for conf in self.conformances.sorted() {
                            let cShort = conf.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "any ", with: "").components(separatedBy: ".").last ?? conf
                            if let cNode = modNode.nestedTypes[cShort], cNode.kind == "protocol",
                               neededAssocs.isSubset(of: cNode.getAllAssociatedTypes(parser: parser)) {
                                matchedProto = cShort
                                break
                            }
                        }
                    }
                    // 3. Fallback to any local protocol defining all neededAssocs
                    if matchedProto == nil {
                        let matchingLocal = localProtocols.filter { pNode in
                            neededAssocs.isSubset(of: pNode.getAllAssociatedTypes(parser: parser))
                        }.map { $0.name }.sorted()
                        let prefersRandom = self.name.contains("Augment") || allRawSigs.contains(where: { $0.contains("RandomNumberGenerator") })
                        if prefersRandom && matchingLocal.contains("RandomTransformer") {
                            matchedProto = "RandomTransformer"
                        } else if neededAssocs.contains("OutputSequence") && matchingLocal.contains("TemporalTransformer") {
                            matchedProto = "TemporalTransformer"
                        } else if !prefersRandom && matchingLocal.contains("Transformer") {
                            matchedProto = "Transformer"
                        } else if let base = pickBaseProtocol(from: matchingLocal) {
                            matchedProto = base
                        }
                    }
                    if let chosen = matchedProto {
                        addBound(p, qualifyLocalProto(chosen))
                    }
                }

                // (d) Infer generic bounds from conformed local protocol properties (e.g.
                // AnimationState<A>: AnimationStateProtocol with `var defaultSource: Self.ValueType?`
                // and `associatedtype ValueType: AnimatableData`, or ForceEffect<A>: ForceEffectBase).
                for conf in self.conformances.sorted() {
                    var cPath = conf.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "any ", with: "")
                    if !parser.defaultModule.isEmpty && cPath.hasPrefix("\(parser.defaultModule).") {
                        cPath = String(cPath.dropFirst(parser.defaultModule.count + 1))
                    }
                    guard let pNode = modNode.nestedTypes[cPath] ?? Self.findNestedType(path: cPath, in: modNode, defaultModule: parser.defaultModule),
                          pNode.kind == "protocol" else { continue }
                    var assocBoundsMap = [String: String]()
                    for pm in pNode.members.values {
                        if case .associatedType(let decl) = pm {
                            var header = decl.trimmingCharacters(in: .whitespaces)
                            if let bIdx = header.firstIndex(of: "{") { header = String(header[..<bIdx]).trimmingCharacters(in: .whitespaces) }
                            if let colon = header.firstIndex(of: ":") {
                                let lhs = String(header[..<colon]).components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                                let rhs = String(header[header.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                                if lhs.count >= 2 && lhs[0] == "associatedtype" && !rhs.isEmpty {
                                    assocBoundsMap[lhs[1]] = rhs
                                }
                            }
                        }
                    }
                    guard !assocBoundsMap.isEmpty else { continue }
                    for pm in pNode.members.values {
                        guard case .property(let pn, var pt, _, false) = pm else { continue }
                        pt = pt.trimmingCharacters(in: .whitespaces)
                        let isOptProp = pt.hasSuffix("?")
                        let barePT = isOptProp ? String(pt.dropLast()).trimmingCharacters(in: .whitespaces) : pt
                        let assocName: String
                        if barePT.hasPrefix("Self.") { assocName = String(barePT.dropFirst(5)) }
                        else if barePT.hasPrefix("A.") { assocName = String(barePT.dropFirst(2)) }
                        else { continue }
                        guard let protoBound = assocBoundsMap[assocName] else { continue }
                        for sm in self.members.values {
                            if case .property(let sn, var st, _, false) = sm, sn == pn {
                                st = st.trimmingCharacters(in: .whitespaces)
                                let bareST = st.hasSuffix("?") ? String(st.dropLast()).trimmingCharacters(in: .whitespaces) : st
                                if ownPlaceholders.contains(bareST) {
                                    for b in protoBound.components(separatedBy: "&") {
                                        let tb = b.trimmingCharacters(in: .whitespaces)
                                        let tbShort = tb.components(separatedBy: ".").last ?? tb
                                        if !tb.isEmpty && tbShort != "Decodable" && tbShort != "Encodable" {
                                            addBound(bareST, qualifyLocalProto(tb))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                } // end if !localProtocols.isEmpty

                // (e) ABI `rlE`-driven base generic constraint inference: if this type has at
                // least one constrained extension with Swift's `rlE` marker (`< where ...>`),
                // infer a verified base protocol bound from `eqTypes`, caller `where` clauses,
                // or `subProtos`, and apply it only when EVERY module-wide instantiation satisfies it.
                if self.hasConstrainedBaseGenericInABI &&
                   !isProtocol &&
                   (self.kind == "struct" || self.kind == "class" || self.kind == "enum") &&
                   !ownPlaceholders.isEmpty &&
                   placeholdersInferredBounds.isEmpty &&
                   placeholdersNeedingScheduler.isEmpty &&
                   placeholdersNeedingOptionalColumnProtocol.isEmpty &&
                   placeholdersNeedingProtocolLinkage.isEmpty &&
                   placeholdersNeedingError.isEmpty {
                    let stdlibValueTypes: Set<String> = [
                        "String", "Swift.String", "Int", "Swift.Int", "Bool", "Swift.Bool",
                        "Double", "Swift.Double", "Float", "Swift.Float",
                        "UInt", "Swift.UInt", "Int8", "Swift.Int8", "Int16", "Swift.Int16",
                        "Int32", "Swift.Int32", "Int64", "Swift.Int64",
                        "UInt8", "Swift.UInt8", "UInt16", "Swift.UInt16",
                        "UInt32", "Swift.UInt32", "UInt64", "Swift.UInt64",
                        "SIMD2<Float>", "SIMD2<Swift.Float>",
                        "SIMD3<Float>", "SIMD3<Swift.Float>",
                        "SIMD4<Float>", "SIMD4<Swift.Float>",
                        "simd_quatf", "simd_quatd",
                        "Data", "Foundation.Data", "Date", "Foundation.Date",
                        "UUID", "Foundation.UUID", "URL", "Foundation.URL",
                    ]
                    let stdlibMarkerProtos: Set<String> = [
                        "Equatable", "Hashable", "Codable", "Decodable", "Encodable",
                        "Sendable", "Comparable", "CustomStringConvertible", "CustomDebugStringConvertible",
                    ]
                    let stdlibTier2Protos: [String] = ["Hashable", "Equatable", "Codable"]
                    let swiftUIViewName = (parser.defaultModule == "SwiftUI") ? "View" : "SwiftUI.View"

                    func cleanModulePrefix(_ s: String) -> String {
                        var t = s.trimmingCharacters(in: .whitespaces)
                        if !parser.defaultModule.isEmpty && t.hasPrefix("\(parser.defaultModule).") {
                            t = String(t.dropFirst(parser.defaultModule.count + 1))
                        }
                        if t.hasPrefix("any ") { t = String(t.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
                        return t
                    }
                    func stripTopLevelAngles(_ s: String) -> String {
                        var res = ""
                        var depth = 0
                        for ch in s {
                            if ch == "<" { depth += 1 }
                            else if ch == ">" { if depth > 0 { depth -= 1 } }
                            else if depth == 0 { res.append(ch) }
                        }
                        return res
                    }
                    func parseWhereClauses(_ text: String) -> [(lhs: String, isEq: Bool, rhs: String)] {
                        let trimmed = text.trimmingCharacters(in: .whitespaces)
                        var body: String
                        if trimmed.hasPrefix("where ") {
                            body = String(trimmed.dropFirst("where ".count))
                        } else if let wr = trimmed.range(of: " where ") {
                            body = String(trimmed[wr.upperBound...])
                        } else {
                            return []
                        }
                        if let br = body.range(of: "{") { body = String(body[..<br.lowerBound]) }
                        var out = [(String, Bool, String)]()
                        for rawClause in body.splitByCommaRespectingBrackets() {
                            let cl = rawClause.trimmingCharacters(in: .whitespaces)
                            if let eqR = cl.range(of: "==") {
                                let lhs = String(cl[..<eqR.lowerBound]).trimmingCharacters(in: .whitespaces)
                                let rhs = String(cl[eqR.upperBound...]).trimmingCharacters(in: .whitespaces)
                                if !lhs.isEmpty && !rhs.isEmpty { out.append((lhs, true, rhs)) }
                            } else if let colIdx = cl.firstIndex(of: ":") {
                                let lhs = String(cl[..<colIdx]).trimmingCharacters(in: .whitespaces)
                                let rhs = String(cl[cl.index(after: colIdx)...]).trimmingCharacters(in: .whitespaces)
                                if !lhs.isEmpty && !rhs.isEmpty { out.append((lhs, false, rhs)) }
                            }
                        }
                        return out
                    }
                    func isPlaceholderToken(_ s: String) -> Bool {
                        if Parser.isGenericPlaceholder(s) { return true }
                        return s.range(of: "^[A-G][0-9]*$", options: .regularExpression) != nil
                    }
                    func isStdlibValueType(_ tClean: String) -> Bool {
                        var norm = tClean.replacingOccurrences(of: "Swift.", with: "")
                        if norm.hasPrefix("__C.") { norm = String(norm.dropFirst("__C.".count)) }
                        return stdlibValueTypes.contains(tClean) || stdlibValueTypes.contains(norm)
                    }
                    func findLocalTypeNode(_ tClean: String) -> TypeNode? {
                        let tPath = stripTopLevelAngles(tClean)
                        if let direct = modNode.nestedTypes[tPath] ?? Self.findNestedType(path: tPath, in: modNode, defaultModule: parser.defaultModule) {
                            return direct
                        }
                        if let dotIdx = tPath.firstIndex(of: ".") {
                            let modPrefix = String(tPath[..<dotIdx])
                            let rest = String(tPath[tPath.index(after: dotIdx)...])
                            if let moved = modNode.nestedTypes[rest] ?? Self.findNestedType(path: rest, in: modNode, defaultModule: parser.defaultModule),
                               (moved.movedFromModule == modPrefix || SwiftInterfaceGen.implementationDetailUmbrellas[parser.defaultModule] == modPrefix) {
                                return moved
                            }
                        }
                        return nil
                    }
                    func typeSatisfiesProtocol(_ rawType: String, proto: String) -> Bool {
                        let tClean = cleanModulePrefix(rawType)
                        let pClean = cleanModulePrefix(proto)
                        let pShort = pClean.components(separatedBy: ".").last ?? pClean
                        if tClean.isEmpty || pClean.isEmpty { return false }
                        if tClean == "Any" || tClean == "AnyObject" { return false }
                        if tClean.contains("->") || tClean.contains("(") || tClean.contains("[") ||
                           tClean.contains("?") || tClean.contains("each ") || tClean.contains("repeat ") ||
                           tClean.hasPrefix("any ") || tClean.hasPrefix("some ") {
                            return false
                        }
                        if isStdlibValueType(tClean) && (pShort == "Equatable" || pShort == "Hashable" || pShort == "Codable") {
                            return true
                        }
                        if parser.defaultModule != "SwiftUI" && (tClean == "SwiftUI.Text" || tClean == "SwiftUI.EmptyView") && pClean == "SwiftUI.View" {
                            return true
                        }
                        guard let tNode = findLocalTypeNode(tClean) else {
                            return false
                        }
                        if tNode.conformances.contains(pClean) || tNode.conformances.contains(pShort) || tNode.conformances.contains("\(parser.defaultModule).\(pShort)") {
                            return true
                        }
                        if tNode.conformsTransitively(to: pShort, parser: parser) {
                            return true
                        }
                        if pShort == "Equatable" && (tNode.conformsTransitively(to: "Hashable", parser: parser)) {
                            return true
                        }
                        if (pShort == "Decodable" || pShort == "Encodable") && tNode.conformsTransitively(to: "Codable", parser: parser) {
                            return true
                        }
                        return false
                    }
                    func collectConformedProtocols(_ rawType: String) -> Set<String> {
                        let tClean = cleanModulePrefix(rawType)
                        var result = Set<String>()
                        if isStdlibValueType(tClean) {
                            result.formUnion(["Equatable", "Hashable", "Codable"])
                            return result
                        }
                        if parser.defaultModule != "SwiftUI" && (tClean == "SwiftUI.Text" || tClean == "SwiftUI.EmptyView") {
                            result.insert(swiftUIViewName)
                            return result
                        }
                        guard let tNode = findLocalTypeNode(tClean) else {
                            return result
                        }
                        var queue = Array(tNode.conformances)
                        var visited = Set<String>()
                        while !queue.isEmpty {
                            let rawConf = queue.removeFirst().trimmingCharacters(in: .whitespaces)
                            if rawConf.isEmpty || rawConf.hasPrefix("~") || rawConf.contains("Sendable") || rawConf == "AnyObject" || rawConf == "Any" {
                                continue
                            }
                            var cClean = cleanModulePrefix(rawConf)
                            if cClean.hasPrefix("Swift.") { cClean = String(cClean.dropFirst("Swift.".count)) }
                            guard !visited.contains(cClean) else { continue }
                            visited.insert(cClean)
                            result.insert(cClean)
                            let cShort = cClean.components(separatedBy: ".").last ?? cClean
                            if cShort == "Hashable" { result.insert("Equatable") }
                            if let pNode = modNode.nestedTypes[cShort] ?? Self.findNestedType(path: cClean, in: modNode, defaultModule: parser.defaultModule),
                               pNode.kind == "protocol" {
                                queue.append(contentsOf: pNode.conformances)
                            }
                        }
                        return result
                    }

                    struct UsageSite {
                        let args: [String]
                        let sig: String
                        let extConstraint: String
                        let ownerNode: TypeNode
                    }
                    var usages = [UsageSite]()
                    let needle = "\(self.name)<"
                    func extractUsages(from sig: String, extConstraint: String, ownerNode: TypeNode) {
                        var searchStart = sig.startIndex
                        while let r = sig.range(of: needle, range: searchStart..<sig.endIndex) {
                            if r.lowerBound > sig.startIndex {
                                let prev = sig[sig.index(before: r.lowerBound)]
                                if prev.isLetter || prev.isNumber || prev == "_" {
                                    searchStart = r.upperBound
                                    continue
                                }
                            }
                            let openIdx = sig.index(before: r.upperBound)
                            var depth = 0
                            var scan = openIdx
                            var closeIdx: String.Index? = nil
                            while scan < sig.endIndex {
                                let ch = sig[scan]
                                if ch == "<" { depth += 1 }
                                else if ch == ">" {
                                    depth -= 1
                                    if depth == 0 { closeIdx = scan; break }
                                }
                                scan = sig.index(after: scan)
                            }
                            if let ci = closeIdx {
                                let argStr = String(sig[sig.index(after: openIdx)..<ci])
                                let parts = argStr.splitByCommaRespectingBrackets().map { $0.trimmingCharacters(in: .whitespaces) }
                                usages.append(UsageSite(args: parts, sig: sig, extConstraint: extConstraint, ownerNode: ownerNode))
                                searchStart = sig.index(after: ci)
                            } else {
                                searchStart = r.upperBound
                            }
                        }
                    }
                    func scanNode(_ node: TypeNode) {
                        func scanMembers(_ dict: [String: MemberKind], extConstraint: String) {
                            for m in dict.values {
                                switch m {
                                case .initializer(let s): extractUsages(from: s, extConstraint: extConstraint, ownerNode: node)
                                case .method(_, let s, _): extractUsages(from: s, extConstraint: extConstraint, ownerNode: node)
                                case .property(_, let t, _, _): extractUsages(from: t, extConstraint: extConstraint, ownerNode: node)
                                case .enumCase(_, let payload, _):
                                    if let p = payload { extractUsages(from: p, extConstraint: extConstraint, ownerNode: node) }
                                default: break
                                }
                            }
                        }
                        scanMembers(node.members, extConstraint: "")
                        scanMembers(node.extensionMembers, extConstraint: "")
                        for (cKey, cMap) in node.constrainedExtensions {
                            scanMembers(cMap, extConstraint: cKey)
                        }
                        for nested in node.nestedTypes.values {
                            scanNode(nested)
                        }
                    }
                    scanNode(modNode)

                    for (k, p) in ownPlaceholders.enumerated() {
                        var eqTypes = [String]()
                        var subProtos = [String]()
                        for key in self.constrainedExtensions.keys.sorted() {
                            for cl in parseWhereClauses(key) where cl.lhs == p {
                                if cl.isEq {
                                    if cl.rhs != "Any" && cl.rhs != "AnyObject" { eqTypes.append(cl.rhs) }
                                } else {
                                    if !cl.rhs.hasPrefix("~") && cl.rhs != "Any" && cl.rhs != "AnyObject" {
                                        var spClean = cleanModulePrefix(cl.rhs)
                                        if spClean.hasPrefix("Swift.") { spClean = String(spClean.dropFirst("Swift.".count)) }
                                        subProtos.append(spClean)
                                    }
                                }
                            }
                        }
                        if eqTypes.isEmpty && subProtos.isEmpty { continue }
                        // Also include `where p == <RHS>` clauses from self's own members,
                        // extensionMembers, and constrainedExtensions so a bound inferred from
                        // constrainedExtensions can never contradict a method-level `where A == ...` constraint.
                        for dict in [self.members, self.extensionMembers] + Array(self.constrainedExtensions.values) {
                            for m in dict.values {
                                let sig: String
                                switch m {
                                case .initializer(let s): sig = s
                                case .method(_, let s, _): sig = s
                                default: continue
                                }
                                for cl in parseWhereClauses(sig) where cl.lhs == p && cl.isEq {
                                    if cl.rhs != "Any" && cl.rhs != "AnyObject" && !eqTypes.contains(cl.rhs) {
                                        eqTypes.append(cl.rhs)
                                    }
                                }
                            }
                        }

                        var eqIntersection: Set<String>? = nil
                        for eq in eqTypes {
                            let confs = collectConformedProtocols(eq)
                            if let cur = eqIntersection {
                                eqIntersection = cur.intersection(confs)
                            } else {
                                eqIntersection = confs
                            }
                        }

                        var callerProtos = Set<String>()
                        for u in usages where k < u.args.count {
                            let arg = u.args[k]
                            if isPlaceholderToken(arg) {
                                for cl in parseWhereClauses(u.sig) + parseWhereClauses(u.extConstraint) where cl.lhs == arg && !cl.isEq && !cl.rhs.hasPrefix("~") {
                                    callerProtos.insert(cleanModulePrefix(cl.rhs))
                                }
                            }
                        }

                        var subParentIntersection: Set<String>? = nil
                        if eqTypes.isEmpty {
                            for sp in subProtos {
                                var parents = Set<String>()
                                if let spNode = modNode.nestedTypes[sp] ?? Self.findNestedType(path: sp, in: modNode, defaultModule: parser.defaultModule),
                                   spNode.kind == "protocol" {
                                    var queue = Array(spNode.conformances)
                                    var visited = Set<String>()
                                    while !queue.isEmpty {
                                        let rc = queue.removeFirst().trimmingCharacters(in: .whitespaces)
                                        if rc.isEmpty || rc.hasPrefix("~") || rc.contains("Sendable") || rc == "AnyObject" || rc == "Any" { continue }
                                        let cc = cleanModulePrefix(rc)
                                        guard !visited.contains(cc) else { continue }
                                        visited.insert(cc)
                                        parents.insert(cc)
                                        if let pNode = modNode.nestedTypes[cc] ?? Self.findNestedType(path: cc, in: modNode, defaultModule: parser.defaultModule),
                                           pNode.kind == "protocol" {
                                            queue.append(contentsOf: pNode.conformances)
                                        }
                                    }
                                }
                                if let cur = subParentIntersection {
                                    subParentIntersection = cur.intersection(parents)
                                } else {
                                    subParentIntersection = parents
                                }
                            }
                        }

                        var rawPool = Set<String>()
                        if let eqI = eqIntersection { rawPool.formUnion(eqI) }
                        rawPool.formUnion(callerProtos)
                        if let spI = subParentIntersection { rawPool.formUnion(spI) }

                        var tier1 = [String]()
                        for cand in rawPool {
                            let cShort = cand.components(separatedBy: ".").last ?? cand
                            if stdlibMarkerProtos.contains(cShort) { continue }
                            if cand == swiftUIViewName || (modNode.nestedTypes[cand]?.kind == "protocol") || (Self.findNestedType(path: cand, in: modNode, defaultModule: parser.defaultModule)?.kind == "protocol") {
                                tier1.append(cand)
                            }
                        }
                        var orderedCandidates = [String]()
                        if let baseFirst = pickBaseProtocol(from: tier1) {
                            orderedCandidates.append(baseFirst)
                        }
                        for c in tier1.sorted() where !orderedCandidates.contains(c) {
                            orderedCandidates.append(c)
                        }
                        if let eqI = eqIntersection {
                            for sp in stdlibTier2Protos where eqI.contains(sp) && !orderedCandidates.contains(sp) {
                                orderedCandidates.append(sp)
                            }
                        }

                        var chosenBound: String? = nil
                        let networkStrippedProtos: Set<String> = [
                            "NetworkProtocolOptions", "BottomProtocolHandler", "LowerProtocolHandler",
                            "OutboundDatagramHandler", "OutboundStreamHandler",
                        ]
                        for cand in orderedCandidates {
                            if cand == self.name || cand.contains("<") || cand.contains(" ") { continue }
                            let candShort = cand.components(separatedBy: ".").last ?? cand
                            if parser.defaultModule == "Network" && networkStrippedProtos.contains(candShort) { continue }
                            // Canonicalization invariant: if a real TBD extension on `self`
                            // explicitly writes `where p: sp`, then `sp` is NOT already guaranteed
                            // by `self`'s base generic parameter. Adding `p: cand` where `cand`
                            // implies `sp` causes Swift to drop `p: sp` from the extension's
                            // mangled symbol, breaking ABI alignment (e.g. SwiftUI.Tab).
                            let wouldCanonicalizeExtension = subProtos.contains { sp in
                                let spShort = sp.components(separatedBy: ".").last ?? sp
                                if sp == cand || sp == candShort || spShort == candShort { return true }
                                var vis = Set<String>()
                                return protoRefines(cand, sp, visited: &vis)
                            }
                            if wouldCanonicalizeExtension { continue }
                            let isLocalProto = (modNode.nestedTypes[cand]?.kind == "protocol") || (Self.findNestedType(path: cand, in: modNode, defaultModule: parser.defaultModule)?.kind == "protocol")
                            let isAllowedExternal = (cand == swiftUIViewName) || stdlibTier2Protos.contains(cand)
                            guard isLocalProto || isAllowedExternal else { continue }

                            if !eqTypes.allSatisfy({ typeSatisfiesProtocol($0, proto: cand) }) { continue }

                            var allUsagesOk = true
                            for u in usages where k < u.args.count {
                                let arg = u.args[k].trimmingCharacters(in: .whitespaces)
                                if u.ownerNode === self && ownPlaceholders.contains(arg) { continue }
                                if arg == "Any" || arg == "AnyObject" || arg.contains("each ") || arg.contains("repeat ") {
                                    allUsagesOk = false
                                    break
                                }
                                if isPlaceholderToken(arg) {
                                    let clauses = parseWhereClauses(u.sig) + parseWhereClauses(u.extConstraint)
                                    let satisfiedByWhere = clauses.contains { cl in
                                        guard cl.lhs == arg else { return false }
                                        if cl.isEq {
                                            return typeSatisfiesProtocol(cl.rhs, proto: cand)
                                        }
                                        let bClean = cleanModulePrefix(cl.rhs)
                                        let bShort = bClean.components(separatedBy: ".").last ?? bClean
                                        if bClean == cand || bShort == candShort { return true }
                                        var vis = Set<String>()
                                        return protoRefines(bClean, cand, visited: &vis)
                                    }
                                    if !satisfiedByWhere {
                                        allUsagesOk = false
                                        break
                                    }
                                } else {
                                    if !typeSatisfiesProtocol(arg, proto: cand) {
                                        allUsagesOk = false
                                        break
                                    }
                                }
                            }
                            if allUsagesOk {
                                chosenBound = isLocalProto ? qualifyLocalProto(cand) : cand
                                break
                            }
                        }

                        if let bound = chosenBound {
                            addBound(p, bound)
                            break
                        }
                    }
                }
            }
            var params = [String]()
            for i in 0..<count {
                if isProtocol {
                    if i < sortedAssoc.count {
                        params.append(sortedAssoc[i])
                    } else {
                        params.append(i < placeholders.count ? placeholders[i] : "A\(i)")
                    }
                } else {
                    let offsetIdx = i + parentPlaceholderOffset
                    let p = Self.genericPlaceholder(at: offsetIdx)
                    let isPackParam = isPackParamName(p)
                    if isPackParam {
                        params.append("each \(p)")
                    } else if placeholdersNeedingScheduler.contains(p) {
                        params.append("\(p): Combine.Scheduler")
                    } else if placeholdersNeedingOptionalColumnProtocol.contains(p) {
                        params.append("\(p): OptionalColumnProtocol")
                    } else if placeholdersNeedingProtocolLinkage.contains(p) {
                        params.append("\(p): \(protocolLinkageBound)")
                    } else if placeholdersNeedingError.contains(p) {
                        params.append("\(p): Error")
                    } else if let bound = placeholdersInferredBounds[p] {
                        params.append("\(p): \(bound)")
                    } else if placeholdersNeedingSubscriber.contains(p) {
                        params.append("\(p): Combine.Subscriber")
                    } else if placeholdersNeedingPublisher.contains(p) {
                        params.append("\(p): Combine.Publisher")
                    } else {
                        params.append(p)
                    }
                }
            }
            displayTypeName += "<\(params.joined(separator: ", "))>"
        }

        return GenerateCodeHeader(
            n: n, actualKind: actualKind, finalKind: finalKind, isProtocol: isProtocol, isEnum: isEnum,
            inScope: inScope, selfReplaceWith: selfReplaceWith, hasCases: hasCases, hasPayloadCase: hasPayloadCase,
            inheritance: inheritance, typeName: typeName, displayTypeName: displayTypeName
        )
    }

    func conformsTransitively(to proto: String, parser: Parser?) -> Bool {
        if hasConformance(proto) { return true }
        guard let parser = parser, let modNode = parser.modules[parser.defaultModule] else { return false }
        var visited = Set<String>()
        var queue = Array(conformances)
        while !queue.isEmpty {
            var conf = queue.removeFirst().trimmingCharacters(in: .whitespaces)
            if conf.hasPrefix("any ") { conf = String(conf.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
            if !parser.defaultModule.isEmpty && conf.hasPrefix("\(parser.defaultModule).") {
                conf = String(conf.dropFirst(parser.defaultModule.count + 1))
            }
            if conf == proto || conf == "Swift.\(proto)" { return true }
            guard !visited.contains(conf) else { continue }
            visited.insert(conf)
            if let protoNode = modNode.nestedTypes[conf], protoNode.kind == "protocol" {
                if protoNode.hasConformance(proto) { return true }
                queue.append(contentsOf: protoNode.conformances)
            }
        }
        return false
    }

    // Synthesizes fallback stub requirements for any protocol this type conforms to that a
    // member wasn't already emitted for (init(from:)/encode(to:)/hash(into:)/==/</description/
    // etc., plus several framework-specific associated-type/body fallbacks -- SwiftUI.View,
    // Combine Publisher/Subscriber, AsyncSequence, ContiguousBytes, NSCoding, ...). Called only
    // for non-protocol types (generateCode's own `!isProtocol` guard stays at the call site).
    // Indentation here is inherited unchanged from this code's original nesting one level
    // deeper inside that guard, before this extraction.
    private func synthesizeMissingProtocolRequirements(n: String, actualKind: String, isEnum: Bool, typeName: String, nextIndent: String, parser: Parser?, into lines: inout [String]) {
            // constrainedExtensions is deliberately EXCLUDED here: a member declared there only
            // exists under an ADDITIONAL generic constraint (e.g. "extension PubSub.Completion
            // where A: Decodable") and does NOT satisfy the type's own unconditional Codable/
            // Hashable conformance for every A -- treating it as if it did skips synthesizing the
            // real, unconditional init(from:)/encode(to:)/hash(into:) this type still needs for
            // the general case.
            let allMemberContainers = gatherMemberContainers()
            // Unlike hasEncodeTo/hasHashInto/etc. below, this used to check only `members` (not
            // every container) for struct/enum kinds -- missing a real init(from:) that lives in
            // originallyDefinedInExtensions (e.g. a moved type like TokenGenerationCore's
            // OneShotRequest, whose real Decodable init is added via a TokenGenerationCore
            // extension, not the enum's own body). That caused this fallback to synthesize a
            // SECOND, wrongly-placed init(from:) directly in the type body -- which mangles under
            // the moved-from module with no "extension in" marker, not matching the real ABI's
            // "(extension in TokenGenerationCore)" symbol, so the real one never got emitted.
            let hasInitFrom = containerListHas(allMemberContainers) { if case .initializer(let s) = $0, s.contains("init(from:") { return true }; return false }
            let hasEncodeTo = containerListHas(allMemberContainers) { if case .method(let n, _, _) = $0, n == "encode" { return true }; return false }
            let hasHashInto = containerListHas(allMemberContainers) { if case .method(let n, _, _) = $0, n == "hash" { return true }; return false }
            let hasCoderInit = containerListHas(allMemberContainers) { if case .initializer(let s) = $0, s.contains("init(coder:") { return true }; return false }
            let hasEncodeWith = containerListHas(allMemberContainers) { if case .method(let n, let s, _) = $0, n == "encode" && s.contains("with:") { return true }; return false }
            let hasDebugDescription = containerListHas(allMemberContainers) { if case .property(let n, _, _, _) = $0, n == "debugDescription" { return true }; return false }

            let isMainActorIsolatedUI = hasConformance("View") || hasConformance("SwiftUI.View") || hasConformance("ViewModifier") || hasConformance("SwiftUI.ViewModifier") || hasConformance("AppExtensionScene") || hasConformance("WidgetConfiguration") || hasConformance("SwiftUI.WidgetConfiguration") || hasConformance("ControlWidgetConfiguration") || hasConformance("SwiftUI.ControlWidgetConfiguration") || hasConformance("ControlWidgetTemplate") || hasConformance("SwiftUI.ControlWidgetTemplate")
            let mainActorCodableMod = isMainActorIsolatedUI ? "nonisolated " : ""
            if (hasConformance("Decodable") || hasConformance("Codable")) && !hasInitFrom {
                let requiredMod = (kind == "class") ? "required " : ""
                lines.append("\(nextIndent)\(mainActorCodableMod)\(requiredMod)public init(from decoder: any Swift.Decoder) throws { fatalError() }")
            }
            if (hasConformance("Encodable") || hasConformance("Codable")) && !hasEncodeTo {
                lines.append("\(nextIndent)\(mainActorCodableMod)public func encode(to encoder: Swift.Encoder) throws { fatalError() }")
            }
            let hasTransferRep = containerListHas(allMemberContainers) { if case .property(let n, _, _, _) = $0, n == "transferRepresentation" { return true }; return false }
            if hasConformance("Transferable") && !hasTransferRep {
                let exportParamType = (kind == "class" && !isGeneric) ? typeName : "Self"
                lines.append("\(nextIndent)public static var transferRepresentation: some CoreTransferable.TransferRepresentation { CoreTransferable.ProxyRepresentation(exporting: { (_: \(exportParamType)) in \"\" }) }")
            }
            let hasDisplayRep = containerListHas(allMemberContainers) { if case .property(let n, _, _, _) = $0, n == "displayRepresentation" { return true }; return false }
            if hasConformance("InstanceDisplayRepresentable") && !hasDisplayRep {
                lines.append("\(nextIndent)public var displayRepresentation: AppIntents.DisplayRepresentation { get { fatalError() } }")
            }
            let hasMakeContainer = containerListHas(allMemberContainers) { if case .method(let n, _, _) = $0, n == "makeContainer" { return true }; return false }
            if parser?.defaultModule != "AppIntentsTypeSupport" && hasConformance("IntentValueConvertible") && !hasMakeContainer {
                lines.append("\(nextIndent)public func makeContainer(context: AppIntents.IntentValueContainer.ConversionContext) -> AppIntents.IntentValueContainer { fatalError() }")
            }
            let nonisolatedStdlibMod = ((actualKind == "class" && kind != "actor" && !hasConformance("Actor") && hasIsolatedDeinit) || kind == "actor" || hasConformance("Actor")) ? "nonisolated " : ""
            let inheritsFromNSObject = baseClass == "NSObject" || baseClass == "NSManagedObject"
            let needsTransitiveHashable = !inheritsFromNSObject && !hasConformance("Hashable") && conformsTransitively(to: "Hashable", parser: parser)
            let needsTransitiveEquatable = !inheritsFromNSObject && !hasConformance("Equatable") && (hasConformance("Comparable") || conformsTransitively(to: "Equatable", parser: parser))
            if (hasConformance("Hashable") || needsTransitiveHashable) && !hasHashInto {
                lines.append("\(nextIndent)\(nonisolatedStdlibMod)public func hash(into hasher: inout Hasher) { fatalError() }")
            }
            if hasConformance("CustomDebugStringConvertible") && !hasDebugDescription {
                // Must be qualified "Swift.String", not bare "String" -- a type can legitimately
                // declare its own nested type literally named "String" (e.g.
                // GenerativeFunctionsFoundation.JSONSchema.String), which would otherwise shadow
                // the stdlib type in this synthesized property's own declaring scope and fail
                // the CustomDebugStringConvertible conformance ("candidate has non-matching type
                // 'JSONSchema.String'").
                lines.append("\(nextIndent)\(nonisolatedStdlibMod)public var debugDescription: Swift.String { get { fatalError() } }")
            }
            let genericParamsList: String
            if let manualParams = Self.manualGenericParameters[typeName],
               ["BidirectionalXPCServiceClientConnection", "CatalogAsset", "XPCServiceClientConnection"].contains(typeName),
               (typeName != "CatalogAsset" || parser?.defaultModule == "ModelCatalog") {
                genericParamsList = "<\(manualParams.map { $0.letter }.joined(separator: ", "))>"
            } else if isGeneric {
                let ownCount = getOwnGenericCount(parser: parser)
                let parentCount = getParentGenericCount(parser: parser)
                let packParams = packGenericParamNames(parentCount: parentCount, ownCount: ownCount)
                if ownCount > 0 {
                    var params = [String]()
                    for i in 0..<ownCount {
                        let p = Self.genericPlaceholder(at: parentCount + i)
                        params.append(packParams.contains(p) ? "repeat each \(p)" : p)
                    }
                    genericParamsList = "<\(params.joined(separator: ", "))>"
                } else {
                    genericParamsList = ""
                }
            } else {
                genericParamsList = ""
            }

            // For class types, don't auto-generate == — the TBD may not export it,
            // and adding it creates spurious extra symbols. Exception: plain classes with
            // no superclass (baseClass == nil && !isObjcBridged) conforming to Equatable/Hashable
            // require a static == witness (e.g. __REAsset, AudioBufferResource).
            let isPlainEquatableClass = actualKind == "class" && baseClass == nil && !isObjcBridged && (hasConformance("Hashable") || hasConformance("Equatable"))
            if (((hasConformance("Hashable") || hasConformance("Equatable")) && actualKind != "class") || isPlainEquatableClass || needsTransitiveHashable || needsTransitiveEquatable) && !hasOperatorMethod(named: "==", includingConstrained: false) {
                let leftType = escapeKeyword(n) + genericParamsList
                let rightType = escapeKeyword(n) + genericParamsList
                lines.append("\(nextIndent)public static func ==(_ lhs: \(leftType), _ rhs: \(rightType)) -> Bool { fatalError() }")
            }
            // RawRepresentable: enums without a primitive raw type need explicit rawValue.
            // If the enum conforms to RawRepresentable but doesn't inherit from a primitive raw type
            // (like NS-bridged enums or custom RawRepresentable conformances), emit a rawValue property
            // with type inferred from init(rawValue:), or synthesize init?(rawValue:) when rawValue exists.
            var inheritsFromPrimitiveRawType = false
            if let raw = rawType {
                let cleanRaw = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "Swift.", with: "")
                if Self.primitiveRawTypes.contains(cleanRaw) {
                    inheritsFromPrimitiveRawType = true
                }
            }
            let hasPayloadCaseLocal = isEnum && members.values.contains {
                if case .enumCase(_, let p, _) = $0 { return p != nil }
                return false
            }
            if isEnum && hasConformance("RawRepresentable") && (!inheritsFromPrimitiveRawType || hasPayloadCaseLocal) {
                let (hasRawValueProp, initSignature) = rawValueMemberInfo(in: [members])
                if !hasRawValueProp, let initSignature {
                    let rawValueType = TypeNode.parseRawValueType(from: initSignature) ?? "String"
                    lines.append("\(nextIndent)public var rawValue: \(rawValueType) { get { fatalError() } }")
                } else if hasRawValueProp && initSignature == nil {
                    var rawPropType = "Swift.String"
                    for m in members.values {
                        if case .property(let pn, let pt, _, false) = m, pn == "rawValue", !pt.isEmpty {
                            rawPropType = pt
                            break
                        }
                    }
                    lines.append("\(nextIndent)public init?(rawValue: \(rawPropType)) { fatalError() }")
                }
            }
            if hasConformance("_ExpressibleByColorLiteral") {
                let hasColorLitInit = containerListHas(allMemberContainers) {
                    if case .initializer(let s) = $0 { return s.contains("_colorLiteralRed:") }
                    return false
                }
                if !hasColorLitInit {
                    lines.append("\(nextIndent)public init(_colorLiteralRed red: Swift.Float, green: Swift.Float, blue: Swift.Float, alpha: Swift.Float) { fatalError() }")
                }
            }
            if hasConformance("ExpressibleByStringLiteral") {
                let hasStrLitInit = containerListHas(allMemberContainers) {
                    if case .initializer(let s) = $0 { return s.contains("stringLiteral:") }
                    return false
                }
                if !hasStrLitInit {
                    lines.append("\(nextIndent)public init(stringLiteral value: Swift.String) { fatalError() }")
                }
            }
            if hasConformance("ExpressibleByIntegerLiteral") {
                let hasIntLitInit = containerListHas(allMemberContainers) {
                    if case .initializer(let s) = $0 { return s.contains("integerLiteral:") }
                    return false
                }
                if !hasIntLitInit {
                    lines.append("\(nextIndent)public init(integerLiteral value: Swift.Int) { fatalError() }")
                }
            }
            if hasConformance("ExpressibleByNilLiteral") {
                let hasNilLitInit = containerListHas(allMemberContainers) {
                    if case .initializer(let s) = $0 { return s.contains("nilLiteral:") }
                    return false
                }
                if !hasNilLitInit {
                    lines.append("\(nextIndent)public init(nilLiteral: ()) { fatalError() }")
                }
            }
            if hasConformance("_CMObjectiveCBridgeableWithRawValue") {
                let hasObjCTypeAlias = containerListHas(allMemberContainers) {
                    if case .associatedType(let s) = $0 { return s.contains("_ObjectiveCType") }
                    return false
                }
                let (_, initSig) = rawValueMemberInfo(in: allMemberContainers)
                let inferredRawType = initSig.flatMap { TypeNode.parseRawValueType(from: $0) } ?? ""
                if !hasObjCTypeAlias && !inferredRawType.contains("CFString") {
                    lines.append("\(nextIndent)public typealias _ObjectiveCType = RawValue._ObjectiveCType")
                }
            }
            // OptionSet/SetAlgebra require a public `init()` (the empty-set value). The
            // compiler-synthesized memberwise init for a struct is never public, so without an
            // explicit public `init()` somewhere the conformance fails outright ("initializer
            // 'init()' must be declared public"). Real conforming types' ABI only ever exposes
            // `init(rawValue:)` for this shape, never a standalone `init()` -- so it must be
            // synthesized whenever missing, checking members AND extensionMembers/
            // originallyDefinedInExtensions (Stage F's moved-type extension emits the
            // rawValue init there, not in `members`).
            let hasEmptyInit = gatherMemberContainers(includingConstrained: true).contains { container in
                container.values.contains {
                    if case .initializer(let s) = $0 { return s == "init()" || s.hasPrefix("init()") }
                    return false
                }
            }
            if hasConformance("OptionSet") {
                let (hasRawValueProp, initSignature) = rawValueMemberInfo(in: gatherMemberContainers())
                if !hasRawValueProp {
                    lines.append("\(nextIndent)public var rawValue: Swift.Int { get { return 0 } }")
                }
                if initSignature == nil {
                    var rawInitType = "Swift.Int"
                    outerRaw: for container in gatherMemberContainers() {
                        for m in container.values {
                            if case .property(let pn, let pt, _, false) = m, pn == "rawValue", !pt.isEmpty {
                                rawInitType = pt
                                break outerRaw
                            }
                        }
                    }
                    lines.append("\(nextIndent)public init(rawValue: \(rawInitType)) { fatalError() }")
                }
            }
            if hasConformance("OptionSet") || hasConformance("SetAlgebra") || hasEmptyInit {
                if !members.values.contains(where: { if case .initializer(let s) = $0 { return s == "init()" || s.hasPrefix("init()") } else { return false } }) {
                    members["init()"] = .initializer("init()")
                    lines.append("\(nextIndent)public init() { fatalError() }")
                }
            }
            let hasExistingSetAlgebraImpl = self.containerListHas(allMemberContainers) {
                if case .method(let mn, _, false) = $0 {
                    return mn == "insert" || mn == "intersection"
                }
                return false
            }
            if hasConformance("SetAlgebra") && !hasConformance("OptionSet") && !hasExistingSetAlgebraImpl {
                let selfType = escapeKeyword(n) + genericParamsList
                let hasCollectionSubscript = hasConformance("Collection") && self.containerListHas(allMemberContainers) {
                    switch $0 {
                    case .property(let mn, let mt, _, false):
                        return (mn == "subscript" || mn == "`subscript`") && mt.contains("->")
                    case .method(let mn, let ms, false):
                        return (mn == "subscript" || mn == "`subscript`") && ms.contains("->")
                    default:
                        return false
                    }
                }
                let hasElementAlias = nestedTypes["Element"] != nil || containerListHas(allMemberContainers) {
                    if case .associatedType(let d) = $0 { return d.contains("Element") }
                    return false
                }
                if !hasElementAlias && !hasCollectionSubscript {
                    lines.append("\(nextIndent)public typealias Element = \(selfType)")
                }
                let elemType = hasCollectionSubscript ? "Self.Element" : selfType
                let hasSelfParamMethod: (String) -> Bool = { name in
                    self.containerListHas(allMemberContainers) {
                        if case .method(let mn, let ms, false) = $0, mn == name {
                            return ms.contains(": \(selfType)") || ms.contains(": Self") || ms.contains("(\(selfType)") || ms.contains("(Self")
                        }
                        return false
                    }
                }
                let hasElemParamMethod: (String) -> Bool = { name in
                    self.containerListHas(allMemberContainers) {
                        if case .method(let mn, let ms, false) = $0, mn == name {
                            return ms.contains(": \(elemType)") || ms.contains("(\(elemType)") || (!hasCollectionSubscript && (ms.contains(": Self") || ms.contains("(Self")))
                        }
                        return false
                    }
                }
                if !hasElemParamMethod("contains") { lines.append("\(nextIndent)public func contains(_ member: \(elemType)) -> Swift.Bool { fatalError() }") }
                if !hasSelfParamMethod("union") { lines.append("\(nextIndent)public func union(_ other: \(selfType)) -> \(selfType) { fatalError() }") }
                if !hasSelfParamMethod("intersection") { lines.append("\(nextIndent)public func intersection(_ other: \(selfType)) -> \(selfType) { fatalError() }") }
                if !hasSelfParamMethod("symmetricDifference") { lines.append("\(nextIndent)public func symmetricDifference(_ other: \(selfType)) -> \(selfType) { fatalError() }") }
                if !hasElemParamMethod("insert") { lines.append("\(nextIndent)@discardableResult public mutating func insert(_ newMember: \(elemType)) -> (inserted: Swift.Bool, memberAfterInsert: \(elemType)) { fatalError() }") }
                if !hasElemParamMethod("remove") { lines.append("\(nextIndent)@discardableResult public mutating func remove(_ member: \(elemType)) -> \(elemType)? { fatalError() }") }
                if !hasElemParamMethod("update") { lines.append("\(nextIndent)@discardableResult public mutating func update(with newMember: \(elemType)) -> \(elemType)? { fatalError() }") }
                if !hasSelfParamMethod("formUnion") { lines.append("\(nextIndent)public mutating func formUnion(_ other: \(selfType)) {}") }
                if !hasSelfParamMethod("formIntersection") { lines.append("\(nextIndent)public mutating func formIntersection(_ other: \(selfType)) {}") }
                if !hasSelfParamMethod("formSymmetricDifference") { lines.append("\(nextIndent)public mutating func formSymmetricDifference(_ other: \(selfType)) {}") }
            }

            if hasConformance("ExpressibleByFloatLiteral") {
                let floatInits = Set(self.members.values.compactMap { m -> String? in
                    if case .initializer(let s) = m, s.contains("floatLiteral:") { return s }
                    return nil
                })
                let hasFloatLitAlias = containerListHas(allMemberContainers) { if case .associatedType(let s) = $0 { return s.contains("FloatLiteralType") }; return false }
                let hasAnyFloatLitInit = containerListHas(allMemberContainers) {
                    if case .initializer(let s) = $0 { return s.contains("floatLiteral:") }
                    return false
                }
                if floatInits.count >= 2 && !hasFloatLitAlias {
                    lines.append("\(nextIndent)public typealias FloatLiteralType = Swift.Float")
                } else if !hasAnyFloatLitInit {
                    lines.append("\(nextIndent)public init(floatLiteral value: Swift.Double) { fatalError() }")
                }
            }
            if hasConformance("Strideable") {
                let distRets = Set(self.members.values.compactMap { m -> String? in
                    if case .method(let mn, let ms, false) = m, mn == "distance", ms.contains("to:"),
                       let ar = ms.range(of: "->", options: .backwards) {
                        return String(ms[ar.upperBound...]).trimmingCharacters(in: .whitespaces)
                    }
                    return nil
                })
                let hasStrideAlias = containerListHas(allMemberContainers) { if case .associatedType(let s) = $0 { return s.contains("Stride") }; return false }
                if distRets.count >= 2 && !hasStrideAlias {
                    lines.append("\(nextIndent)public typealias Stride = Swift.Float")
                }
            }
            if hasConformance("ExpressibleByArrayLiteral") {
                let arrInits = Set(self.members.values.compactMap { m -> String? in
                    if case .initializer(let s) = m, s.contains("arrayLiteral:") { return s }
                    return nil
                })
                let hasArrLitAlias = containerListHas(allMemberContainers) { if case .associatedType(let s) = $0 { return s.contains("ArrayLiteralElement") }; return false }
                if arrInits.count >= 2 && !hasArrLitAlias {
                    lines.append("\(nextIndent)public typealias ArrayLiteralElement = Swift.Float")
                }
            }
            if hasConformance("SIMDScalar") && actualKind == "struct" {
                let hasSIMDMask = containerListHas(allMemberContainers) { if case .associatedType(let s) = $0 { return s.contains("SIMDMaskScalar") }; return false }
                if !hasSIMDMask {
                    let selfType = escapeKeyword(n) + genericParamsList
                    lines.append("\(nextIndent)public typealias SIMDMaskScalar = Swift.Int16")
                    lines.append("\(nextIndent)public struct _SIMDStorage: Swift.SIMDStorage, Hashable {")
                    lines.append("\(nextIndent)    public typealias Scalar = \(selfType)")
                    lines.append("\(nextIndent)    public var scalarCount: Swift.Int { 1 }")
                    lines.append("\(nextIndent)    public init() { fatalError() }")
                    lines.append("\(nextIndent)    public subscript(index: Swift.Int) -> \(selfType) { get { fatalError() } set {} }")
                    lines.append("\(nextIndent)}")
                    lines.append("\(nextIndent)public typealias SIMD2Storage = _SIMDStorage")
                    lines.append("\(nextIndent)public typealias SIMD4Storage = _SIMDStorage")
                    lines.append("\(nextIndent)public typealias SIMD8Storage = _SIMDStorage")
                    lines.append("\(nextIndent)public typealias SIMD16Storage = _SIMDStorage")
                    lines.append("\(nextIndent)public typealias SIMD32Storage = _SIMDStorage")
                    lines.append("\(nextIndent)public typealias SIMD64Storage = _SIMDStorage")
                }
            }
            if hasConformance("Comparable") && !hasLessThanOperator() {
                let leftType = escapeKeyword(n) + genericParamsList
                let rightType = escapeKeyword(n) + genericParamsList
                lines.append("\(nextIndent)public static func <(_ lhs: \(leftType), _ rhs: \(rightType)) -> Bool { fatalError() }")
            }
            if hasConformance("CustomStringConvertible") && !hasDescriptionProperty() {
                // Qualified "Swift.String" for the same reason as the CustomDebugStringConvertible
                // synthesis above -- a nested type literally named "String" would otherwise shadow
                // the stdlib type here and fail the conformance.
                lines.append("\(nextIndent)public var description: Swift.String { get { return \"\" } }")
            }
            // ContiguousBytes requires `withUnsafeBytes<R>(_:) rethrows -> R`, which CryptoKit's
            // conforming types (Nonce/Digest/SymmetricKey/etc.) never declare explicitly in their
            // own ABI-visible members — the real implementation is presumably synthesized from a
            // stored buffer. Emit a fatalError() stub purely for compile-time conformance.
            // ContiguousBytes.withUnsafeBytes is declared `rethrows`; a witness declared
            // `throws` (as several CryptoKit types' own ABI-visible overload is) doesn't satisfy
            // a `rethrows` requirement, so the exact-effect overload must always be present
            // alongside any throws-only overload already emitted from real ABI symbols.
            let hasRethrowingWithUnsafeBytes = self.members.values.contains {
                if case .method(let n, let sig, _) = $0 {
                    return (n == "withUnsafeBytes" || n.hasPrefix("withUnsafeBytes<")) && sig.contains("rethrows")
                }
                return false
            }
            if hasConformance("ContiguousBytes") && !hasRethrowingWithUnsafeBytes {
                lines.append("\(nextIndent)public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R { fatalError() }")
            }
            // NSCoding: open classes that NSObject subclasses need required init?(coder:) and encode(with:)
            // so that library-evolution dispatch thunks (Tj) are generated.
            // ObjC-bridged classes are extended via a Swift extension on an empty ObjC stub
            // (see the isObjcBridged branch above) — Swift extensions can't add `required`
            // initializers to an imported ObjC class, so use the same @nonobjc convenience-init
            // pattern the regular initializer-emission path uses for these.
            let isNSObjectBase = baseClass == "NSObject"
            if isNSObjectBase && hasConformance("NSCoding") {
                if !hasCoderInit {
                    if isObjcBridged {
                        lines.append("\(nextIndent)@nonobjc public convenience init?(coder: NSCoder) { fatalError() }")
                    } else {
                        let coderBody = hasStoredPropertiesForInit ? "{ fatalError() }" : "{}"
                        lines.append("\(nextIndent)public required init?(coder: NSCoder) \(coderBody)")
                    }
                } else {
                    // Replace non-required coder init with required version
                    // (done at emit time: mark existing coder init as required)
                }
                if !hasEncodeWith {
                    let encodeMod = isObjcBridged ? "@nonobjc public" : (baseClass == "NSView" ? "open override" : "open")
                    lines.append("\(nextIndent)\(encodeMod) func encode(with coder: NSCoder) {}")
                }
            }
            if baseClass == "NSView" && !isObjcBridged && !hasCoderInit {
                lines.append("\(nextIndent)public required init?(coder: NSCoder) { fatalError() }")
            }
            if hasConformance("Publisher") {
                let inferred = inferReceiveAssociatedTypes()
                let hasOutput = self.members.keys.contains("Output") || self.members.keys.contains("typealias Output") ||
                    containerListHas(allMemberContainers) { if case .associatedType(let s) = $0 { return s.containsWord("Output") }; return false }
                let hasFailure = self.members.keys.contains("Failure") || self.members.keys.contains("typealias Failure") ||
                    containerListHas(allMemberContainers) { if case .associatedType(let s) = $0 { return s.containsWord("Failure") }; return false }
                if !hasOutput {
                    let outputType = inferred["Output"] ?? (isGeneric ? "A" : "Any")
                    lines.append("\(nextIndent)public typealias Output = \(outputType)")
                }
                if !hasFailure {
                    let failureType = inferred["Failure"] ?? "Swift.Error"
                    lines.append("\(nextIndent)public typealias Failure = \(failureType)")
                }
                let hasReceiveSub = containerListHas(allMemberContainers) {
                    if case .method(let mn, let ms, false) = $0 {
                        return (mn == "receive" || mn.hasPrefix("receive<")) && ms.contains("subscriber:")
                    }
                    return false
                }
                if !hasReceiveSub {
                    lines.append("\(nextIndent)public func receive<S: Combine.Subscriber>(subscriber: S) where S.Input == Output, S.Failure == Failure {}")
                }
            }
            if hasConformance("Subscriber") {
                let inferred = inferSubscriberAssociatedTypes()
                let hasInput = self.members.keys.contains("Input") || self.members.keys.contains("typealias Input") ||
                    containerListHas(allMemberContainers) { if case .associatedType(let s) = $0 { return s.containsWord("Input") }; return false }
                let hasFailure = self.members.keys.contains("Failure") || self.members.keys.contains("typealias Failure") ||
                    containerListHas(allMemberContainers) { if case .associatedType(let s) = $0 { return s.containsWord("Failure") }; return false }
                if !hasInput {
                    let inputType = inferred["Input"] ?? (isGeneric ? "A" : "Any")
                    lines.append("\(nextIndent)public typealias Input = \(inputType)")
                }
                if !hasFailure {
                    let failureType = inferred["Failure"] ?? "Never"
                    lines.append("\(nextIndent)public typealias Failure = \(failureType)")
                }
                let hasRecvSubscription = containerListHas(allMemberContainers) {
                    if case .method(let mn, let ms, false) = $0 { return mn == "receive" && ms.contains("subscription:") }
                    return false
                }
                let hasRecvInput = containerListHas(allMemberContainers) {
                    if case .method(let mn, let ms, false) = $0 { return mn == "receive" && ms.contains("->") && ms.contains("Demand") }
                    return false
                }
                let hasRecvCompletion = containerListHas(allMemberContainers) {
                    if case .method(let mn, let ms, false) = $0 { return mn == "receive" && ms.contains("completion:") }
                    return false
                }
                if !hasRecvSubscription {
                    lines.append("\(nextIndent)public func receive(subscription: any Combine.Subscription) {}")
                }
                if !hasRecvInput {
                    lines.append("\(nextIndent)public func receive(_ input: Input) -> Combine.Subscribers.Demand { fatalError() }")
                }
                if !hasRecvCompletion {
                    lines.append("\(nextIndent)public func receive(completion: Combine.Subscribers.Completion<Failure>) {}")
                }
            }
            if hasConformance("CustomCombineIdentifierConvertible") &&
               !self.members.keys.contains("combineIdentifier") {
                lines.append("\(nextIndent)public \(actualKind == "class" ? "final " : "")var combineIdentifier: CombineIdentifier { get { CombineIdentifier() } }")
            }
            // TabularData's OptionalColumnProtocol requires `associatedtype WrappedElement`.
            // Conforming types (Column<A>, ColumnSlice<A>, DiscontiguousColumnSlice<A>) never
            // declare it explicitly — it's just their own bare first generic parameter — so
            // infer it the same way Combine's Publisher/Subscriber associated types are
            // inferred above.
            if hasConformance("OptionalColumnProtocol") && isGeneric &&
               !self.members.keys.contains("WrappedElement") && !self.members.keys.contains("typealias WrappedElement") {
                lines.append("\(nextIndent)public typealias WrappedElement = A")
            }
            // TipKit's RuleInput requires `associatedtype Value`. Conforming types
            // (Event<A>, Parameter<A>) satisfy it via their own generic parameter in the
            // real module, but the ABI doesn't reveal the exact substitution, so infer the
            // same way OptionalColumnProtocol's WrappedElement is inferred above.
            if hasConformance("RuleInput") && isGeneric &&
               !self.members.keys.contains("Value") && !self.members.keys.contains("typealias Value") {
                lines.append("\(nextIndent)public typealias Value = A")
            }
            if actualKind != "protocol" && kind != "protocol" && hasConformance("FormatStyle") {
                let nonConstrained = gatherMemberContainers(includingConstrained: false)
                let hasOneArgFormat = nonConstrained.contains { container in
                    container.values.contains { m in
                        guard case .method(let mn, let sig, false) = m, mn == "format",
                              let openP = sig.firstIndex(of: "("),
                              let closeP = sig.firstIndex(of: ")"),
                              openP < closeP else { return false }
                        let paramsText = String(sig[sig.index(after: openP)..<closeP])
                        return paramsText.splitByCommaRespectingBrackets().count == 1
                    }
                }
                if !hasOneArgFormat {
                    var inType = "Any"
                    var outType = "Swift.String"
                    outer: for container in nonConstrained {
                        for m in container.values {
                            guard case .method(let mn, let sig, false) = m, mn == "format",
                                  let openP = sig.firstIndex(of: "("),
                                  let closeP = sig.firstIndex(of: ")"),
                                  openP < closeP else { continue }
                            let firstParam = String(sig[sig.index(after: openP)..<closeP]).splitByCommaRespectingBrackets().first ?? ""
                            if let colonIdx = firstParam.firstIndex(of: ":") {
                                let extracted = String(firstParam[firstParam.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                                if !extracted.isEmpty { inType = extracted }
                            }
                            if let arrow = sig.range(of: "->", options: .backwards) {
                                let extractedRet = String(sig[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
                                if !extractedRet.isEmpty { outType = extractedRet }
                            }
                            break outer
                        }
                    }
                    if inType == "FormatInput" || inType.hasSuffix(".FormatInput") {
                        inType = "Date"
                        let hasFormatInput = self.nestedTypes["FormatInput"] != nil || self.members.keys.contains(where: { $0 == "FormatInput" || $0.hasPrefix("typealias FormatInput") })
                        if !hasFormatInput {
                            lines.append("\(nextIndent)public typealias FormatInput = Date")
                        }
                    }
                    if outType == "FormatOutput" || outType.hasSuffix(".FormatOutput") {
                        outType = "Swift.String"
                        let hasFormatOutput = self.nestedTypes["FormatOutput"] != nil || self.members.keys.contains(where: { $0 == "FormatOutput" || $0.hasPrefix("typealias FormatOutput") })
                        if !hasFormatOutput {
                            lines.append("\(nextIndent)public typealias FormatOutput = Swift.String")
                        }
                    }
                    lines.append("\(nextIndent)public func format(_ value: \(inType)) -> \(outType) { fatalError() }")
                }
            }

            // Synthesize missing protocol requirements to guarantee conformance
            for conf in self.conformances {
                let confBase = conf.stripGenericAngles()
                
                // Fallbacks for common external/system protocols
                if confBase == "View" || confBase == "SwiftUI.View" {
                    let hasBody = self.members.values.contains {
                        if case .property(let name, _, _, _) = $0 { return name == "body" }
                        return false
                    }
                    // Shape (and Animatable-via-Shape) provides View's `body` requirement via
                    // its own protocol-extension default (returning `some View`, actually
                    // `Never` under the hood via `_ShapeView`) — conforming types never declare
                    // their own `body`, so don't inject the EmptyView fallback here; it would
                    // conflict with Shape's real default.
                    let satisfiesBodyViaShape = hasConformance("Shape") || hasConformance("SwiftUI.Shape") ||
                        hasConformance("NSViewRepresentable") || hasConformance("SwiftUI.NSViewRepresentable") ||
                        hasConformance("NSViewControllerRepresentable") || hasConformance("SwiftUI.NSViewControllerRepresentable") ||
                        hasConformance("UIViewRepresentable") || hasConformance("SwiftUI.UIViewRepresentable") ||
                        hasConformance("UIViewControllerRepresentable") || hasConformance("SwiftUI.UIViewControllerRepresentable")
                    // A real `body` property (e.g. inherited from View's own requirement via
                    // inheritProtocolMembers, typed `some SwiftUI.View`) already determines
                    // Body's underlying type via associated-type inference — an explicit
                    // `typealias Body = SwiftUI.EmptyView` alongside it would conflict with
                    // that inferred type (Self.Body must match body's declared type exactly).
                    // Only synthesize the EmptyView fallback pair when there's no body at all.
                    if !hasBody && !satisfiesBodyViaShape {
                        if !self.members.keys.contains("Body") && !self.members.keys.contains("typealias Body") {
                            lines.append("\(nextIndent)public typealias Body = SwiftUI.EmptyView")
                        }
                        lines.append("\(nextIndent)public var body: SwiftUI.EmptyView { get { fatalError() } }")
                    }
                }
                if confBase == "Scene" || confBase == "SwiftUI.Scene" {
                    if !self.members.keys.contains("Body") && !self.members.keys.contains("typealias Body") {
                        lines.append("\(nextIndent)public typealias Body = SwiftUI.EmptyScene")
                    }
                    let hasBody = self.members.values.contains {
                        if case .property(let name, _, _, _) = $0 { return name == "body" }
                        return false
                    }
                    if !hasBody {
                        lines.append("\(nextIndent)public var body: SwiftUI.EmptyScene { get { fatalError() } }")
                    }
                }
                if confBase == "Widget" || confBase == "SwiftUI.Widget" || confBase == "WidgetKit.Widget" {
                    let hasBody = self.members.values.contains {
                        if case .property(let name, _, _, _) = $0 { return name == "body" }
                        return false
                    }
                    if !hasBody {
                        if !self.members.keys.contains("Body") && !self.members.keys.contains("typealias Body") {
                            lines.append("\(nextIndent)public typealias Body = Never")
                        }
                        lines.append("\(nextIndent)public var body: Never { get { fatalError() } }")
                    }
                }
                if confBase == "TransferRepresentation" || confBase == "CoreTransferable.TransferRepresentation" {
                    let hasBody = self.members.values.contains {
                        if case .property(let name, _, _, _) = $0 { return name == "body" }
                        return false
                    }
                    if !hasBody {
                        lines.append("\(nextIndent)public var body: Never { get { return fatalError() } }")
                    }
                    if !self.members.keys.contains("Item") &&
                       !self.members.keys.contains("typealias Item") {
                        let itemType = (parser?.defaultModule == "CoreTransferable") ? "_MockTransferableItem" : "Swift.String"
                        lines.append("\(nextIndent)public typealias Item = \(itemType)")
                    }
                }
                if confBase == "MapContent" || confBase == "_MapKit_SwiftUI.MapContent" {
                    let hasBody = self.members.values.contains {
                        if case .property(let name, _, _, _) = $0 { return name == "body" }
                        return false
                    }
                    if !hasBody {
                        lines.append("\(nextIndent)public var body: Never { get { return fatalError() } }")
                    }
                }
                if confBase == "DynamicInstructions" || confBase == "FoundationModels.DynamicInstructions" {
                    let hasBody = self.members.values.contains {
                        if case .property(let name, _, _, _) = $0 { return name == "body" }
                        return false
                    }
                    if !hasBody {
                        lines.append("\(nextIndent)public var body: Never { get { fatalError() } }")
                    }
                }
                // A real ABI-enriched member satisfying one of these protocol-driven synthesis
                // checks below can land in extensionMembers/originallyDefinedInExtensions/
                // constrainedExtensions instead of `members` (e.g. Stage F's moved-type
                // extension emits a nested type's real init/method there) -- checking only
                // `members` would miss it and synthesize a duplicate declaration.
                let allSynthesisMemberContainers = self.gatherMemberContainers(includingConstrained: true)
                if confBase == "AsyncSequence" || confBase == "Swift.AsyncSequence" {
                    let hasMakeAsyncIterator = containerListHas(allSynthesisMemberContainers) {
                        if case .method(let name, _, _) = $0 { return name.hasPrefix("makeAsyncIterator") }
                        return false
                    }
                    if !hasMakeAsyncIterator {
                        if self.nestedTypes["AsyncIterator"] != nil {
                            lines.append("\(nextIndent)public func makeAsyncIterator() -> AsyncIterator { fatalError() }")
                        } else {
                            if !self.members.keys.contains("Element") && !self.members.keys.contains("typealias Element") {
                                lines.append("\(nextIndent)public typealias Element = Any")
                            }
                        }
                    }
                }
                if confBase == "AsyncIteratorProtocol" || confBase == "Swift.AsyncIteratorProtocol" {
                    let hasNext = containerListHas(allSynthesisMemberContainers) {
                        if case .method(let name, _, _) = $0 { return name.hasPrefix("next") }
                        return false
                    }
                    if !hasNext {
                        if !self.members.keys.contains("Element") && !self.members.keys.contains("typealias Element") {
                            lines.append("\(nextIndent)public typealias Element = Any")
                        }
                        lines.append("\(nextIndent)public mutating func next() async throws -> Element? { fatalError() }")
                    }
                }
                if confBase == "StringInterpolationProtocol" || confBase == "Swift.StringInterpolationProtocol" {
                    let hasLiteralCapacityInit = containerListHas(allSynthesisMemberContainers) {
                        if case .initializer(let s) = $0 { return s.contains("literalCapacity") }
                        return false
                    }
                    if !hasLiteralCapacityInit {
                        lines.append("\(nextIndent)public init(literalCapacity: Swift.Int, interpolationCount: Swift.Int) { fatalError() }")
                    }
                    let hasAppendLiteral = containerListHas(allSynthesisMemberContainers) {
                        if case .method(let name, _, _) = $0 { return name == "appendLiteral" }
                        return false
                    }
                    if !hasAppendLiteral {
                        lines.append("\(nextIndent)public mutating func appendLiteral(_ literal: Swift.String) { fatalError() }")
                    }
                }
                if confBase == "EventPredicateExpression" || confBase.hasSuffix(".EventPredicateExpression") {
                    let hasA = self.nestedTypes["A"] != nil || self.nestedTypes["typealias A"] != nil ||
                               self.members.keys.contains { $0 == "A" || $0.hasPrefix("typealias A") } ||
                               self.extensionMembers.keys.contains { $0 == "A" || $0.hasPrefix("typealias A") } ||
                               lines.contains { $0.contains("typealias A") }
                    if !hasA {
                        lines.append("\(nextIndent)public typealias A = Any")
                    }
                }
                if confBase == "AttributedStringKey" || confBase.hasSuffix(".AttributedStringKey") {
                    let hasValue = self.nestedTypes["Value"] != nil || self.nestedTypes["typealias Value"] != nil ||
                                   self.members.keys.contains { $0 == "Value" || $0.hasPrefix("typealias Value") } ||
                                   self.extensionMembers.keys.contains { $0 == "Value" || $0.hasPrefix("typealias Value") } ||
                                   lines.contains { $0.contains("typealias Value") }
                    if !hasValue {
                        var valueType = "Bool"
                        for member in self.members.values {
                            if case .method(let mname, let msig, _) = member,
                               (mname == "value" || mname.hasPrefix("value(")),
                               let arrowIdx = msig.range(of: " -> ", options: .backwards) {
                                let ret = String(msig[arrowIdx.upperBound...]).trimmingCharacters(in: .whitespaces)
                                if !ret.isEmpty {
                                    valueType = ret
                                    break
                                }
                            }
                        }
                        if valueType == "Bool" {
                            for member in self.members.values {
                                if case .method(let mname, let msig, _) = member,
                                   (mname == "decode" || mname.hasPrefix("decode(")),
                                   let arrowIdx = msig.range(of: " -> ", options: .backwards) {
                                    let ret = String(msig[arrowIdx.upperBound...]).trimmingCharacters(in: .whitespaces)
                                    if !ret.isEmpty {
                                        valueType = ret
                                        break
                                    }
                                }
                            }
                        }
                        lines.append("\(nextIndent)public typealias Value = \(valueType)")
                    }
                }
                if confBase == "ObjectiveCConvertibleAttributedStringKey" || confBase.hasSuffix(".ObjectiveCConvertibleAttributedStringKey") {
                    let hasObjCValue = self.nestedTypes["ObjectiveCValue"] != nil || self.nestedTypes["typealias ObjectiveCValue"] != nil ||
                                       self.members.keys.contains { $0 == "ObjectiveCValue" || $0.hasPrefix("typealias ObjectiveCValue") } ||
                                       self.extensionMembers.keys.contains { $0 == "ObjectiveCValue" || $0.hasPrefix("typealias ObjectiveCValue") } ||
                                       lines.contains { $0.contains("typealias ObjectiveCValue") }
                    if !hasObjCValue {
                        var objCValueType = "NSObject"
                        for container in [self.members.values, self.extensionMembers.values] {
                            for member in container {
                                if case .method(let mn, let ms, _) = member,
                                   (mn == "objectiveCValue" || mn.hasPrefix("objectiveCValue(")),
                                   let arrowIdx = ms.range(of: " -> ", options: .backwards) {
                                    let ret = String(ms[arrowIdx.upperBound...]).trimmingCharacters(in: .whitespaces)
                                    if !ret.isEmpty {
                                        objCValueType = ret
                                        break
                                    }
                                }
                            }
                            if objCValueType != "NSObject" { break }
                        }
                        lines.append("\(nextIndent)public typealias ObjectiveCValue = \(objCValueType)")
                    }
                    let hasToObjC = self.members.values.contains { if case .method(let mn, _, _) = $0 { return mn == "objectiveCValue" || mn.hasPrefix("objectiveCValue(") }; return false } ||
                                    self.extensionMembers.values.contains { if case .method(let mn, _, _) = $0 { return mn == "objectiveCValue" || mn.hasPrefix("objectiveCValue(") }; return false } ||
                                    lines.contains { $0.contains("func objectiveCValue(") }
                    if !hasToObjC {
                        lines.append("\(nextIndent)public static func objectiveCValue(for value: Value) throws -> ObjectiveCValue { fatalError() }")
                    }
                    let hasFromObjC = self.members.values.contains { if case .method(let mn, let ms, _) = $0 { return (mn == "value" || mn.hasPrefix("value(")) && ms.contains("for:") }; return false } ||
                                      self.extensionMembers.values.contains { if case .method(let mn, let ms, _) = $0 { return (mn == "value" || mn.hasPrefix("value(")) && ms.contains("for:") }; return false } ||
                                      lines.contains { $0.contains("func value(for ") }
                    if !hasFromObjC {
                        lines.append("\(nextIndent)public static func value(for object: ObjectiveCValue) throws -> Value { fatalError() }")
                    }
                }
                let cleanConfBase = confBase.replacingOccurrences(of: "any ", with: "").trimmingCharacters(in: .whitespaces)
                if actualKind == "struct" && (cleanConfBase == "_ObjectiveCBridgeable" || cleanConfBase.hasSuffix("._ObjectiveCBridgeable")) {
                    let isNestedInClangExt = (parser?.getTopLevelModule(for: self) == "__C") || (self.parent?.isObjcBridged == true) || (parser?.stdlibTypeExtensions[self.name] != nil)
                    let hasBridgeToObjC: Bool = isNestedInClangExt
                        ? lines.contains { $0.contains("func _bridgeToObjectiveC(") }
                        : (gatherMemberContainers(includingConstrained: false).contains { container in
                            container.values.contains {
                                if case .method(let mn, _, _) = $0 { return mn == "_bridgeToObjectiveC" }
                                return false
                            }
                        } || lines.contains { $0.contains("func _bridgeToObjectiveC(") })
                    if !hasBridgeToObjC {
                        lines.append("\(nextIndent)public typealias _ObjectiveCType = NSObject")
                        lines.append("\(nextIndent)public func _bridgeToObjectiveC() -> NSObject { fatalError() }")
                        lines.append("\(nextIndent)public static func _forceBridgeFromObjectiveC(_ source: NSObject, result: inout Self?) { fatalError() }")
                        lines.append("\(nextIndent)public static func _conditionallyBridgeFromObjectiveC(_ source: NSObject, result: inout Self?) -> Swift.Bool { fatalError() }")
                        lines.append("\(nextIndent)public static func _unconditionallyBridgeFromObjectiveC(_ source: NSObject?) -> Self { fatalError() }")
                    }
                }
                if actualKind == "struct" && (cleanConfBase == "_BridgedStoredNSError" || cleanConfBase.hasSuffix("._BridgedStoredNSError")) {
                    let hasCode = self.nestedTypes["Code"] != nil || self.nestedTypes["typealias Code"] != nil ||
                                  self.members.keys.contains { $0 == "Code" || $0.hasPrefix("typealias Code") } ||
                                  self.extensionMembers.keys.contains { $0 == "Code" || $0.hasPrefix("typealias Code") } ||
                                  lines.contains { $0.contains("typealias Code ") }
                    if !hasCode {
                        let targetCodeName = "\(name)Code"
                        var inferredCodeType: String? = nil
                        for container in [self.members.values, self.extensionMembers.values] {
                            for member in container {
                                if case .property(_, let propType, _, let isStatic) = member, isStatic {
                                    let trimmed = propType.trimmingCharacters(in: .whitespaces)
                                    if trimmed == targetCodeName || trimmed.hasSuffix(".\(targetCodeName)") {
                                        inferredCodeType = trimmed
                                        break
                                    }
                                }
                            }
                            if inferredCodeType != nil { break }
                        }
                        if let codeType = inferredCodeType {
                            lines.append("\(nextIndent)public typealias Code = \(codeType)")
                        }
                    }
                }
                if confBase == "BrowserProvider" || confBase == "Network.BrowserProvider" {
                    let hasEndpoint = self.nestedTypes["Endpoint"] != nil || self.nestedTypes["typealias Endpoint"] != nil ||
                                      self.members.keys.contains { $0 == "Endpoint" || $0.hasPrefix("typealias Endpoint") } ||
                                      self.extensionMembers.keys.contains { $0 == "Endpoint" || $0.hasPrefix("typealias Endpoint") } ||
                                      lines.contains { $0.contains("typealias Endpoint") }
                    if !hasEndpoint {
                        for member in self.members.values {
                            if case .method(let mname, let msig, _) = member,
                               (mname == "makeEndpoint" || mname.hasPrefix("makeEndpoint(")),
                               let arrowIdx = msig.range(of: " -> ", options: .backwards) {
                                var ret = String(msig[arrowIdx.upperBound...]).trimmingCharacters(in: .whitespaces)
                                if ret.hasSuffix("?") { ret = String(ret.dropLast()).trimmingCharacters(in: .whitespaces) }
                                if !ret.isEmpty && ret != "Any" {
                                    lines.append("\(nextIndent)public typealias Endpoint = \(ret)")
                                    break
                                }
                            }
                        }
                    }
                }
                if let parser = parser,
                   let modNode = parser.modules[parser.defaultModule],
                   let protoNode = Self.findNestedType(path: confBase, in: modNode, defaultModule: parser.defaultModule) ?? modNode.nestedTypes[confBase],
                   protoNode.kind == "protocol" {
                    func resolveWitness(forBound rawBound: String) -> String? {
                        let cleanBound = rawBound.trimmingCharacters(in: .whitespaces)
                        let parts = cleanBound.components(separatedBy: "&").map { part -> String in
                            var p = part.trimmingCharacters(in: .whitespaces)
                            if p.hasPrefix("Swift.") { p = String(p.dropFirst(6)) }
                            else if !parser.defaultModule.isEmpty && p.hasPrefix("\(parser.defaultModule).") {
                                p = String(p.dropFirst(parser.defaultModule.count + 1))
                            }
                            return p
                        }
                        if parts.allSatisfy({ $0 == "Error" }) { return "Swift.Never" }
                        let stdlibIntConformances: Set<String> = [
                            "Decodable", "Encodable", "Codable", "Hashable", "Equatable", "Sendable", "Comparable"
                        ]
                        if parts.allSatisfy({ stdlibIntConformances.contains($0) }) { return "Swift.Int" }
                        if parts.count == 1,
                           let targetProto = parts.first,
                           (Self.findNestedType(path: targetProto, in: modNode, defaultModule: parser.defaultModule)?.kind == "protocol" || modNode.nestedTypes[targetProto]?.kind == "protocol") {
                            return Self.findConformer(forProtocol: targetProto, in: modNode, defaultModule: parser.defaultModule)
                        }
                        return nil
                    }

                    for member in protoNode.members.values {
                        guard case .associatedType(let code) = member else { continue }
                        var header = code.trimmingCharacters(in: .whitespaces)
                        if let braceIdx = header.firstIndex(of: "{") {
                            header = String(header[..<braceIdx]).trimmingCharacters(in: .whitespaces)
                        }
                        let assocName: String
                        let boundStr: String?
                        if let colonIdx = header.firstIndex(of: ":") {
                            let left = String(header[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                            let parts = left.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                            guard parts.count >= 2, parts[0] == "associatedtype" else { continue }
                            assocName = parts[1]
                            boundStr = String(header[header.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                        } else {
                            let parts = header.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                            guard parts.count >= 2, parts[0] == "associatedtype" else { continue }
                            assocName = parts[1]
                            boundStr = nil
                        }
                        guard !assocName.isEmpty else { continue }
                        let alreadyDeclared = self.nestedTypes[assocName] != nil || self.nestedTypes["typealias \(assocName)"] != nil ||
                                              self.members.keys.contains { $0 == assocName || $0.hasPrefix("typealias \(assocName)") } ||
                                              self.extensionMembers.keys.contains { $0 == assocName || $0.hasPrefix("typealias \(assocName)") } ||
                                              lines.contains { $0.hasPrefix("\(nextIndent)public typealias \(assocName) ") || $0.hasPrefix("\(nextIndent)typealias \(assocName) ") }
                        guard !alreadyDeclared else { continue }

                        // Infer associatedtype from method requirement `where` clauses (e.g.
                        // `Self.Input == GenericA.Feature` or `GenericA.Element == Wrapper<..., Self.Annotation>`).
                        do {
                            let targetTokens = ["Self.\(assocName)", "A.\(assocName)"]
                            var inferredFromWhere: String? = nil
                            let selfMemberContainers = gatherMemberContainers(includingConstrained: false)
                            let methodOnlyPlaceholders: Set<String> = {
                                var res: Set<String> = ["GenericA", "GenericB", "GenericC", "GenericD"]
                                res.formUnion(TypeNode.placeholderAlphabet.map { "\($0)1" })
                                res.formUnion(TypeNode.placeholderAlphabet.map { "\($0)2" })
                                if !self.isGeneric {
                                    res.formUnion(["A", "B", "C", "D", "E", "F", "G"])
                                }
                                return res
                            }()
                            func isValidInferredType(_ raw: String) -> Bool {
                                let t = raw.trimmingCharacters(in: .whitespaces)
                                guard !t.isEmpty, t != "Any", !t.contains("Self."), !t.contains("Self ") else { return false }
                                if methodOnlyPlaceholders.contains(t) { return false }
                                // Reject bare references to method-only generic params like A1 or GenericA
                                if let reg = try? NSRegularExpression(pattern: #"\b(?:Generic[A-D]|[A-G][12])\b"#, options: []) {
                                    let nsT = t as NSString
                                    if reg.firstMatch(in: t, options: [], range: NSRange(location: 0, length: nsT.length)) != nil {
                                        return false
                                    }
                                }
                                return true
                            }
                            func parseEqSides(in sig: String) -> [(lhs: String, rhs: String)] {
                                guard let wr = sig.range(of: " where ") else { return [] }
                                let body = String(sig[wr.upperBound...])
                                return body.splitByCommaRespectingBrackets().compactMap { part in
                                    guard let eq = part.range(of: "==") else { return nil }
                                    let l = String(part[..<eq.lowerBound]).trimmingCharacters(in: .whitespaces)
                                    let r = String(part[eq.upperBound...]).trimmingCharacters(in: .whitespaces)
                                    return (!l.isEmpty && !r.isEmpty) ? (l, r) : nil
                                }
                            }
                            func extractWrapper(from expr: String) -> (wrapper: String, args: [String])? {
                                guard let lt = expr.firstIndex(of: "<"), expr.hasSuffix(">") else { return nil }
                                let w = String(expr[..<lt]).trimmingCharacters(in: .whitespaces).components(separatedBy: ".").last ?? ""
                                let inner = String(expr[expr.index(after: lt)..<expr.index(before: expr.endIndex)])
                                let args = inner.splitByCommaRespectingBrackets().map { $0.trimmingCharacters(in: .whitespaces) }
                                return (!w.isEmpty && !args.isEmpty) ? (w, args) : nil
                            }
                            let referencedOutsideWhere = protoNode.members.values.contains { req in
                                let sig: String
                                switch req {
                                case .method(_, let ms, _):
                                    sig = ms.range(of: " where ").map { String(ms[..<$0.lowerBound]) } ?? ms
                                case .property(_, let ty, _, _): sig = ty
                                case .initializer(let s):
                                    sig = s.range(of: " where ").map { String(s[..<$0.lowerBound]) } ?? s
                                default: return false
                                }
                                return sig.containsWord(assocName)
                            }
                            if !referencedOutsideWhere {
                                outerReq: for req in protoNode.members.values {
                                    guard case .method(let pmName, let pmSig, let pmStatic) = req else { continue }
                                    let pmBase = pmName.split(separator: "<", maxSplits: 1).first.map(String.init) ?? pmName
                                    let pEqs = parseEqSides(in: pmSig)
                                    guard !pEqs.isEmpty else { continue }
                                    for pEq in pEqs {
                                        let pairs = [(pEq.lhs, pEq.rhs), (pEq.rhs, pEq.lhs)]
                                        for (targetSide, otherSide) in pairs {
                                            // Pattern 1: Self.Assoc == GP.Prop
                                            if targetTokens.contains(targetSide),
                                               let dotIdx = otherSide.firstIndex(of: ".") {
                                                let propName = String(otherSide[otherSide.index(after: dotIdx)...])
                                                if !propName.isEmpty && !propName.contains(".") {
                                                    for container in selfMemberContainers {
                                                        for sm in container.values {
                                                            guard case .method(let smName, let smSig, let smStatic) = sm,
                                                                  smStatic == pmStatic,
                                                                  (smName.split(separator: "<", maxSplits: 1).first.map(String.init) ?? smName) == pmBase else { continue }
                                                            for sEq in parseEqSides(in: smSig) {
                                                                for (sA, sB) in [(sEq.lhs, sEq.rhs), (sEq.rhs, sEq.lhs)] {
                                                                    if sA.hasSuffix(".\(propName)") {
                                                                        let cleaned = qualifyShadowedEnclosingTypes(sB, parser: parser)
                                                                        if isValidInferredType(cleaned) {
                                                                            inferredFromWhere = cleaned
                                                                            break outerReq
                                                                        }
                                                                    }
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                            // Pattern 2: GP.Element == Wrapper<..., Self.Assoc, ...>
                                            if let pWrap = extractWrapper(from: targetSide),
                                               let idx = pWrap.args.firstIndex(where: { targetTokens.contains($0) }) {
                                                for container in selfMemberContainers {
                                                    for sm in container.values {
                                                        guard case .method(let smName, let smSig, let smStatic) = sm,
                                                              smStatic == pmStatic,
                                                              (smName.split(separator: "<", maxSplits: 1).first.map(String.init) ?? smName) == pmBase else { continue }
                                                        for sEq in parseEqSides(in: smSig) {
                                                            for sSide in [sEq.lhs, sEq.rhs] {
                                                                if let sWrap = extractWrapper(from: sSide),
                                                                   sWrap.wrapper == pWrap.wrapper,
                                                                   idx < sWrap.args.count {
                                                                    let cleaned = qualifyShadowedEnclosingTypes(sWrap.args[idx], parser: parser)
                                                                    if isValidInferredType(cleaned) {
                                                                        inferredFromWhere = cleaned
                                                                        break outerReq
                                                                    }
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            if let inferred = inferredFromWhere {
                                lines.append("\(nextIndent)public typealias \(assocName) = \(inferred)")
                                continue
                            }
                        }

                        if let boundStr = boundStr, !boundStr.isEmpty {
                            if assocName == "Body" {
                                continue
                            }
                            let nonConstrained = gatherMemberContainers(includingConstrained: false)
                            let hasConcreteWitnessMember = protoNode.members.values.contains { req in
                                switch req {
                                case .method(let mn, let sig, _):
                                    guard sig.containsWord(assocName) else { return false }
                                    let reqBase = mn.split(separator: "<").first.map(String.init) ?? mn
                                    return nonConstrained.contains { c in
                                        c.values.contains { m in
                                            if case .method(let cmn, let csig, _) = m {
                                                let cmBase = cmn.split(separator: "<").first.map(String.init) ?? cmn
                                                return cmBase == reqBase && !csig.contains("Self.\(assocName)")
                                            }
                                            return false
                                        }
                                    }
                                case .property(let pn, let ty, _, _):
                                    guard ty.containsWord(assocName) else { return false }
                                    return nonConstrained.contains { c in
                                        c.values.contains { m in
                                            if case .property(let cpn, let cty, _, _) = m {
                                                return cpn == pn && !cty.contains("Self.\(assocName)")
                                            }
                                            return false
                                        }
                                    }
                                case .initializer(let sig):
                                    guard sig.containsWord(assocName),
                                          let openP = sig.firstIndex(of: "(") else { return false }
                                    let rest = sig[sig.index(after: openP)...]
                                    let firstLabel = rest.split(separator: ":").first?.trimmingCharacters(in: .whitespaces) ?? ""
                                    return nonConstrained.contains { c in
                                        c.values.contains { m in
                                            if case .initializer(let ms) = m, !ms.contains("Self.\(assocName)"),
                                               let mop = ms.firstIndex(of: "(") {
                                                let mrest = ms[ms.index(after: mop)...]
                                                let mLabel = mrest.split(separator: ":").first?.trimmingCharacters(in: .whitespaces) ?? ""
                                                return mLabel == firstLabel
                                            }
                                            return false
                                        }
                                    }
                                default:
                                    return false
                                }
                            }
                            if !hasConcreteWitnessMember && self.isGeneric &&
                               self.members.values.contains(where: {
                                   if case .initializer(let s) = $0 { return s.contains(": A)") || s.contains(": A,") }
                                   return false
                               }) {
                                lines.append("\(nextIndent)public typealias \(assocName) = A")
                            } else if !hasConcreteWitnessMember, let witness = resolveWitness(forBound: boundStr) {
                                lines.append("\(nextIndent)public typealias \(assocName) = \(witness)")
                            } else if !hasConcreteWitnessMember,
                                      let cpNode = Self.findNestedType(path: boundStr.trimmingCharacters(in: .whitespaces), in: modNode, defaultModule: parser.defaultModule) ?? modNode.nestedTypes[boundStr.trimmingCharacters(in: .whitespaces)],
                                      cpNode.kind == "protocol",
                                      cpNode.members.values.allSatisfy({
                                          switch $0 {
                                          case .associatedType: return false
                                          case .property(_, let ty, _, _): return !ty.contains("Self") && !ty.contains("A.")
                                          case .method(_, let ms, _): return !ms.contains("Self") && !ms.contains("A.")
                                          default: return false
                                          }
                                      }) {
                                let cleanBound = boundStr.trimmingCharacters(in: .whitespaces)
                                let stubName = "_Default_\(assocName)"
                                lines.append("\(nextIndent)public struct \(stubName): \(cleanBound) {")
                                for cm in cpNode.members.values {
                                    switch cm {
                                    case .property(let pn, let pt, let isRO, let isSt):
                                        let st = isSt ? "static " : ""
                                        let acc = isRO ? "{ get { fatalError() } }" : "{ get { fatalError() } set {} }"
                                        lines.append("\(nextIndent)    public \(st)var \(pn): \(pt.replaceWord("A", with: "Self")) \(acc)")
                                    case .method(_, let ms, let isSt):
                                        let st = isSt ? "static " : ""
                                        lines.append("\(nextIndent)    public \(st)func \(ms.replaceWord("A", with: "Self")) { fatalError() }")
                                    default:
                                        break
                                    }
                                }
                                lines.append("\(nextIndent)}")
                                lines.append("\(nextIndent)public typealias \(assocName) = \(stubName)")
                            }
                        } else {
                            if assocName == "ElementType" {
                                let arrayInits = self.members.values.filter {
                                    if case .initializer(let s) = $0 { return s.hasPrefix("init(_ arg1: [") }
                                    return false
                                }.count
                                if arrayInits >= 2 {
                                    for m in self.members.values {
                                        switch m {
                                        case .property(let mn, let mt, _, false) where (mn == "subscript" || mn == "`subscript`"):
                                            if let ar = mt.range(of: "->", options: .backwards) {
                                                let ret = String(mt[ar.upperBound...]).trimmingCharacters(in: .whitespaces)
                                                if !ret.isEmpty && ret != "Any" {
                                                    lines.append("\(nextIndent)public typealias ElementType = \(ret)")
                                                }
                                            }
                                        case .method(let mn, let ms, false) where (mn == "subscript" || mn == "`subscript`"):
                                            if let ar = ms.range(of: "->", options: .backwards) {
                                                let ret = String(ms[ar.upperBound...]).trimmingCharacters(in: .whitespaces)
                                                if !ret.isEmpty && ret != "Any" {
                                                    lines.append("\(nextIndent)public typealias ElementType = \(ret)")
                                                }
                                            }
                                        default:
                                            break
                                        }
                                        if lines.last?.contains("typealias ElementType") == true { break }
                                    }
                                    if lines.last?.contains("typealias ElementType") == true { continue }
                                }
                            }
                            let referencedInSelfProto = protoNode.members.values.contains { req in
                                switch req {
                                case .method(_, let sig, _): return sig.containsWord(assocName)
                                case .property(_, let ty, _, _): return ty.containsWord(assocName)
                                case .initializer(let sig): return sig.containsWord(assocName)
                                default: return false
                                }
                            }
                            var referencedInOtherConformedProtoWithWitness = false
                            if !referencedInSelfProto {
                                let selfContainersForWitness: [[String: MemberKind]] = [self.members, self.extensionMembers]
                                outerOther: for conf in self.conformances {
                                    var cPath = conf.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "any ", with: "")
                                    let shieldedPrefix = "___SHIELDED_\(parser.defaultModule)___."
                                    if !parser.defaultModule.isEmpty && cPath.hasPrefix(shieldedPrefix) {
                                        cPath = String(cPath.dropFirst(shieldedPrefix.count))
                                    } else if !parser.defaultModule.isEmpty && cPath.hasPrefix("\(parser.defaultModule).") {
                                        cPath = String(cPath.dropFirst(parser.defaultModule.count + 1))
                                    }
                                    guard let cpNode = modNode.nestedTypes[cPath] ?? Self.findNestedType(path: cPath, in: modNode, defaultModule: parser.defaultModule),
                                          cpNode !== protoNode,
                                          cpNode.kind == "protocol" else { continue }
                                    for req in cpNode.members.values {
                                        switch req {
                                        case .method(let rName, let sig, let rStatic):
                                            guard sig.containsWord(assocName) else { continue }
                                            let rBase = rName.split(separator: "<", maxSplits: 1).first.map(String.init) ?? rName
                                            for container in selfContainersForWitness {
                                                for sm in container.values {
                                                    if case .method(let sName, _, let sStatic) = sm,
                                                       sStatic == rStatic,
                                                       (sName.split(separator: "<", maxSplits: 1).first.map(String.init) ?? sName) == rBase {
                                                        referencedInOtherConformedProtoWithWitness = true
                                                        break outerOther
                                                    }
                                                }
                                            }
                                        case .property(let rName, let ty, _, let rStatic):
                                            guard ty.containsWord(assocName) else { continue }
                                            for container in selfContainersForWitness {
                                                for sm in container.values {
                                                    if case .property(let sName, _, _, let sStatic) = sm,
                                                       sName == rName && sStatic == rStatic {
                                                        referencedInOtherConformedProtoWithWitness = true
                                                        break outerOther
                                                    }
                                                }
                                            }
                                        case .initializer(let sig):
                                            guard sig.containsWord(assocName) else { continue }
                                            for sm in self.members.values {
                                                if case .initializer = sm {
                                                    referencedInOtherConformedProtoWithWitness = true
                                                    break outerOther
                                                }
                                            }
                                        default:
                                            continue
                                        }
                                    }
                                }
                            }
                            guard !(referencedInSelfProto || referencedInOtherConformedProtoWithWitness) else { continue }
                            lines.append("\(nextIndent)public typealias \(assocName) = Any")
                        }
                    }
                }
            }
    }

    // Renders every one of this type's own `members` (methods, properties, initializers,
    // enum cases, subscripts, associated types) into `lines`, in the same fixed order
    // (enum cases, then initializers, then everything else alphabetized) generateCode has
    // always used. By far generateCode's largest phase; extracted verbatim, including its own
    // ContiguousBytes-filtered/sorted member list and per-member override-detection, which
    // are only ever needed here.
    /// Qualifies `AncName.MemberType` with `___SHIELDED_<defaultModule>___` when `AncName`
    /// is an enclosing ancestor type that shadows a top-level type in `defaultModule` which
    /// actually owns `MemberType`.
    func qualifyShadowedEnclosingTypes(_ text: String, parser: Parser?) -> String {
        guard let parser = parser,
              !parser.defaultModule.isEmpty,
              let modNode = parser.modules[parser.defaultModule],
              self.parent != nil else { return text }
        var result = text
        var anc: TypeNode? = self
        while let a = anc, a.parent != nil {
            if a.name != parser.defaultModule,
               let topNode = modNode.nestedTypes[a.name],
               topNode !== a {
                let escapedAnc = NSRegularExpression.escapedPattern(for: a.name)
                let pat = "(?<![A-Za-z0-9_.])\(escapedAnc)\\.([A-Za-z_][A-Za-z0-9_]*)(?![A-Za-z0-9_])"
                if let regex = try? NSRegularExpression(pattern: pat, options: []) {
                    let nsRes = result as NSString
                    let matches = regex.matches(in: result, options: [], range: NSRange(location: 0, length: nsRes.length))
                    for m in matches.reversed() {
                        guard let memberRange = Range(m.range(at: 1), in: result),
                              let wholeRange = Range(m.range, in: result) else { continue }
                        let memberName = String(result[memberRange])
                        if a.nestedTypes[memberName] == nil && topNode.nestedTypes[memberName] != nil {
                            result.replaceSubrange(wholeRange, with: "___SHIELDED_\(parser.defaultModule)___.\(a.name).\(memberName)")
                        }
                    }
                }
            }
            anc = a.parent
        }
        return result
    }

    private func renderMembers(n: String, finalKind: String, isProtocol: Bool, isEnum: Bool, inScope: Set<String>, selfReplaceWith: String, hasCases: Bool, hasPayloadCase: Bool, isFinalClass: Bool, nextIndent: String, parser: Parser?, into lines: inout [String]) {
        if isProtocol, let parser = parser {
            let hasUnresolvableExternalSuperProto = self.conformances.contains { conf in
                let clean = conf.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "any ", with: "")
                let parts = clean.components(separatedBy: ".")
                guard parts.count >= 2 else { return false }
                let mod = parts[0]
                guard !mod.isEmpty, mod != parser.defaultModule, mod != "Swift" else { return false }
                return parser.getFrameworkInterfaceContent(module: mod).isEmpty
            }
            if hasUnresolvableExternalSuperProto {
                let existingAssoc = getAllAssociatedTypes(parser: parser)
                var discoveredAssocs = Set<String>()
                if let assocReg = try? NSRegularExpression(pattern: #"\bA\.([A-Z][A-Za-z0-9_]*)\b"#, options: []) {
                    for member in members.values {
                        let rawText: String
                        switch member {
                        case .property(_, let ty, _, _): rawText = ty
                        case .method(_, let sig, _): rawText = sig
                        case .initializer(let sig): rawText = sig
                        default: continue
                        }
                        let nsText = rawText as NSString
                        for m in assocReg.matches(in: rawText, options: [], range: NSRange(location: 0, length: nsText.length)) {
                            let assoc = nsText.substring(with: m.range(at: 1))
                            if !["Type", "Protocol", "Self"].contains(assoc) && !existingAssoc.contains(assoc) {
                                discoveredAssocs.insert(assoc)
                            }
                        }
                    }
                }
                for assoc in discoveredAssocs.sorted() {
                    let key = "associatedtype \(assoc)"
                    if members[key] == nil && members[assoc] == nil {
                        members[key] = .associatedType("associatedtype \(assoc)")
                    }
                }
            }
        }
        // ContiguousBytes.withUnsafeBytes is declared `rethrows`; the ABI sometimes exposes a
        // spurious `throws`-only overload for it (its actual witness in the real module has no
        // separate throws-only entry) which can't coexist with the synthesized rethrows fallback
        // below — drop it so only the rethrows-conforming version is emitted.
        let membersFilteredForContiguousBytes: [MemberKind]
        if hasConformance("ContiguousBytes") {
            membersFilteredForContiguousBytes = members.values.filter {
                if case .method(let n, let sig, _) = $0 {
                    return !((n == "withUnsafeBytes" || n.hasPrefix("withUnsafeBytes<")) && !sig.contains("rethrows"))
                }
                return true
            }
        } else {
            membersFilteredForContiguousBytes = Array(members.values)
        }
        let sortedMembers = membersFilteredForContiguousBytes.sorted(by: {
            switch ($0, $1) {
            case (.enumCase(let n1, _, _), .enumCase(let n2, _, _)): return n1 < n2
            case (.enumCase(_, _, _), _): return true
            case (_, .enumCase(_, _, _)): return false
            case (.initializer(_), .initializer(_)): return false
            case (.initializer(_), _): return true
            case (_, .initializer(_)): return false
            case (.property(let n1, _, _, _), .property(let n2, _, _, _)): return n1 < n2
            default: return false
            }
        })

        if isEnum && !hasCases {
            lines.append("\(nextIndent)case _mock")
        }

        var generatedMethods = Set<String>()
        var generatedInitializers = Set<String>()
        var generatedProperties = Set<String>()
        var generatedEnumCases = Set<String>()

        for member in sortedMembers {
            let isOverride: Bool
            switch member {
            case .initializer(let sig):
                if (baseClass == "NSObject" || (isObjcBridged && self.kind == "class" && baseClass == nil)) && sig.starts(with: "init()") {
                    isOverride = true
                } else if baseClass == "NSManagedObject" && sig.contains("init(entity:") && sig.contains("insertInto:") {
                    isOverride = true
                } else if baseClass == "NSView" && sig.starts(with: "init(frame:") {
                    isOverride = true
                } else if baseClass != nil && sig.contains("init(symbol:") && sig.contains("converter:") {
                    isOverride = true
                } else {
                    isOverride = false
                }
            case .property(let n, _, _, _):
                isOverride = !isObjcBridged && (baseClass == "NSObject" || baseClass == "NSManagedObject") && ["description", "hash", "debugDescription"].contains(n)
            case .method(let n, let sig, _):
                if !isObjcBridged && (baseClass == "NSObject" || baseClass == "NSManagedObject") && ["isEqual", "didChangeValue", "willChangeValue"].contains(n) {
                    isOverride = true
                } else if !isObjcBridged && baseClass == "NSManagedObject" && ["willSave", "didSave", "validateForInsert", "validateForUpdate", "validateForDelete", "awakeFromInsert", "awakeFromFetch", "prepareForDeletion", "willTurnIntoFault", "didTurnIntoFault"].contains(n) {
                    isOverride = true
                } else if baseClass != nil && n == "baseUnit" {
                    isOverride = true
                } else if baseClass == "Foundation.Dimension" && n == "encode" && sig.contains("NSCoder") {
                    isOverride = true
                } else {
                    isOverride = false
                }
            default:
                isOverride = false
            }
            
            let overrideMod = isOverride ? "override " : ""
            
            switch member {
            case .enumCase(let name, let payload, let hasLabel):
                if generatedEnumCases.contains(name) { continue }
                generatedEnumCases.insert(name)
                var indirectPrefix = ""
                if self.kind == "enum", let payload = payload {
                    if payload.containsWord(self.name) {
                        indirectPrefix = "indirect "
                    }
                }
                if let payload = payload {
                    let cleanPayload = qualifyShadowedEnclosingTypes(
                        payload.replaceWord(name, with: "").replaceWord("Self", with: ""),
                        parser: parser
                    )
                    var topLevelCommas = 0
                    var depth = 0
                    for c in cleanPayload {
                        if c == "(" || c == "<" || c == "[" { depth += 1 }
                        else if c == ")" || c == ">" || c == "]" { depth -= 1 }
                        else if c == "," && depth == 0 {
                            topLevelCommas += 1
                        }
                    }
                    if topLevelCommas == 0 {
                        if hasLabel {
                            lines.append("\(nextIndent)\(indirectPrefix)case \(escapeKeyword(name))(\(name): \(cleanPayload))")
                        } else {
                            lines.append("\(nextIndent)\(indirectPrefix)case \(escapeKeyword(name))(_: \(cleanPayload))")
                        }
                    } else {
                        lines.append("\(nextIndent)\(indirectPrefix)case \(escapeKeyword(name))(\(cleanPayload))")
                    }
                } else {
                    lines.append("\(nextIndent)case \(escapeKeyword(name))")
                }
            case .initializer(let sig):
                var cleanedSig = injectDefaultArguments(signature: sig, methodName: "init", isStatic: false, parser: parser)
                
                var initGenericInScope = Set<String>()
                if let openAngle = cleanedSig.firstIndex(of: "<"),
                   let openParen = cleanedSig.firstIndex(of: "("),
                   openAngle < openParen {
                    var depth = 0
                    var closeAngle: String.Index? = nil
                    var i = openAngle
                    while i < openParen {
                        if cleanedSig[i] == "<" { depth += 1 }
                        else if cleanedSig[i] == ">" {
                            depth -= 1
                            if depth == 0 { closeAngle = i; break }
                        }
                        i = cleanedSig.index(after: i)
                    }
                    if let ca = closeAngle {
                        let inside = String(cleanedSig[cleanedSig.index(after: openAngle)..<ca])
                        for param in inside.components(separatedBy: ",") {
                            var p = param.trimmingCharacters(in: .whitespaces)
                            if p.hasPrefix("each ") {
                                p = String(p.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            }
                            if !p.isEmpty { initGenericInScope.insert(p) }
                        }
                    }
                }
                let effectiveScope = inScope.union(initGenericInScope)

                if isProtocol {
                    cleanedSig = cleanedSig.replacePlaceholderDotsWithSelf(validAssoc: getAllAssociatedTypes(parser: parser))
                    cleanedSig = cleanedSig.replaceWord("A", with: "Self")
                    let hasTransAssoc = isProtocol && getAllAssociatedTypes(parser: parser).contains("Transformer")
                    let hasExecConfig = isProtocol && members.values.contains { if case .associatedType(let a) = $0 { return a.contains("Executor") }; return false }
                    if hasTransAssoc {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Transformer.Input", with: "___SELF_TRANS_INPUT___")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Transformer.Output", with: "___SELF_TRANS_OUTPUT___")
                    }
                    if hasExecConfig { cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Executor.Configuration", with: "___SELF_EXEC_CONFIG___") }
                    if self.name == "_CMObjectiveCBridgeableWithRawValue" {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.RawValue._ObjectiveCType", with: "Self._ObjectiveCType")
                    }
                    cleanedSig = cleanedSig.replaceMultiSegmentSelfPathsWithAny()
                    if hasTransAssoc {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_TRANS_INPUT___", with: "Self.Transformer.Input")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_TRANS_OUTPUT___", with: "Self.Transformer.Output")
                    }
                    if hasExecConfig { cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_EXEC_CONFIG___", with: "Self.Executor.Configuration") }
                } else {
                    cleanedSig = cleanedSig.replaceGenericPlaceholderPathsWithAny(inScope: effectiveScope, extraAllowed: extraAllowedAssocTypes(for: cleanedSig, parser: parser), allowedByParam: allowedAssocTypesByParam(for: cleanedSig, parser: parser))
                }
                
                let localCleanScope = { (s: String) -> String in
                    var placeholders = ["A", "B", "C", "D", "E", "F", "G"]
                    placeholders += TypeNode.placeholderAlphabet.map { "\($0)1" }
                    placeholders += TypeNode.placeholderAlphabet.map { "\($0)2" }
                    placeholders += ["A3", "B3", "C3", "D3", "E3", "F3", "G3"]
                    return self.eraseOutOfScopePlaceholders(s, inScope: effectiveScope, placeholders: placeholders)
                }
                cleanedSig = localCleanScope(cleanedSig)
                
                for param in initGenericInScope {
                    var isPack = false
                    if let openBracket = cleanedSig.firstIndex(of: "<"),
                       let closeBracket = cleanedSig.firstIndex(of: ">"),
                       openBracket < closeBracket {
                        let bracketContent = String(cleanedSig[openBracket...closeBracket])
                        if bracketContent.contains("each \(param)") {
                            isPack = true
                        }
                    }
                    if isPack {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "<\(param)>", with: "<each \(param)>")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "<\(param),", with: "<each \(param),")
                        cleanedSig = cleanedSig.replacingOccurrences(of: ", \(param),", with: ", each \(param),")
                        cleanedSig = cleanedSig.replacingOccurrences(of: ", \(param)>", with: ", each \(param)>")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "repeat \(param)", with: "repeat each \(param)")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "repeat  \(param)", with: "repeat each \(param)")
                        // "repeat each A.Member" parses as "repeat (each A.Member)" — invalid,
                        // since a pack-expansion member access must bind the pack element first:
                        // "repeat (each A).Member". Parenthesize when a member access follows.
                        cleanedSig = cleanedSig.replacingOccurrences(of: "repeat each \(param).", with: "repeat (each \(param)).")
                        if cleanedSig.contains("repeat ") && cleanedSig.contains("<\(param).") {
                            cleanedSig = cleanedSig.replacingOccurrences(of: "<\(param).", with: "<(each \(param)).")
                        }
                        
                        if let whereRange = cleanedSig.range(of: " where ") {
                            let before = String(cleanedSig[..<whereRange.upperBound])
                            let after = String(cleanedSig[whereRange.upperBound...])
                            let constraints = after.splitByCommaRespectingBrackets()
                            var newConstraints = [String]()
                            for c in constraints {
                                let trimmed = c.trimmingCharacters(in: .whitespaces)
                                if trimmed.contains(param) && !trimmed.contains("repeat each \(param)") {
                                    let replaced = trimmed.replaceWord(param, with: "repeat each \(param)")
                                    newConstraints.append(replaced)
                                } else {
                                    newConstraints.append(c)
                                }
                            }
                            cleanedSig = before + newConstraints.joined(separator: ", ")
                        }
                    }
                }
                
                if self.nestedTypes["Error"] != nil && cleanedSig.contains(" where ") && cleanedSig.contains(": Error") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: #": Error(?![A-Za-z0-9_])"#, with: ": Swift.Error", options: .regularExpression)
                }
                cleanedSig = fixPackRefs(qualifyShadowedEnclosingTypes(cleanedSig, parser: parser), parser: parser)
                cleanedSig = TypeNode.disambiguateDuplicateParameterNames(in: cleanedSig)
                var normalizedSig = cleanedSig
                if let parser = parser, !parser.defaultModule.isEmpty {
                    normalizedSig = normalizedSig.replacingOccurrences(of: "\(parser.defaultModule).", with: "")
                }
                normalizedSig = normalizedSig.replacingOccurrences(of: " ", with: "")
                if generatedInitializers.contains(normalizedSig) { continue }
                generatedInitializers.insert(normalizedSig)
                
                let isMainActorIsolatedUI = hasConformance("View") || hasConformance("SwiftUI.View") || hasConformance("ViewModifier") || hasConformance("SwiftUI.ViewModifier") || hasConformance("AppExtensionScene") || hasConformance("WidgetConfiguration") || hasConformance("SwiftUI.WidgetConfiguration") || hasConformance("ControlWidgetConfiguration") || hasConformance("SwiftUI.ControlWidgetConfiguration") || hasConformance("ControlWidgetTemplate") || hasConformance("SwiftUI.ControlWidgetTemplate")
                let nonisolatedInitMod = (cleanedSig.contains("init(from:") && isMainActorIsolatedUI && (hasConformance("Decodable") || hasConformance("Codable"))) ? "nonisolated " : ""
                if isProtocol { lines.append("\(nextIndent)\(cleanedSig)") }
                else if isEnum {
                    lines.append("\(nextIndent)\(nonisolatedInitMod)public \(cleanedSig) { fatalError() }")
                }
                else if isObjcBridged && self.kind == "class" {
                    // Swift extension on an ObjC class: use @nonobjc convenience init to produce
                    // the So-prefixed mangled symbols without conflicting with the ObjC -init.
                    lines.append("\(nextIndent)@nonobjc public \(overrideMod)convenience \(cleanedSig) { fatalError() }")
                } else {
                    // For classes, ensure the init body is non-empty to force symbol emission.
                    // If it's NSObject and has no uninitialized stored properties, use super.init(), otherwise fatalError().
                    let initBody = (isOverride && cleanedSig.starts(with: "init()") && !hasStoredPropertiesForInit) ? "{ super.init() }" : "{ fatalError() }"
                    let isCoderInit = cleanedSig.contains("init?(coder:") || cleanedSig.contains("init(coder:")
                    let isRequired = finalKind == "class" && (isCoderInit || (!isFinalClass && (cleanedSig.contains("init(from:") || !self.conformances.isEmpty)))
                    let requiredMod = isRequired ? "required " : ""
                    lines.append("\(nextIndent)\(nonisolatedInitMod)\(requiredMod)public \(overrideMod)\(cleanedSig) \(initBody)")
                }
            case .property(let n, let t, let isReadOnly, let isStatic):
                // Swift forbids a static property with the exact same name as a nested type in the same type body.
                if isStatic && !isProtocol && self.nestedTypes[n] != nil {
                    continue
                }
                // Subscripts can have multiple overloads (e.g. subscript([Int]) and subscript(Int...))
                // so include the type signature in the dedup key to allow both to emit.
                let isSubscriptMember = n == "subscript" || n == "`subscript`"
                let propKey = isSubscriptMember
                    ? "\(isStatic ? "static" : "instance")-\(n)-\(t)"
                    : "\(isStatic ? "static" : "instance")-\(n)"
                if n.hasPrefix("$") && !isProtocol {
                    let baseName = String(n.dropFirst())
                    let baseKey = isStatic ? "static \(baseName)" : baseName
                    if case .property(_, let baseType, let baseRO, let baseStatic)? = members[baseKey],
                       baseStatic == isStatic,
                       synthesizedPropertyWrapper(for: baseName, propType: baseType.trimmingCharacters(in: .whitespaces), isReadOnly: baseRO, isStatic: isStatic, finalKind: finalKind, parser: parser) != nil {
                        continue
                    }
                }
                if generatedProperties.contains(propKey) { continue }
                generatedProperties.insert(propKey)
                
                // Like rawValue below: allCases is normally compiler-synthesized for a
                // CaseIterable enum, but that synthesis requires every case to carry no
                // associated value — for a payload-carrying enum (see hasPayloadCase above)
                // it must be a real, manually-implemented static member instead (confirmed via
                // the real ABI: Google_Protobuf_NullValue exports both an allCases getter AND
                // its property descriptor, which wouldn't exist for compiler-synthesized code).
                if n == "allCases" && isEnum && !hasPayloadCase { continue }
                // Normally `rawValue`/`init(rawValue:)` are compiler-synthesized from the
                // `: Int`-style raw-type inheritance and shouldn't be redeclared. But when the
                // enum has a payload-carrying case (see hasPayloadCase above) or a non-primitive
                // raw type (e.g. NSString), the raw type is NOT in the inheritance list, so
                // `rawValue` must be rendered as a real, manually-implemented member instead.
                let hasPrimitiveRawType = rawType.map {
                    Self.primitiveRawTypes.contains($0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "Swift.", with: ""))
                } ?? false
                if n == "rawValue" && isEnum && !hasPayloadCase && hasPrimitiveRawType { continue }
                // NSObject already declares description/hash/debugDescription; a Swift
                // extension on an ObjC-bridged class can't override them (extensions can't
                // override at all), and re-declaring them without `override` conflicts with the
                // inherited member — skip, relying on the real ObjC class's own inheritance.
                if isObjcBridged && baseClass == "NSObject" && ["description", "hash", "debugDescription"].contains(n) { continue }

                var t = t
                // ChartContent's `body` requirement is typed `Self.Body: ChartContent`, but its
                // ABI-visible witness never reveals a concrete Body type (mark types like
                // AreaMark/LineMark/PointMark render entirely through the static
                // _makeChartContent/_layoutChartContent/_renderChartContent hooks) — the raw
                // demangled type is a placeholder path like "A.Body" that later collapses to a
                // bare `Any`, which can't satisfy an associated-type-typed requirement.
                // `Swift.Never` genuinely conforms to ChartContent in the real module.
                if n == "body" &&
                   (hasConformance("ChartContent") || hasConformance("TransferRepresentation") || hasConformance("MapContent")) &&
                   (t == "Any" || t.range(of: "^[A-Z][A-Za-z0-9_]*\\.Body$", options: .regularExpression) != nil) {
                    t = "Never"
                }
                // VectorizedAreaPlotContent/VectorizedBarPlotContent/etc. have a real `body:
                // some Charts.ChartContent`, but simplifyType's `some`-return heuristic can't
                // see the enclosing type's conformances at parse time and defaults every
                // `body`-named opaque return to `some SwiftUI.View` — wrong here since these
                // types conform to ChartContent/VectorizedChartContent, not View.
                if n == "body" && t == "some SwiftUI.View" &&
                   (hasConformance("ChartContent") || hasConformance("VectorizedChartContent")) &&
                   !hasConformance("View") && !hasConformance("SwiftUI.View") {
                    t = "some Charts.ChartContent"
                }
                if n == "body" && (t == "some SwiftUI.View" || t == "some Sendable") &&
                   (hasConformance("AppExtensionScene") || hasConformance("TransferRepresentation") || hasConformance("Gesture") || hasConformance("SwiftUI.Gesture") || hasConformance("WidgetConfiguration") || hasConformance("SwiftUI.WidgetConfiguration") || hasConformance("ControlWidgetConfiguration") || hasConformance("SwiftUI.ControlWidgetConfiguration") || hasConformance("ControlWidgetTemplate") || hasConformance("SwiftUI.ControlWidgetTemplate")) &&
                   !hasConformance("View") && !hasConformance("SwiftUI.View") {
                    t = "Never"
                }
                if n == "defaultResolverSpecification" && isStatic && t == "some Sendable" && hasConformance("_IntentValue") {
                    t = "AppIntents.EmptyResolverSpecification<Self>"
                }
                if n == "ancestorSpace" && hasConformance("CoordinateSpace3D") && t == "(some Sendable)?" {
                    t = "\(escapeKeyword(self.name))?"
                }
                if t == "some Sendable" && !isProtocol && !isStatic, let parser = parser,
                   let modNode = parser.modules[parser.defaultModule] {
                    var resolvedViewProp = false
                    for conf in conformances {
                        var protoName = conf.trimmingCharacters(in: .whitespaces)
                        if protoName.hasPrefix("any ") { protoName = String(protoName.dropFirst(4)) }
                        if !parser.defaultModule.isEmpty && protoName.hasPrefix("\(parser.defaultModule).") {
                            protoName = String(protoName.dropFirst(parser.defaultModule.count + 1))
                        }
                        if let protoNode = modNode.nestedTypes[protoName], protoNode.kind == "protocol" {
                            for pm in protoNode.members.values {
                                if case .property(let pn, var pt, _, false) = pm, pn == n {
                                    if pt.hasPrefix("Self.") { pt = String(pt.dropFirst(5)) }
                                    else if pt.hasPrefix("A.") { pt = String(pt.dropFirst(2)) }
                                    let isViewAssoc = protoNode.members.values.contains {
                                        if case .associatedType(let a) = $0 {
                                            return a.contains("\(pt):") && (a.contains("SwiftUI.View") || a.hasSuffix(": View") || a.hasSuffix(":View"))
                                        }
                                        return false
                                    }
                                    if isViewAssoc {
                                        t = "SwiftUI.EmptyView"
                                        resolvedViewProp = true
                                        break
                                    }
                                }
                            }
                        }
                        if resolvedViewProp { break }
                    }
                }
                // SpeechModule requires `var results: Self.Results` where `associatedtype
                // Results: Sendable, AsyncSequence` — same `some`-return heuristic gap as
                // ChartContent's body above, defaulting to `some Sendable` (satisfies Sendable
                // but not AsyncSequence). An opaque `some ... AsyncSequence` return needs a
                // concrete underlying type at the fatalError() call site to type-check (a
                // Never-returning body alone can't establish one) — use AsyncStream<Never>.
                if (n == "countProvider" || n == "durationProvider") && t == "some Sendable" {
                    if n == "countProvider" { t = "SleepMetrics.Counts" }
                    if n == "durationProvider" { t = "SleepMetrics.Durations" }
                }
                var resultsElementType = "Never"
                if n == "results" && t == "some Sendable" && hasConformance("SpeechModule") {
                    t = "some Sendable & AsyncSequence"
                    // SpeechModule's `associatedtype Result: SpeechModuleResult where Self.Result
                    // == Self.Results.Element` needs the AsyncSequence's Element to match a real
                    // SpeechModuleResult-conforming nested type (usually named "Result", but
                    // EndpointDetector names its own "ModuleOutput") — find it so the same-type
                    // constraint infers correctly instead of leaving Result unresolved.
                    if let resultTypeName = self.nestedTypes.values.first(where: { $0.conformances.contains("SpeechModuleResult") })?.name {
                        resultsElementType = resultTypeName
                    }
                }
                var cleanT = t
                let fullEnclosingPath = self.getEnclosingPath().isEmpty ? self.name : self.getEnclosingPath() + "." + self.name
                cleanT = cleanT.stripParentPrefix(parentName: fullEnclosingPath)

                cleanT = cleanT.replaceSelfPattern(parentName: self.name, enclosingPath: self.getEnclosingPath(), replaceWith: selfReplaceWith, defaultModule: parser?.defaultModule ?? "")
                cleanT = cleanT.replaceWordWithoutGeneric(self.name, with: selfReplaceWith, allowPrecededByDot: false)

                // Find the first `{` outside any `<...>` generic clause.
                // Preserve `Pack{A}` braces inside `<...>` for the Pack-fix regex in postProcess.
                var propBrace: String.Index? = nil
                var propAngleDepth = 0
                for propIdx in cleanT.indices {
                    switch cleanT[propIdx] {
                    case "<": propAngleDepth += 1
                    case ">": if propAngleDepth > 0 { propAngleDepth -= 1 }
                    case "{": if propAngleDepth == 0 { propBrace = propIdx; break }
                    default: break
                    }
                    if propBrace != nil { break }
                }
                if let brace = propBrace {
                    cleanT = String(cleanT[..<brace]).trimmingCharacters(in: .whitespaces)
                }
                // Remove `}` outside `<...>` only.
                var propCleaned = ""
                var propAdepth = 0
                for ch in cleanT {
                    switch ch {
                    case "<": propAdepth += 1; propCleaned.append(ch)
                    case ">": if propAdepth > 0 { propAdepth -= 1 }; propCleaned.append(ch)
                    case "}": if propAdepth > 0 { propCleaned.append(ch) }
                    default: propCleaned.append(ch)
                    }
                }
                cleanT = propCleaned

                if isProtocol {
                    cleanT = cleanT.replacePlaceholderDotsWithSelf(validAssoc: getAllAssociatedTypes(parser: parser))
                    cleanT = cleanT.replaceWord("A", with: "Self")
                    let hasExecConfig = isProtocol && members.values.contains { if case .associatedType(let a) = $0 { return a.contains("Executor") }; return false }
                    if hasExecConfig { cleanT = cleanT.replacingOccurrences(of: "Self.Executor.Configuration", with: "___SELF_EXEC_CONFIG___") }
                    cleanT = cleanT.replaceMultiSegmentSelfPathsWithAny()
                    if hasExecConfig { cleanT = cleanT.replacingOccurrences(of: "___SELF_EXEC_CONFIG___", with: "Self.Executor.Configuration") }
                } else if !isSubscriptMember {
                    cleanT = cleanT.replaceGenericPlaceholderPathsWithAny(inScope: inScope, extraAllowed: extraAllowedAssocTypes(for: cleanT, parser: parser), allowedByParam: allowedAssocTypesByParam(for: cleanT, parser: parser))
                    cleanT = eraseOutOfScopePlaceholders(cleanT, inScope: inScope)
                } else {
                    var subGenericInScope = Set<String>()
                    if let openAngle = cleanT.firstIndex(of: "<"),
                       let openParen = cleanT.firstIndex(of: "("),
                       openAngle < openParen {
                        var depth = 0
                        var closeAngle: String.Index? = nil
                        var i = openAngle
                        while i < openParen {
                            if cleanT[i] == "<" { depth += 1 }
                            else if cleanT[i] == ">" {
                                depth -= 1
                                if depth == 0 { closeAngle = i; break }
                            }
                            i = cleanT.index(after: i)
                        }
                        if let ca = closeAngle {
                            let inside = String(cleanT[cleanT.index(after: openAngle)..<ca])
                            for param in inside.components(separatedBy: ",") {
                                let p = param.trimmingCharacters(in: .whitespaces)
                                if !p.isEmpty { subGenericInScope.insert(p) }
                            }
                        }
                    }
                    let effectiveScope = inScope.union(subGenericInScope)
                    cleanT = eraseOutOfScopePlaceholders(cleanT, inScope: effectiveScope)
                }

                cleanT = fixPackRefs(qualifyShadowedEnclosingTypes(cleanT, parser: parser), parser: parser)
                let staticMod = isStatic ? "static " : ""
                let isFinal = isSubscriptMember ? (self.finalMembers.contains("\(n)[\(t)]") || self.finalMembers.contains("\(n)[\(cleanT)]")) : self.finalMembers.contains(n)
                let finalMod = (!isStatic && self.kind == "class" && isFinal) ? "final " : ""
                if n == "subscript" || n == "`subscript`" {
                    lines.append(renderSubscript(cleanT: cleanT, isProtocol: isProtocol, isReadOnly: isReadOnly, staticMod: staticMod, finalMod: finalMod, overrideMod: overrideMod, nextIndent: nextIndent, inScope: inScope))
                } else if isProtocol {
                    let suffix = isReadOnly ? "{ get }" : "{ get set }"
                    lines.append("\(nextIndent)\(staticMod)var \(n): \(cleanT) \(suffix)")
                } else {
                    if n == "body" && cleanT == "some SwiftUI.View" && (hasConformance("Widget") || hasConformance("SwiftUI.Widget") || hasConformance("WidgetKit.Widget")) {
                        cleanT = "some SwiftUI.WidgetConfiguration"
                    }
                    if n == "body" && cleanT == "some SwiftUI.View" && (hasConformance("DynamicInstructions") || hasConformance("StoreContent") || hasConformance("WidgetConfiguration") || hasConformance("SwiftUI.WidgetConfiguration") || hasConformance("ControlWidgetConfiguration") || hasConformance("SwiftUI.ControlWidgetConfiguration") || hasConformance("ControlWidgetTemplate") || hasConformance("SwiftUI.ControlWidgetTemplate")) && !hasConformance("View") && !hasConformance("SwiftUI.View") {
                        cleanT = "Never"
                    }
                    if n == "ancestorSpace" && hasConformance("CoordinateSpace3D") && cleanT == "(some Sendable)?" {
                        cleanT = "\(escapeKeyword(self.name))?"
                    }
                    if cleanT.contains("some Sendable") || cleanT.contains("IdentifiedStoreContent<Any>"), let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                        for conf in conformances {
                            let confName = conf.components(separatedBy: ".").last ?? conf
                            if let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol" {
                                for pm in pNode.members.values {
                                    if case .property(let pn, let pt, _, _) = pm, pn == n, (pt.contains("Self.") || pt.contains("A.")) {
                                        let assocNames = pNode.members.values.compactMap { m -> String? in
                                            if case .associatedType(let decl) = m,
                                               (decl.contains(": SwiftUI.View") || decl.contains(": View")) {
                                                return decl.replacingOccurrences(of: "associatedtype ", with: "")
                                                    .components(separatedBy: ":").first?
                                                    .trimmingCharacters(in: .whitespaces)
                                            }
                                            return nil
                                        }
                                        if assocNames.contains(where: { pt.contains("Self.\($0)") || pt.contains("A.\($0)") }) {
                                            if cleanT == "some Sendable" {
                                                cleanT = "some SwiftUI.View"
                                            } else {
                                                cleanT = cleanT.replacingOccurrences(of: "<some Sendable>", with: "<SwiftUI.EmptyView>")
                                                cleanT = cleanT.replacingOccurrences(of: "IdentifiedStoreContent<Any>", with: "IdentifiedStoreContent<SwiftUI.EmptyView>")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    let defaultVal = TypeNode.defaultReturnValue(for: cleanT)
                    var getter = defaultVal == "fatalError()" ? "{ fatalError() }" : (defaultVal.isEmpty ? "{}" : "{ return \(defaultVal) }")
                    if n == "results" && t == "some Sendable & AsyncSequence" {
                        getter = "{ return AsyncStream<\(resultsElementType)> { _ in } }"
                    } else if n == "body" && (cleanT == "Never" || cleanT == "Swift.Never") {
                        getter = "{ return fatalError() }"
                    }
                    if n == "transferRepresentation" && isStatic && hasConformance("Transferable") && cleanT == "some Sendable" {
                        let exportParamType = (self.kind == "class" && !self.isGeneric) ? self.name : "Self"
                        lines.append("\(nextIndent)public static var transferRepresentation: some CoreTransferable.TransferRepresentation { CoreTransferable.ProxyRepresentation(exporting: { (_: \(exportParamType)) in \"\" }) }")
                        continue
                    }
                    let propKey = isStatic ? "static \(n)" : n
                    var isAsyncGetter = isReadOnly && self.asyncGetterMembers.contains(propKey) && !isNoncopyablePropertyType(cleanT, parser: parser)
                    if isAsyncGetter, let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                        for conf in self.conformances {
                            let confName = conf.components(separatedBy: ".").last ?? conf
                            if let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol",
                               pNode.members.values.contains(where: {
                                   if case .property(let pn, _, _, let pStatic) = $0 { return pn == n && pStatic == isStatic }
                                   return false
                               }) {
                                isAsyncGetter = false
                                break
                            }
                        }
                    }
                    let hasLifetime = isReadOnly && isLifetimeSpanType(cleanT)
                    let getKeyword = isAsyncGetter ? "get async" : "get"
                    let getPrefix = hasLifetime ? "@_lifetime(borrow self) \(getKeyword)" : getKeyword
                    let effectiveReadOnly = isReadOnly || cleanT.contains("repeat each ")
                    let suffix = effectiveReadOnly ? "{ \(getPrefix) \(getter) }" : "{ \(getPrefix) \(getter) set {} }"
                    // Instance properties confirmed genuinely stored by a "direct field offset
                    // for" ABI symbol (see storedMembers, populated in Parser.swift) must be
                    // emitted as a real stored "var", not the default computed-property
                    // rendering — their real accessor set (getter+modify+setter+field-offset)
                    // only matches a plain stored var. No initializer is needed: every
                    // generated init() unconditionally calls fatalError() (Never-returning),
                    // so Swift's definite-initialization check treats the property as
                    // unreachable-but-required and accepts it uninitialized (see the existing
                    // Mutex<> stored-let case below, which relies on the same property).
                    // Static/global stored properties are excluded here: their real ABI needs
                    // an "unsafeMutableAddressor" symbol, which Swift only emits when the whole
                    // module is built WITHOUT -enable-library-evolution — a build-flag change
                    // with much broader blast radius (confirmed: disabling it wholesale for
                    // AppleIntelligenceReporting raised its stub count from 65 to 307 by
                    // breaking unrelated witness-table/dispatch-thunk shapes), not something
                    // fixable per-property here.
                    if !isProtocol && !isAsyncGetter && !hasLifetime && overrideMod.isEmpty,
                       let pw = synthesizedPropertyWrapper(for: n, propType: cleanT, isReadOnly: isReadOnly, isStatic: isStatic, finalKind: finalKind, parser: parser) {
                        generatedProperties.insert("\(isStatic ? "static" : "instance")-$\(n)")
                        if let initExpr = pw.initializer {
                            lines.append("\(nextIndent)\(pw.attr) public \(finalMod)\(staticMod)var \(n): \(cleanT) = \(initExpr)")
                        } else {
                            lines.append("\(nextIndent)\(pw.attr) public \(finalMod)\(staticMod)var \(n): \(cleanT)")
                        }
                        continue
                    }
                    if !isStatic && self.storedMembers.contains(n) && !isAsyncGetter {
                        var isNonisolatedStored = false
                        if finalKind == "actor", let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                            for conf in self.conformances {
                                let confName = conf.components(separatedBy: ".").last ?? conf
                                if let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol",
                                   pNode.members.values.contains(where: {
                                       if case .property(let pn, _, _, let pStatic) = $0 { return pn == n && !pStatic }
                                       return false
                                   }) {
                                    isNonisolatedStored = true
                                    break
                                }
                            }
                        }
                        let nonisolatedStoredMod = isNonisolatedStored ? "nonisolated " : ""
                        let kw = effectiveReadOnly ? "let" : "var"
                        lines.append("\(nextIndent)\(nonisolatedStoredMod)public \(finalMod)\(overrideMod)\(kw) \(n): \(cleanT)")
                    } else if cleanT.contains("Mutex<") || cleanT.contains("Synchronization.Mutex<") || (!isStatic && (cleanT.contains("Atomic<") || cleanT.contains("Synchronization.Atomic<"))) {
                        lines.append("\(nextIndent)public \(finalMod)\(overrideMod)\(staticMod)let \(n): \(cleanT)")
                    } else {
                        // Actor's own `unownedExecutor` requirement is declared `nonisolated`
                        // in the protocol; an actor's witness for it must match, or the
                        // compiler rejects the Actor conformance as isolation-unsafe.
                        // Similarly, `@MainActor` classes (`hasIsolatedDeinit`) must mark
                        // nonisolated stdlib protocol property witnesses `nonisolated`.
                        let isMainActorOrActor = (finalKind == "actor") || (finalKind == "class" && hasIsolatedDeinit)
                        let isNonisolatedStdlibProp = isMainActorOrActor && (
                            (n == "id" && hasConformance("Identifiable")) ||
                            (n == "description" && hasConformance("CustomStringConvertible")) ||
                            (n == "debugDescription" && hasConformance("CustomDebugStringConvertible")) ||
                            (n == "hashValue" && hasConformance("Hashable"))
                        )
                        let nonisolatedMod = ((finalKind == "actor" && n == "unownedExecutor") || isNonisolatedStdlibProp) ? "nonisolated " : ""
                        lines.append("\(nextIndent)\(nonisolatedMod)public \(finalMod)\(overrideMod)\(staticMod)var \(n): \(cleanT) \(suffix)")
                    }
                }
            case .method(let n, let sig, var isStatic):
                // NSObject already declares isEqual(_:); same reasoning as
                // description/hash/debugDescription above — skip for ObjC-bridged extensions.
                if isObjcBridged && baseClass == "NSObject" && n == "isEqual" { continue }
                var cleanedSig = sig.replacingOccurrences(of: " infix", with: "")
                let cleanN = n.strippingOperatorFixityMarkers().trimmingCharacters(in: .whitespaces)
                let isOperator = !cleanN.isEmpty && cleanN.allSatisfy { "+-*/=<>&|^~%!?.".contains($0) }
                if isOperator {
                    isStatic = true
                }
                cleanedSig = injectDefaultArguments(signature: cleanedSig, methodName: cleanN, isStatic: isStatic, parser: parser)
                
                var lifetimeAttr = ""
                if let arrowRange = cleanedSig.range(of: "->", options: .backwards) {
                    let retPart = String(cleanedSig[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if isLifetimeSpanType(retPart, parser: parser) {
                        lifetimeAttr = "@_lifetime(borrow self) "
                    }
                }
                var funcModifier = ""
                if cleanedSig.contains(" prefix(") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: " prefix(", with: "(")
                    funcModifier = "prefix "
                } else if cleanedSig.contains(" prefix<") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: " prefix<", with: "<")
                    funcModifier = "prefix "
                } else if cleanedSig.contains(" postfix(") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: " postfix(", with: "(")
                    funcModifier = "postfix "
                } else if cleanedSig.contains(" postfix<") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: " postfix<", with: "<")
                    funcModifier = "postfix "
                }

                // Strip the parent's fully qualified prefix from any nested types
                let fullEnclosingPath = self.getEnclosingPath().isEmpty ? self.name : self.getEnclosingPath() + "." + self.name
                cleanedSig = cleanedSig.stripParentPrefix(parentName: fullEnclosingPath)
                
                cleanedSig = cleanedSig.replaceSelfPattern(parentName: self.name, enclosingPath: self.getEnclosingPath(), replaceWith: selfReplaceWith, defaultModule: parser?.defaultModule ?? "")
                cleanedSig = cleanedSig.replaceWordWithoutGeneric(self.name, with: selfReplaceWith, allowPrecededByDot: false)
                
                // Only a method generic param literally named bare "A" can collide with the
                // protocol's own "A" == Self placeholder — see the matching, more detailed
                // comment where this same guard is used in generateOneExtension. Checking for
                // "A1" here was a false positive: replaceWord already word-boundary-skips it.
                let shouldReplaceA = !cleanedSig.hasGenericPlaceholderInBrackets(p: "A")
                if isProtocol {
                    cleanedSig = cleanedSig.replacePlaceholderDotsWithSelf(validAssoc: getAllAssociatedTypes(parser: parser))
                    if shouldReplaceA {
                        cleanedSig = cleanedSig.replaceWord("A", with: "Self")
                    }
                    let hasTransAssoc = isProtocol && getAllAssociatedTypes(parser: parser).contains("Transformer")
                    let hasExecConfig = isProtocol && members.values.contains { if case .associatedType(let a) = $0 { return a.contains("Executor") }; return false }
                    if hasTransAssoc {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Transformer.Input", with: "___SELF_TRANS_INPUT___")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Transformer.Output", with: "___SELF_TRANS_OUTPUT___")
                    }
                    if hasExecConfig { cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Executor.Configuration", with: "___SELF_EXEC_CONFIG___") }
                    if self.name == "_CMObjectiveCBridgeableWithRawValue" {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.RawValue._ObjectiveCType", with: "Self._ObjectiveCType")
                    }
                    cleanedSig = cleanedSig.replaceMultiSegmentSelfPathsWithAny()
                    if hasTransAssoc {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_TRANS_INPUT___", with: "Self.Transformer.Input")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_TRANS_OUTPUT___", with: "Self.Transformer.Output")
                    }
                    if hasExecConfig { cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_EXEC_CONFIG___", with: "Self.Executor.Configuration") }

                    // Remove "A" and "Self" from the method generic parameter list (it represents Self)
                    if let openIdx = cleanedSig.firstIndex(of: "<"),
                       let parenIdx = cleanedSig.firstIndex(of: "("),
                       openIdx < parenIdx {
                        let methodName = String(cleanedSig[..<parenIdx]).trimmingCharacters(in: .whitespaces)
                        if methodName.contains("<") {
                            if let closeIdx = cleanedSig.firstIndex(of: ">"), openIdx < closeIdx {
                                let inside = String(cleanedSig[cleanedSig.index(after: openIdx)..<closeIdx])
                                let parts = inside.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                                let filtered = parts.filter { 
                                    if $0 == "Self" { return false }
                                    if $0 == "A" && shouldReplaceA { return false }
                                    return true
                                }
                                if filtered.isEmpty {
                                    cleanedSig = String(cleanedSig[..<openIdx]) + String(cleanedSig[cleanedSig.index(after: closeIdx)...])
                                } else {
                                    cleanedSig = String(cleanedSig[..<openIdx]) + "<\(filtered.joined(separator: ", "))>" + String(cleanedSig[cleanedSig.index(after: closeIdx)...])
                                }
                            }
                        }
                    }
                }
                // Extract method-level generic params (e.g. <A> in withLock<A>) and add to local scope
                // so cleanScope doesn't erase them to Any.
                var methodGenericInScope = Set<String>()
                if let openAngle = cleanedSig.firstIndex(of: "<") {
                    var depth = 0
                    var closeAngle: String.Index? = nil
                    var i = openAngle
                    while i < cleanedSig.endIndex {
                        if cleanedSig[i] == "<" { depth += 1 }
                        else if cleanedSig[i] == ">" {
                            depth -= 1
                            if depth == 0 { closeAngle = i; break }
                        }
                        i = cleanedSig.index(after: i)
                    }
                    if let ca = closeAngle {
                        let inside = String(cleanedSig[cleanedSig.index(after: openAngle)..<ca])
                        let beforeWhere: String
                        if let whereRange = inside.range(of: " where ") {
                            beforeWhere = String(inside[..<whereRange.lowerBound])
                        } else if let whereRange = inside.range(of: "where ") {
                            beforeWhere = String(inside[..<whereRange.lowerBound])
                        } else {
                            beforeWhere = inside
                        }
                        for param in beforeWhere.components(separatedBy: ",") {
                            var p = param.trimmingCharacters(in: .whitespaces)
                            if p.hasPrefix("each ") {
                                p = String(p.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            }
                            if !p.isEmpty { methodGenericInScope.insert(p) }
                        }
                    }
                }
                let effectiveScope = inScope.union(methodGenericInScope)
                if !isProtocol {
                    cleanedSig = cleanedSig.replaceGenericPlaceholderPathsWithAny(inScope: effectiveScope, extraAllowed: extraAllowedAssocTypes(for: cleanedSig, parser: parser), allowedByParam: allowedAssocTypesByParam(for: cleanedSig, parser: parser))
                }
                cleanedSig = {
                    var res = cleanedSig
                    let placeholders = [
                        "A", "B", "C", "D", "E", "F", "G",
                        "A1", "B1", "C1", "D1", "E1", "F1", "G1",
                        "A2", "B2", "C2", "D2", "E2", "F2", "G2",
                        "A3", "B3", "C3", "D3", "E3", "F3", "G3"
                    ]
                    for p in placeholders {
                        if !effectiveScope.contains(p) {
                            res = res.replaceWord(p, with: "Any")
                        }
                    }
                    return res
                }()
                
                for param in methodGenericInScope {
                    var isPack = false
                    if let openBracket = cleanedSig.firstIndex(of: "<"),
                       let closeBracket = cleanedSig.firstIndex(of: ">"),
                       openBracket < closeBracket {
                        let bracketContent = String(cleanedSig[openBracket...closeBracket])
                        if bracketContent.contains("each \(param)") {
                            isPack = true
                        }
                    }
                    if isPack {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "<\(param)>", with: "<each \(param)>")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "<\(param),", with: "<each \(param),")
                        cleanedSig = cleanedSig.replacingOccurrences(of: ", \(param),", with: ", each \(param),")
                        cleanedSig = cleanedSig.replacingOccurrences(of: ", \(param)>", with: ", each \(param)>")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "repeat \(param)", with: "repeat each \(param)")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "repeat  \(param)", with: "repeat each \(param)")
                        // "repeat each A.Member" parses as "repeat (each A.Member)" — invalid,
                        // since a pack-expansion member access must bind the pack element first:
                        // "repeat (each A).Member". Parenthesize when a member access follows.
                        cleanedSig = cleanedSig.replacingOccurrences(of: "repeat each \(param).", with: "repeat (each \(param)).")
                        if cleanedSig.contains("repeat ") && cleanedSig.contains("<\(param).") {
                            cleanedSig = cleanedSig.replacingOccurrences(of: "<\(param).", with: "<(each \(param)).")
                        }
                        
                        if let whereRange = cleanedSig.range(of: " where ") {
                            let before = String(cleanedSig[..<whereRange.upperBound])
                            let after = String(cleanedSig[whereRange.upperBound...])
                            let constraints = after.splitByCommaRespectingBrackets()
                            var newConstraints = [String]()
                            for c in constraints {
                                let trimmed = c.trimmingCharacters(in: .whitespaces)
                                if trimmed.contains(param) && !trimmed.contains("repeat each \(param)") {
                                    let replaced = trimmed.replaceWord(param, with: "repeat each \(param)")
                                    newConstraints.append(replaced)
                                } else {
                                    newConstraints.append(c)
                                }
                            }
                            cleanedSig = before + newConstraints.joined(separator: ", ")
                        }
                    }
                }

                if cleanN == "==" && (sig.range(of: "\\.Type\\b", options: .regularExpression) != nil || sig.contains(".`Type`")) {
                    continue
                }

                let genericPlaceholders = ["A", "B", "C", "D"]
                var paramsToRemoveFromBrackets = [String]()
                for p in genericPlaceholders {
                    let variations = [p, "\(p)1", "\(p)2", "\(p)11", "\(p)21", "\(p)31"]
                    for v in variations {
                        if cleanedSig.hasGenericPlaceholderInBrackets(p: v) {
                            if inScope.contains(v) {
                                paramsToRemoveFromBrackets.append(v)
                            } else {
                                cleanedSig = cleanedSig.replacingOccurrences(of: "<\(v)>", with: "<Generic\(p)>")
                                cleanedSig = cleanedSig.replacingOccurrences(of: "<\(v),", with: "<Generic\(p),")
                                cleanedSig = cleanedSig.replacingOccurrences(of: ", \(v)>", with: ", Generic\(p)>")
                                cleanedSig = cleanedSig.replacingOccurrences(of: ", \(v),", with: ", Generic\(p),")
                                cleanedSig = cleanedSig.replaceWord(v, with: "Generic\(p)")
                            }
                        }
                    }
                }
                
                for p in paramsToRemoveFromBrackets {
                    if let openBracket = cleanedSig.firstIndex(of: "<"),
                       let closeBracket = cleanedSig.firstIndex(of: ">"),
                       openBracket < closeBracket {
                        let prefix = cleanedSig[..<openBracket]
                        var list = String(cleanedSig[cleanedSig.index(after: openBracket)..<closeBracket])
                        let suffix = cleanedSig[closeBracket...]
                        
                        list = list.replaceWord(p, with: "")
                        list = list.replacingOccurrences(of: ",,", with: ",")
                        list = list.trimmingCharacters(in: CharacterSet(charactersIn: ", "))
                        
                        if list.isEmpty {
                            cleanedSig = String(prefix) + String(suffix.dropFirst())
                        } else {
                            cleanedSig = String(prefix) + "<\(list)>" + String(suffix.dropFirst())
                        }
                    }
                }
                cleanedSig = cleanedSig.replacingOccurrences(of: "<>", with: "")
                if self.nestedTypes["Result"] != nil && cleanedSig.contains("Result<") {
                    cleanedSig = cleanedSig.replaceWord("Result", with: "Swift.Result", allowPrecededByDot: false)
                }
                
                // Fix nested iterator specialization
                cleanedSig = cleanedSig.replacingOccurrences(of: "Iterator<GenericA>", with: "Iterator")
                cleanedSig = cleanedSig.replacingOccurrences(of: "Iterator<Any>", with: "Iterator")

                // A depth-suffixed placeholder (e.g. "A1") surviving into cleanedSig without ever
                // going through Parser.swift's own generic-param-list branch (which only runs
                // when the ABI's method path had an explicit "<...>" segment — a bare return-type
                // reference like "next() -> A1?" never does) still needs the same translation:
                // if its mangled depth is below THIS type's own context depth, it actually names
                // an ancestor context's own param and must be rewritten to that context's real
                // render-time letter, not treated as a new method-own generic.
                if let parser = parser {
                    let ownTypeName = self.getEnclosingPath().isEmpty ? self.name : self.getEnclosingPath() + "." + self.name
                    let ownContextDepth = parser.genericContextDepth(typeName: ownTypeName)
                    let contextOffsets = parser.contextPlaceholderOffsets(typeName: ownTypeName)
                    let placeholderLetters = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
                    for baseLetter in placeholderLetters {
                        for depthSuffix in 1...3 {
                            let p = "\(baseLetter)\(depthSuffix)"
                            guard depthSuffix < ownContextDepth, depthSuffix < contextOffsets.count,
                                  let baseIdx = placeholderLetters.firstIndex(of: baseLetter) else { continue }
                            let realLetterIdx = contextOffsets[depthSuffix] + baseIdx
                            guard realLetterIdx < placeholderLetters.count else { continue }
                            let realLetter = placeholderLetters[realLetterIdx]
                            if realLetter != p && cleanedSig.containsWord(p) {
                                cleanedSig = cleanedSig.replaceWord(p, with: realLetter)
                            }
                        }
                    }
                }

                var methodGenericParams = [String]()
                let potentialParams = ["GenericA", "GenericB", "GenericC", "GenericD"] +
                    TypeNode.placeholderAlphabet.map { "\($0)1" } +
                    TypeNode.placeholderAlphabet.map { "\($0)2" }
                for p in potentialParams {
                    if cleanedSig.containsWord(p) {
                        methodGenericParams.append(p)
                    }
                }
                if !methodGenericParams.isEmpty {
                    if let parenIdx = cleanedSig.firstIndex(of: "(") {
                        let methodName = String(cleanedSig[..<parenIdx]).trimmingCharacters(in: .whitespaces)
                        let methodArgs = String(cleanedSig[parenIdx...])
                        if methodName.contains("<") {
                            if let closeAngleIdx = methodName.firstIndex(of: ">") {
                                let baseName = String(methodName[..<closeAngleIdx])
                                var newParams = [String]()
                                for mp in methodGenericParams {
                                    if !baseName.contains(mp) {
                                        newParams.append(mp)
                                    }
                                }
                                if !newParams.isEmpty {
                                    cleanedSig = baseName + ", " + newParams.joined(separator: ", ") + ">" + methodArgs
                                }
                            }
                        } else {
                            cleanedSig = methodName + "<\(methodGenericParams.joined(separator: ", "))>" + methodArgs
                        }
                    }
                }
                
                // Prune GenericX params from the method's <...> bracket that are no longer
                // referenced in the function body (args + return type). This happens when e.g.
                // isCompatible<A>(with: A.Type) → GenericA gets renamed but A.Type → Any,
                // leaving GenericA unused → compiler error "generic parameter not used in signature".
                cleanedSig = cleanedSig.removingUnusedMethodGenericParams()

                if self.nestedTypes["Error"] != nil && cleanedSig.contains(" where ") && cleanedSig.contains(": Error") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: #": Error(?![A-Za-z0-9_])"#, with: ": Swift.Error", options: .regularExpression)
                }
                if isProtocol, let whereRange = cleanedSig.range(of: " where ") {
                    let before = String(cleanedSig[..<whereRange.upperBound])
                    let after = String(cleanedSig[whereRange.upperBound...])
                    if after.contains(": Self") {
                        let fixedAfter = after.replacingOccurrences(of: #":\s*Self(?![A-Za-z0-9_.])"#, with: ": \(self.name)", options: .regularExpression)
                        cleanedSig = before + fixedAfter
                    }
                }
                cleanedSig = fixPackRefs(qualifyShadowedEnclosingTypes(cleanedSig, parser: parser), parser: parser)
                cleanedSig = TypeNode.disambiguateDuplicateParameterNames(in: cleanedSig)
                var normalizedSig = cleanedSig
                if let parser = parser, !parser.defaultModule.isEmpty {
                    normalizedSig = normalizedSig.replacingOccurrences(of: "\(parser.defaultModule).", with: "")
                }
                normalizedSig = normalizedSig.replacingOccurrences(of: " ", with: "")
                let methodKey = "\(isStatic ? "static" : "instance")-\(normalizedSig)"
                if generatedMethods.contains(methodKey) {
                    continue
                }
                generatedMethods.insert(methodKey)

                if cleanN == "==" && cleanedSig.contains("(") {
                    if isProtocol { continue }
                    
                    let parts = cleanedSig.components(separatedBy: "(")
                    let argsPart = parts.dropFirst().joined(separator: "(")
                    let sigParts = argsPart.components(separatedBy: " -> ")
                    let returnType = sigParts.count > 1 ? sigParts.last!.replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces) : "Bool"
                    let allArgs = sigParts[0].trimmingCharacters(in: .whitespaces)
                    
                    let argTypes = allArgs.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    if argTypes.count == 2 {
                        var left = argTypes[0].replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)
                        var right = argTypes[1].replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)
                        
                        if left.contains(":") { left = String(left.components(separatedBy: ":").last!) }
                        if right.contains(":") { right = String(right.components(separatedBy: ":").last!) }
                        
                        left = left.stripModuleBeforeSubscriptOrGeneric()
                        right = right.stripModuleBeforeSubscriptOrGeneric()
                        
                        if left == "Type" { left = "`Type`" }
                        if right == "Type" { right = "`Type`" }
                        if left.hasSuffix(".Type") && !left.contains("`Type`") { left = left.replacingOccurrences(of: ".Type", with: ".`Type`") }
                        if right.hasSuffix(".Type") && !right.contains("`Type`") { right = right.replacingOccurrences(of: ".Type", with: ".`Type`") }

                        let paramPrefix = self.hasConformance("~Copyable") ? "borrowing " : ""
                        let leftType = paramPrefix + ((left == right && self.kind != "class") ? "Self" : left)
                        let rightType = paramPrefix + ((left == right && self.kind != "class") ? "Self" : right)
                        let eqNonisolatedMod = ((finalKind == "actor" || (finalKind == "class" && hasIsolatedDeinit)) && (hasConformance("Equatable") || hasConformance("Hashable"))) ? "nonisolated " : ""
                        let renderedEqKey = "eq-\(leftType)-\(rightType)-\(returnType)"
                        if generatedMethods.contains(renderedEqKey) { continue }
                        generatedMethods.insert(renderedEqKey)
                        lines.append("\(nextIndent)\(eqNonisolatedMod)public static func == (lhs: \(leftType), rhs: \(rightType)) -> \(returnType) { \(returnType == "Bool" ? "true" : "fatalError()") }")
                        continue
                    }
                }
                
                if self.nestedTypes["Error"] != nil && cleanedSig.contains(" where ") && cleanedSig.contains(": Error") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: #": Error(?![A-Za-z0-9_])"#, with: ": Swift.Error", options: .regularExpression)
                }
                cleanedSig = fixPackRefs(qualifyShadowedEnclosingTypes(cleanedSig, parser: parser), parser: parser)
                cleanedSig = TypeNode.disambiguateDuplicateParameterNames(in: cleanedSig)
                if finalKind == "struct" && hasConformance("_ObjectiveCBridgeable") &&
                   ["_bridgeToObjectiveC", "_forceBridgeFromObjectiveC", "_conditionallyBridgeFromObjectiveC", "_unconditionallyBridgeFromObjectiveC"].contains(cleanN) {
                    let selfModPrefix = (parser?.defaultModule.isEmpty == false) ? "\(parser!.defaultModule)." : ""
                    let isSelfBridged: Bool = gatherMemberContainers(includingConstrained: false).contains { container in
                        container.values.contains { m in
                            if case .method(let mn, let ms, _) = m, mn == "_bridgeToObjectiveC",
                               let ar = ms.range(of: "->", options: .backwards) {
                                let rt = String(ms[ar.upperBound...]).trimmingCharacters(in: .whitespaces)
                                return rt == self.name || (!selfModPrefix.isEmpty && rt == "\(selfModPrefix)\(self.name)")
                            }
                            return false
                        }
                    }
                    if isSelfBridged {
                        if cleanN == "_bridgeToObjectiveC", let ar = cleanedSig.range(of: "->", options: .backwards) {
                            cleanedSig = String(cleanedSig[..<ar.upperBound]) + " AnyObject"
                        } else if let openP = cleanedSig.firstIndex(of: "(") {
                            let afterP = cleanedSig.index(after: openP)
                            if let commaOrClose = cleanedSig[afterP...].firstIndex(where: { $0 == "," || $0 == ")" }) {
                                let firstParam = String(cleanedSig[afterP..<commaOrClose])
                                let escapedSelf = NSRegularExpression.escapedPattern(for: self.name)
                                let updatedParam = firstParam.replacingOccurrences(
                                    of: "(?<![A-Za-z0-9_.])(?:\(NSRegularExpression.escapedPattern(for: selfModPrefix)))?\(escapedSelf)(\\??)(?![A-Za-z0-9_])",
                                    with: "AnyObject$1",
                                    options: .regularExpression
                                )
                                cleanedSig.replaceSubrange(afterP..<commaOrClose, with: updatedParam)
                            }
                        }
                    }
                }
                let staticMod: String
                if isStatic {
                    let isClassFunc = finalKind == "class" && !isFinalClass && !isOperator && self.classDynamicMembers.contains(sig)
                    staticMod = isClassFunc ? "class " : "static "
                } else {
                    staticMod = ""
                }
                let finalMod = (!isStatic && self.kind == "class" && self.finalMembers.contains(sig)) ? "final " : ""
                if isProtocol {
                    let prunedSig = pruneInvalidSelfConstraints(from: cleanedSig, parser: parser)
                    lines.append("\(nextIndent)\(lifetimeAttr)\(staticMod)\(funcModifier)func \(prunedSig)")
                } else {
                    var returnType = "Void"
                    if let parenIdx = cleanedSig.firstIndex(of: ")") {
                        let afterParen = cleanedSig[parenIdx...]
                        if let arrowIdx = afterParen.range(of: "->") {
                            returnType = String(afterParen[arrowIdx.upperBound...]).trimmingCharacters(in: .whitespaces)
                        }
                    }
                    var finalBodyOverride: String? = nil
                    if returnType == "some Sendable", let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                        for conf in conformances {
                            let confName = conf.components(separatedBy: ".").last ?? conf
                            if let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol" {
                                for pm in pNode.members.values {
                                    if case .method(let mn, let ms, _) = pm, mn.split(separator: "<").first == Substring(cleanN),
                                       let arrow = ms.range(of: "->", options: .backwards) {
                                        let reqRet = String(ms[arrow.upperBound...])
                                        let viewAssocs = pNode.members.values.compactMap { m -> String? in
                                            if case .associatedType(let decl) = m,
                                               (decl.contains(": SwiftUI.View") || decl.contains(": View")) {
                                                return decl.replacingOccurrences(of: "associatedtype ", with: "")
                                                    .components(separatedBy: ":").first?
                                                    .trimmingCharacters(in: .whitespaces)
                                            }
                                            return nil
                                        }
                                        if viewAssocs.contains(where: { reqRet.contains("Self.\($0)") || reqRet.contains("A.\($0)") }),
                                           let lastArrow = cleanedSig.range(of: "->", options: .backwards) {
                                            cleanedSig = String(cleanedSig[..<lastArrow.upperBound]) + " some SwiftUI.View"
                                            returnType = "some SwiftUI.View"
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if hasConformance("Tool") && cleanN == "call" && returnType == "some Sendable",
                       let lastArrow = cleanedSig.range(of: "->", options: .backwards) {
                        cleanedSig = String(cleanedSig[..<lastArrow.upperBound]) + " some FoundationModels.PromptRepresentable"
                        finalBodyOverride = "{ return \"\" }"
                    }
                    let defaultVal = TypeNode.defaultReturnValue(for: returnType)
                    let body = defaultVal.isEmpty ? "{}" : "{ return \(defaultVal) }"
                    let finalBody = finalBodyOverride ?? (defaultVal == "fatalError()" ? "{ fatalError() }" : body)
                    // AsyncIteratorProtocol.makeAsyncIterator() is a nonisolated protocol
                    // requirement; an actor satisfying it by returning Self needs the
                    // implementation marked `nonisolated` explicitly, or the compiler treats the
                    // whole AsyncSequence/AsyncIteratorProtocol conformance as isolation-crossing
                    // ([#ConformanceIsolation]) -- worse, marking the CONFORMANCE @preconcurrency
                    // instead (rather than the method nonisolated) hits a SILGen ownership-
                    // verifier crash in this toolchain when the return type is the actor itself.
                    let isMainActorHash = ((finalKind == "actor" || (finalKind == "class" && hasIsolatedDeinit)) && cleanN == "hash" && hasConformance("Hashable"))
                    let isMainActorIsolatedUI = hasConformance("View") || hasConformance("SwiftUI.View") || hasConformance("ViewModifier") || hasConformance("SwiftUI.ViewModifier") || hasConformance("AppExtensionScene") || hasConformance("WidgetConfiguration") || hasConformance("SwiftUI.WidgetConfiguration") || hasConformance("ControlWidgetConfiguration") || hasConformance("SwiftUI.ControlWidgetConfiguration") || hasConformance("ControlWidgetTemplate") || hasConformance("SwiftUI.ControlWidgetTemplate")
                    let isMainActorCodableEncode = !isStatic && cleanN == "encode" && cleanedSig.contains("to:") && isMainActorIsolatedUI && (hasConformance("Encodable") || hasConformance("Codable"))
                    var isNonisolatedLocalProtocolAsyncWitness = false
                    if isMainActorIsolatedUI && !isStatic && cleanedSig.contains("async"),
                       let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                        let mainActorUIProtocols: Set<String> = [
                            "View", "SwiftUI.View", "ViewModifier", "SwiftUI.ViewModifier",
                            "AppExtensionScene", "WidgetConfiguration", "SwiftUI.WidgetConfiguration",
                            "ControlWidgetConfiguration", "SwiftUI.ControlWidgetConfiguration",
                            "ControlWidgetTemplate", "SwiftUI.ControlWidgetTemplate"
                        ]
                        for conf in conformances {
                            let confName = conf.components(separatedBy: ".").last ?? conf
                            if let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol",
                               !pNode.conformances.contains(where: { mainActorUIProtocols.contains($0) }) {
                                if pNode.members.values.contains(where: {
                                    if case .method(let mn, _, _) = $0 {
                                        return (mn.split(separator: "<").first.map(String.init) ?? mn) == cleanN
                                    }
                                    return false
                                }) {
                                    isNonisolatedLocalProtocolAsyncWitness = true
                                    break
                                }
                            }
                        }
                    }
                    let nonisolatedMod = ((finalKind == "actor" && cleanN == "makeAsyncIterator") || isMainActorHash || isMainActorCodableEncode || isNonisolatedLocalProtocolAsyncWitness) ? "nonisolated " : ""
                    lines.append("\(nextIndent)\(nonisolatedMod)\(lifetimeAttr)public \(finalMod)\(overrideMod)\(staticMod)\(funcModifier)func \(cleanedSig) \(finalBody)")
                }
            case .associatedType(let code):
                lines.append("\(nextIndent)\(code)")
            case .other(let desc):
                lines.append("\(nextIndent)// \(desc)")
            }
        }
    }

    func generateCode(indent: String = "", nameOverride: String? = nil, parser: Parser? = nil) -> String {
        guard let header = computeGenerateCodeHeader(nameOverride: nameOverride, parser: parser) else { return "" }
        let n = header.n
        let actualKind = header.actualKind
        let finalKind = header.finalKind
        let isProtocol = header.isProtocol
        let isEnum = header.isEnum
        let inScope = header.inScope
        let selfReplaceWith = header.selfReplaceWith
        let hasCases = header.hasCases
        let hasPayloadCase = header.hasPayloadCase
        let inheritance = header.inheritance
        let typeName = header.typeName
        let displayTypeName = header.displayTypeName
        var lines = [String]()

        // ObjC-bridged types are extended via a Swift extension (not declared as a new class).
        // The extension block is wrapped in sentinel comments so orchestrate.py can strip it
        // from the module-interface compilation phase (which can't use -import-objc-header).
        var isFinalClass = false
        if isObjcBridged && finalKind == "class" {
            lines.append("\(indent)// --- ObjC Extension (bridge-header required) ---")
            lines.append("\(indent)extension \(displayTypeName) {")
        } else {
            // NSObject subclasses need `open` so that library-evolution mode generates dispatch
            // thunks (Tj) for overridable/required methods like init?(coder:).
            let isNSObjectSubclass = baseClass == "NSObject" || baseClass == "NSView"
            var classVisibility = (finalKind == "class" && isNSObjectSubclass) ? "open" : "public"
            if finalKind == "class" && classVisibility == "public" && name != "NSObject" {
                var hasSubclass = false
                var isNonFinalInTBD = false
                if let parser = parser {
                    let defaultModule = parser.defaultModule
                    var pathComponents = [String]()
                    if !defaultModule.isEmpty { pathComponents.append(defaultModule) }
                    let enc = getEnclosingPath()
                    if !enc.isEmpty { pathComponents.append(enc) }
                    pathComponents.append(name)
                    let fullClassName = pathComponents.joined(separator: ".")
                    
                    if parser.nonFinalClasses.contains(fullClassName) {
                        isNonFinalInTBD = true
                    }
                    
                    for mod in parser.modules.values {
                        if hasKnownSubclass(named: name, in: mod) {
                            hasSubclass = true
                        }
                    }
                }
                if !hasSubclass && !isNonFinalInTBD {
                    classVisibility = "final " + classVisibility
                    isFinalClass = true
                }
            }
            let hasSynthesizedInstanceWrapper = (finalKind == "class") && members.values.contains { member in
                guard case .property(let mn, let mt, let mRO, false) = member, !mn.hasPrefix("$") else { return false }
                return synthesizedPropertyWrapper(for: mn, propType: mt.trimmingCharacters(in: .whitespaces), isReadOnly: mRO, isStatic: false, finalKind: finalKind, parser: parser) != nil
            }
            let isLocalPropertyWrapper = (finalKind == "struct" || finalKind == "class") && Self.localPropertyWrapperNames(in: parser).contains(self.name)
            let propertyWrapperAttr = isLocalPropertyWrapper ? "@propertyWrapper " : ""
            let fixedLayoutAttr = (finalKind == "class" && !hasSynthesizedInstanceWrapper) ? "@_fixed_layout " : ""
            let encPath = getEnclosingPath()
            let nestedNSCodingObjcName = (finalKind == "class" && objcExplicitName == nil && !isGeneric && getParentGenericCount(parser: parser) == 0 && !encPath.isEmpty && baseClass == "NSObject" && (hasConformance("NSCoding") || hasConformance("NSSecureCoding")))
                ? "\(encPath.replacingOccurrences(of: ".", with: "_"))_\(typeName)"
                : nil
            let effectiveObjcName = objcExplicitName ?? nestedNSCodingObjcName
            let objcNameAttr = (finalKind == "class" && !isGeneric && effectiveObjcName != nil && !effectiveObjcName!.contains("<")) ? "@objc(\(effectiveObjcName!)) " : ""
            let mainActorAttr = (finalKind == "class" && hasIsolatedDeinit) ? "@MainActor " : ""
            lines.append("\(indent)\(propertyWrapperAttr)\(mainActorAttr)\(objcNameAttr)\(fixedLayoutAttr)\(classVisibility) \(finalKind) \(displayTypeName)\(inheritance) {")
        }
        
        let nextIndent = indent + "    "
        
        let existingAssocCount = members.values.filter { if case .associatedType = $0 { return true }; return false }.count
        if isProtocol && isGeneric && existingAssocCount == 0 {
            let count = getGenericCount(parser: parser)
            let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
            for i in 0..<count {
                let paramName = i < placeholders.count ? placeholders[i] : "A\(i)"
                lines.append("\(nextIndent)associatedtype \(paramName)")
            }
        }
        
        if let origModule = movedFromModule, let origMembers = originallyDefinedInExtensions[origModule] {
            for (k, v) in origMembers {
                if members[k] == nil {
                    members[k] = v
                }
            }
        }
        
        renderMembers(n: n, finalKind: finalKind, isProtocol: isProtocol, isEnum: isEnum, inScope: inScope, selfReplaceWith: selfReplaceWith, hasCases: hasCases, hasPayloadCase: hasPayloadCase, isFinalClass: isFinalClass, nextIndent: nextIndent, parser: parser, into: &lines)

        // Render nested types after members (enum cases must come before nested types in enums)
        if !isProtocol {
            let canEmitConstrainedNested = getGenericCount(parser: parser) > 0
            let sortedNested = nestedTypes.values.sorted(by: { $0.name < $1.name })
            for nested in sortedNested {
                if canEmitConstrainedNested && nested.enclosingExtensionConstraint != nil {
                    continue
                }
                lines.append(nested.generateCode(indent: nextIndent, parser: parser))
            }
        }

        // Associated type fallbacks for common run() patterns
        if typeName == "Untyped" || typeName == "UntypedStreamable" {
             lines.append("\(nextIndent)public typealias Content = Any")
             lines.append("\(nextIndent)public typealias ChatStringParameters = Any")
             lines.append("\(nextIndent)public typealias ChatStringStreamParameters = Any")
             lines.append("\(nextIndent)public typealias CompletionStringParameters = Any")
             lines.append("\(nextIndent)public typealias CompletionStringStreamParameters = Any")
        }

        // Add explicit conformance stubs for non-protocol types IF not already provided
        if !isProtocol {
            synthesizeMissingProtocolRequirements(n: n, actualKind: actualKind, isEnum: isEnum, typeName: typeName, nextIndent: nextIndent, parser: parser, into: &lines)
        }

        // Synthesize minimal stubs for private-discriminator nested types (e.g. `GroupSessionTable.(Storage in _HEX)`)
        // after protocol requirements so any synthesized `typealias` is already visible.
        if !isProtocol, let parser = parser, self.parent?.name == parser.defaultModule {
            let skipNested: Set<String> = ["Any", "Self", "Type", "Protocol", "Never", "Void", "Index", "Element", "ID", "RawValue", "Body", "FormatInput", "FormatOutput", "Iterator", "AsyncIterator", "SubSequence", "Indices", "Failure", "Output", "Input"]
            let escapedSelf = NSRegularExpression.escapedPattern(for: self.name)
            if let nestedRefReg = try? NSRegularExpression(pattern: #"\b"# + escapedSelf + #"\.\(([A-Z][A-Za-z0-9_]+)\s+in\s+_[0-9A-Fa-f]+\)"#, options: []) {
                let joined = lines.joined(separator: "\n")
                let nsJoined = joined as NSString
                var missingNested = Set<String>()
                for m in nestedRefReg.matches(in: joined, options: [], range: NSRange(location: 0, length: nsJoined.length)) {
                    let sub = nsJoined.substring(with: m.range(at: 1))
                    if !skipNested.contains(sub),
                       self.nestedTypes[sub] == nil,
                       self.members[sub] == nil,
                       !joined.contains("typealias \(sub) "),
                       !self.extensionMembers.keys.contains(sub) {
                        missingNested.insert(sub)
                    }
                }
                for sub in missingNested.sorted() {
                    lines.append("\(nextIndent)public struct \(sub): Codable, Hashable, @unchecked Sendable {}")
                }
            }
        }
        
        for sym in self.silgenSymbols.sorted() {
            var cleanSym = sym
            if cleanSym.hasPrefix("_") {
                cleanSym = String(cleanSym.dropFirst())
            }
            let funcName = "_stub_" + cleanSym.replacingOccurrences(of: "$", with: "_").replacingOccurrences(of: "@", with: "_")
            lines.append("\(nextIndent)@_silgen_name(\"\(cleanSym)\")")
            lines.append("\(nextIndent)public static func \(funcName)() { fatalError() }")
        }
        
        if hasDeinit && !isObjcBridged && (actualKind == "class" || (hasIsolatedDeinit && finalKind == "actor") || (actualKind == "struct" && hasConformance("~Copyable"))) {
            if hasIsolatedDeinit && (finalKind == "class" || finalKind == "actor") {
                lines.append("\(nextIndent)isolated deinit {}")
            } else {
                lines.append("\(nextIndent)deinit {}")
            }
        }
        if isObjcBridged && actualKind == "class" && lines.count == 2 {
            return ""
        }
        lines.append("\(indent)}")
        if isObjcBridged && actualKind == "class" {
            lines.append("\(indent)// --- End ObjC Extension ---")
        }
        
        return lines.joined(separator: "\n")
    }

    private func fixPackRefs(_ s: String, parser: Parser?, inWhere: Bool = false) -> String {
        guard kind != "protocol" else { return s }
        let packParams = packGenericParamNames(parentCount: getParentGenericCount(parser: parser), ownCount: getOwnGenericCount(parser: parser))
        guard !packParams.isEmpty else { return s }
        var out = s
        for p in packParams {
            let escapedP = NSRegularExpression.escapedPattern(for: p)
            let escapedSelf = NSRegularExpression.escapedPattern(for: self.name)
            let packPat = #"\b"# + escapedSelf + #"<([^<>]*)\bPack\s*\{\s*repeat\s+(?:each\s+)?"# + escapedP + #"\s*\}"#
            if let reg = try? NSRegularExpression(pattern: packPat, options: []) {
                let nsOut = out as NSString
                out = reg.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: nsOut.length), withTemplate: "\(self.name)<$1repeat each \(p)")
            }
            let pat = #"\brepeat\s+"# + escapedP + #"(?![A-Za-z0-9_])"#
            if let reg = try? NSRegularExpression(pattern: pat, options: []) {
                let nsOut = out as NSString
                out = reg.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: nsOut.length), withTemplate: "repeat each \(p)")
            }
            out = out.replacingOccurrences(of: "\(self.name)<\(p)>", with: "\(self.name)<repeat each \(p)>")
            if inWhere && out.contains(" where ") {
                out = out.replacingOccurrences(of: "where \(p):", with: "where repeat each \(p):")
                out = out.replacingOccurrences(of: ", \(p):", with: ", repeat each \(p):")
            }
        }
        return out
    }

    private func isPackParamName(_ p: String) -> Bool {
        let pat = #"\brepeat\s+(?:each\s+)?"# + NSRegularExpression.escapedPattern(for: p) + #"(?![A-Za-z0-9_])"#
        guard let reg = try? NSRegularExpression(pattern: pat, options: []) else { return false }
        let matchesPack: (String) -> Bool = { text in
            let nsText = text as NSString
            return reg.firstMatch(in: text, options: [], range: NSRange(location: 0, length: nsText.length)) != nil
        }
        return gatherMemberContainers(includingConstrained: false).contains { container in
            container.values.contains { m in
                switch m {
                case .initializer(let sig): return matchesPack(sig)
                case .method(_, let sig, _): return matchesPack(sig)
                case .property(_, let ty, _, _): return matchesPack(ty)
                default: return false
                }
            }
        }
    }

    private func packGenericParamNames(parentCount: Int, ownCount: Int) -> Set<String> {
        var out = Set<String>()
        for i in 0..<ownCount {
            let p = Self.genericPlaceholder(at: parentCount + i)
            if isPackParamName(p) { out.insert(p) }
        }
        return out
    }

    private func hasOperatorMethod(named op: String, includingConstrained: Bool = true) -> Bool {
        gatherMemberContainers(includingConstrained: includingConstrained).contains { container in
            container.values.contains {
                if case .method(let n, _, _) = $0 {
                    let cleanN = n.replacingOccurrences(of: " infix", with: "").trimmingCharacters(in: .whitespaces)
                    return cleanN == op
                }
                return false
            }
        }
    }

    func hasEqualityOperator() -> Bool { hasOperatorMethod(named: "==") }

    func hasLessThanOperator() -> Bool { hasOperatorMethod(named: "<") }

    func hasDescriptionProperty() -> Bool {
        gatherMemberContainers(includingConstrained: true).contains { $0["description"] != nil }
    }

    // Renders one `extension TypeName[<constraint>] { ... }` block for `membersList` --
    // called once for the type's own extensionMembers, once per distinct constrainedExtensions
    // constraint, and once per originallyDefinedInExtensions module. `retroactiveConformanceEmitted`
    // is threaded across all of a type's calls (by the shared caller in generateExtensions) so a
    // retroactive conformance -- a property of the TYPE, not of any one extension block -- is
    // only ever emitted on the first block, never redeclared on a later one.
    private func generateOneExtension(membersList: [MemberKind], constraint: String?, inScope: Set<String>, isProtocol: Bool, path: String, currentPath: String, defaultModule: String, parser: Parser?, retroactiveConformanceEmitted: inout Bool) -> String {
            var extLines = [String]()

        // Collect generic parameters from constraint and all associated types
        var extInScope = inScope
        if isProtocol {
            for member in members.values {
                if case .associatedType(let code) = member {
                    let parts = code.components(separatedBy: " ")
                    if parts.count >= 2 {
                        extInScope.insert(parts[1].replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces))
                    }
                }
            }
        }
        if let constraint = constraint {
                let pattern = "\\b[A-G]\\b"
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    let matches = regex.matches(in: constraint, range: NSRange(constraint.startIndex..., in: constraint))
                    for match in matches {
                        if let range = Range(match.range, in: constraint) {
                            extInScope.insert(String(constraint[range]))
                        }
                    }
                }
                if ConfigManager.verbose { fputs("Extension constraint: \(constraint), extInScope: \(extInScope)\n", stderr) }
            }
            
            let extCleanScope = { (s: String) -> String in
                var res = s
                let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
                for p in placeholders {
                    // Do not replace if it's an associated type name
                    if !extInScope.contains(p) {
                        res = res.replaceWord(p, with: "Any")
                    }
                }
                return res
            }

            // `isGeneric` reflects whether THIS type declares its own generic parameters, but a
            // constrained extension can legitimately exist on a type with none of its own —
            // e.g. Combine.Record.Recording introduces no new generic params (it just inherits
            // A/B from its parent Record<A, B>), yet still has a real conditional-conformance
            // extension ("extension Record.Recording where A: Decodable, ..."). `isGeneric` is
            // also never set for stdlib collection types (Array/Dictionary/Set) — see
            // Parser.precompute — even though "extension Dictionary where Key == X, ..." is a
            // legitimate constrained extension on them too. In both cases the presence of a
            // real, already-derived `constraint` is itself sufficient proof the extension needs
            // it; only synthesize the empty-suffix fallback when there's no constraint to lose.
            var hasGenericAncestor = false
            var ancCheck = self.parent
            while let a = ancCheck {
                if a.isGeneric { hasGenericAncestor = true; break }
                ancCheck = a.parent
            }
            let stdlibGenericNames: Set<String> = [
                "Array", "ArraySlice", "ContiguousArray", "Dictionary", "Set", "Optional", "Result",
                "Range", "ClosedRange", "PartialRangeFrom", "PartialRangeThrough", "PartialRangeUpTo",
                "Span", "MutableSpan", "UnsafePointer", "UnsafeMutablePointer",
                "UnsafeBufferPointer", "UnsafeMutableBufferPointer", "Task",
                "CollectionOfOne", "EmptyCollection", "Repeated", "RangeSet", "Slice",
                "SIMD2", "SIMD3", "SIMD4", "SIMD8", "SIMD16", "SIMD32", "SIMD64"
            ]
            let isStdlibGeneric = stdlibGenericNames.contains(name) ||
                (path != defaultModule && path != "Swift" && (parser?.externalTypeGenericInfo(module: path, typeName: name).map { !$0.params.isEmpty } ?? false))
            var constraintSuffix = constraint != nil ? " " + constraint! : ""
            let isLocalType = (parser?.getTopLevelModule(for: self) == defaultModule) || effectiveMovedFromModule() != nil
            if isLocalType && kind != "protocol" && !isGeneric && !hasGenericAncestor && !isStdlibGeneric && !constraintSuffix.contains("Self") {
                constraintSuffix = ""
            }
            // Stdlib collection types don't use "A"/"B" placeholders in their real generic
            // parameter lists (Array<Element>, Dictionary<Key, Value>, Range<Bound>, ...) — this
            // rename must apply not just to the extension's own where-clause (constraintSuffix)
            // but to every member's signature/type text too, since a member can freely reference
            // the bare placeholder (e.g. "init(_ arg1: MLDataColumn<A>)" on an Array extension,
            // where A means Element).
            let stdlibPlaceholderRename: (String) -> String
            var renamedExtParams: [String] = []
            if (name == "Array" || name == "ArraySlice" || name == "ContiguousArray" || name == "Span" || name == "UnsafeBufferPointer" || name == "UnsafeMutableBufferPointer") && path == "Swift" {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Element") }
                renamedExtParams = ["A"]
            } else if (name == "UnsafePointer" || name == "UnsafeMutablePointer") && path == "Swift" {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Pointee") }
                renamedExtParams = ["A"]
            } else if name == "Task" && (path == "_Concurrency" || path == "Swift" || path.isEmpty) {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Success").replaceWord("B", with: "Failure") }
                renamedExtParams = ["A", "B"]
            } else if name == "Dictionary" && path == "Swift" {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Key").replaceWord("B", with: "Value") }
                renamedExtParams = ["A", "B"]
            } else if name == "Set" && path == "Swift" {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Element") }
                renamedExtParams = ["A"]
            } else if (name == "Range" || name == "PartialRangeUpTo" || name == "PartialRangeFrom" || name == "PartialRangeThrough" || name == "ClosedRange") && path == "Swift" {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Bound") }
                renamedExtParams = ["A"]
            } else if name == "Optional" && path == "Swift" {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Wrapped") }
                renamedExtParams = ["A"]
            } else if name == "Result" && path == "Swift" {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Success").replaceWord("B", with: "Failure") }
                renamedExtParams = ["A", "B"]
            } else if (name == "CollectionOfOne" || name == "EmptyCollection" || name == "Repeated") && (path == "Swift" || path.isEmpty) {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Element") }
                renamedExtParams = ["A"]
            } else if name == "RangeSet" && (path == "Swift" || path.isEmpty) {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Bound") }
                renamedExtParams = ["A"]
            } else if name == "Slice" && (path == "Swift" || path.isEmpty) {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Base") }
                renamedExtParams = ["A"]
            } else if ["SIMD2", "SIMD3", "SIMD4", "SIMD8", "SIMD16", "SIMD32", "SIMD64"].contains(name) && (path == "Swift" || path == "simd" || path.isEmpty) {
                stdlibPlaceholderRename = { $0.replaceWord("A", with: "Scalar") }
                renamedExtParams = ["A"]
            } else if path != defaultModule && path != "Swift",
                      let extInfo = parser?.externalTypeGenericInfo(module: path, typeName: name),
                      !extInfo.params.isEmpty {
                let extParams = extInfo.params
                let packParamIndices = extInfo.packParamIndices
                let letters = ["A", "B", "C", "D", "E", "F", "G"]
                let count = min(extParams.count, letters.count)
                renamedExtParams = Array(letters[..<count])
                stdlibPlaceholderRename = { s in
                    var res = s
                    for i in 0..<count {
                        if packParamIndices.contains(i) {
                            res = res.replacingOccurrences(of: "Pack{repeat \(letters[i])}", with: "repeat each \(extParams[i])")
                            res = res.replacingOccurrences(of: "Pack{ repeat \(letters[i]) }", with: "repeat each \(extParams[i])")
                        }
                        if extParams[i] != letters[i] {
                            res = res.replaceWord(letters[i], with: extParams[i])
                        }
                    }
                    return res
                }
            } else {
                stdlibPlaceholderRename = { $0 }
            }
            constraintSuffix = fixPackRefs(stdlibPlaceholderRename(constraintSuffix), parser: parser, inWhere: true)
            if !constraintSuffix.isEmpty,
               let boundReg = try? NSRegularExpression(pattern: #"([A-Za-z_][A-Za-z0-9_.]*)\s*:\s*([A-Za-z_][A-Za-z0-9_.]*)"#, options: []) {
                let nsCS = constraintSuffix as NSString
                for m in boundReg.matches(in: constraintSuffix, options: [], range: NSRange(location: 0, length: nsCS.length)) {
                    let param = nsCS.substring(with: m.range(at: 1))
                    let proto = nsCS.substring(with: m.range(at: 2))
                    constraintSuffix = constraintSuffix.replacingOccurrences(of: "\(param).\(proto).", with: "\(param).")
                }
            }
            if kind == "protocol" && !constraintSuffix.isEmpty {
                for m in self.members.values {
                    if case .associatedType(let decl) = m {
                        var header = decl.trimmingCharacters(in: .whitespaces)
                        if let bIdx = header.firstIndex(of: "{") { header = String(header[..<bIdx]).trimmingCharacters(in: .whitespaces) }
                        if let colon = header.firstIndex(of: ":") {
                            let lhs = String(header[..<colon]).components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                            let rhs = String(header[header.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                            if lhs.count >= 2 && lhs[0] == "associatedtype" {
                                let assocName = lhs[1]
                                for rawBound in rhs.components(separatedBy: "&") {
                                    let proto = rawBound.trimmingCharacters(in: .whitespaces).components(separatedBy: ".").last ?? ""
                                    if !proto.isEmpty {
                                        constraintSuffix = constraintSuffix.replacingOccurrences(of: "Self.\(assocName).\(proto).", with: "Self.\(assocName).")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let isDecimalBridge = (parser?.getTopLevelModule(for: self) == "__C" && name == "NSDecimal")
            let isObjcExt = (parser?.getTopLevelModule(for: self) == "__C") && !isDecimalBridge
            let effectiveExtPath = isDecimalBridge ? "Foundation.Decimal" : currentPath
            if isObjcExt {
                extLines.append("// --- ObjC Extension (bridge-header required) ---")
            }
            var retroactiveConformanceSuffix = ""
            var retroactiveProtos = [String]()
            if self.effectiveMovedFromModule() == nil && parser?.getTopLevelModule(for: self) != defaultModule && !retroactiveConformanceEmitted {
                let wellKnownStdlib: Set<String> = ["Equatable", "Hashable", "Codable", "Decodable", "Encodable", "Sendable", "Error", "CustomStringConvertible", "CustomDebugStringConvertible", "Comparable", "Sequence", "Collection", "Strideable", "Numeric", "SignedNumeric", "AdditiveArithmetic", "FloatingPoint", "BinaryFloatingPoint", "LosslessStringConvertible", "CaseIterable", "RawRepresentable", "CodingKey", "LocalizedError", "~Copyable", "ExpressibleByArrayLiteral", "ExpressibleByDictionaryLiteral", "ExpressibleByStringLiteral", "ExpressibleByIntegerLiteral", "ExpressibleByFloatLiteral", "ExpressibleByNilLiteral", "ExpressibleByBooleanLiteral", "OptionSet", "SetAlgebra", "Identifiable", "IteratorProtocol", "AsyncSequence", "AsyncIteratorProtocol"]
                let retroactive = conformances.compactMap { conf -> String? in
                    let clean = conf.replacingOccurrences(of: "any ", with: "")
                    if (clean == "Equatable" || clean == "Swift.Equatable") && defaultModule == "CoreMedia" && isObjcExt && name == "CMTime" { return "Equatable" }
                    if clean.hasPrefix("Swift.") || clean.hasPrefix("Foundation.") { return nil }
                    if wellKnownStdlib.contains(clean) { return nil }
                    return clean
                }
                if !retroactive.isEmpty {
                    retroactiveConformanceEmitted = true
                    retroactiveProtos = retroactive
                    retroactiveConformanceSuffix = ": " + retroactive.sorted().joined(separator: ", ")
                }
            }
            if !isProtocol && kind != "protocol" && name != "RawRepresentable" && !constraintSuffix.isEmpty && retroactiveConformanceSuffix.isEmpty,
               let parser = parser, let modNode = parser.modules[defaultModule] {
                var condProtos = [String]()
                let boundRegex = try? NSRegularExpression(pattern: #":\s*([A-Za-z_][A-Za-z0-9_]*)"#, options: [])
                let nsConst = constraintSuffix as NSString
                for m in boundRegex?.matches(in: constraintSuffix, options: [], range: NSRange(location: 0, length: nsConst.length)) ?? [] {
                    let candProto = nsConst.substring(with: m.range(at: 1))
                    if let pNode = modNode.nestedTypes[candProto], pNode.kind == "protocol",
                       pNode.conformances.isEmpty,
                       !pNode.members.values.contains(where: {
                           if case .associatedType(let a) = $0 { return a.containsWord("Body") }
                           return false
                       }),
                       !self.hasConformance(candProto),
                       !condProtos.contains(candProto) {
                        let reqNames = Set(pNode.members.values.compactMap { m -> String? in
                            switch m {
                            case .method(let mn, _, _): return mn.split(separator: "<").first.map(String.init)
                            case .property(let pn, _, _, _): return pn
                            default: return nil
                            }
                        })
                        let implNames = Set(membersList.compactMap { m -> String? in
                            switch m {
                            case .method(let mn, _, _): return mn.split(separator: "<").first.map(String.init)
                            case .property(let pn, _, _, _): return pn
                            default: return nil
                            }
                        })
                        if !reqNames.isEmpty && reqNames.isSubset(of: implNames) {
                            condProtos.append(candProto)
                        }
                    }
                }
                if !condProtos.isEmpty {
                    retroactiveConformanceSuffix = ": " + condProtos.sorted().joined(separator: ", ")
                }
            }
            if isProtocol && self.conformances.isEmpty && parser?.getTopLevelModule(for: self) == defaultModule,
               let parser = parser,
               let selfEqReg = try? NSRegularExpression(pattern: #"^\s*where\s+Self\s*==\s*([A-Za-z_][A-Za-z0-9_.]*)\s*$"#, options: []) {
                let nsCS = constraintSuffix as NSString
                if let match = selfEqReg.firstMatch(in: constraintSuffix, options: [], range: NSRange(location: 0, length: nsCS.length)) {
                    let extType = nsCS.substring(with: match.range(at: 1))
                    let rootName = extType.components(separatedBy: ".").first ?? extType
                    if rootName != "Self" && parser.modules[defaultModule]?.nestedTypes[rootName] == nil {
                        var bodyLines = [String]()
                        var assocMap = [String: String]()
                        for pMember in self.members.values {
                            guard case .associatedType(let decl) = pMember else { continue }
                            var d = decl.trimmingCharacters(in: .whitespaces)
                            if d.hasPrefix("associatedtype ") { d = String(d.dropFirst("associatedtype ".count)) }
                            let assocName = d.components(separatedBy: CharacterSet(charactersIn: ":=")).first?.trimmingCharacters(in: .whitespaces) ?? ""
                            guard !assocName.isEmpty else { continue }
                            if d.contains("AsyncSequence") {
                                assocMap[assocName] = "AsyncStream<Any>"
                                bodyLines.append("    public typealias \(assocName) = AsyncStream<Any>")
                            } else if !d.contains(":") {
                                assocMap[assocName] = "Any"
                                bodyLines.append("    public typealias \(assocName) = Any")
                            }
                        }
                        let resolveSelfAssoc: (String) -> String = { raw in
                            var out = raw.replaceWord("A", with: "Self").replaceMultiSegmentSelfPathsWithAny()
                            for (k, v) in assocMap {
                                out = out.replacingOccurrences(of: "Self.\(k)", with: v)
                            }
                            return out
                        }
                        for pMember in self.members.values {
                            switch pMember {
                            case .property(let pn, let pt, let isRO, let isSt):
                                let st = isSt ? "static " : ""
                                let t = resolveSelfAssoc(pt)
                                let acc = isRO ? "{ get { fatalError() } }" : "{ get { fatalError() } set {} }"
                                bodyLines.append("    public \(st)var \(pn): \(t) \(acc)")
                            case .method(_, let ms, let isSt):
                                let st = isSt ? "static " : ""
                                let s = resolveSelfAssoc(ms)
                                bodyLines.append("    public \(st)func \(s) { fatalError() }")
                            default:
                                break
                            }
                        }
                        if !bodyLines.isEmpty {
                            extLines.append("extension \(extType): \(self.name) {")
                            extLines.append(contentsOf: bodyLines)
                            extLines.append("}")
                        }
                    }
                }
            }
            if isObjcExt && membersList.isEmpty && retroactiveConformanceSuffix.isEmpty && constraintSuffix.isEmpty {
                return ""
            }
            extLines.append("extension \(effectiveExtPath)\(retroactiveConformanceSuffix)\(constraintSuffix) {")
            let extNextIndent = "    "
            if !retroactiveProtos.isEmpty, let parser = parser, let modNode = parser.modules[defaultModule] {
                let allRetroSet = Set(retroactiveProtos + retroactiveProtos.compactMap { $0.components(separatedBy: ".").last })
                var emittedAliases = Set<String>()
                var emittedStubDecls = Set<String>()
                for rp in retroactiveProtos {
                    let rpShort = rp.components(separatedBy: ".").last ?? rp
                    guard let pNode = Self.findNestedType(path: rp, in: modNode, defaultModule: defaultModule) ?? modNode.nestedTypes[rpShort],
                          pNode.kind == "protocol" else { continue }
                    if rpShort == "_CMObjectiveCBridgeableWithRawValue" && isObjcExt && !emittedAliases.contains("_ObjectiveCType") {
                        emittedAliases.insert("_ObjectiveCType")
                        extLines.append("\(extNextIndent)public typealias _ObjectiveCType = RawValue._ObjectiveCType")
                    }
                    for pMember in pNode.members.values {
                        if case .associatedType(let decl) = pMember,
                           let eqOrColon = decl.firstIndex(of: ":") {
                            let left = decl[..<eqOrColon].trimmingCharacters(in: .whitespaces)
                            let parts = left.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                            if parts.count >= 2, parts[0] == "associatedtype" {
                                let assocName = parts[1]
                                let bound = decl[decl.index(after: eqOrColon)...].trimmingCharacters(in: .whitespaces)
                                if !emittedAliases.contains(assocName) {
                                    let alreadyInExt = membersList.contains {
                                        if case .associatedType(let s) = $0 { return s.contains("typealias \(assocName)") }
                                        return false
                                    }
                                    if !alreadyInExt {
                                        if allRetroSet.contains(bound) {
                                            emittedAliases.insert(assocName)
                                            extLines.append("\(extNextIndent)public typealias \(assocName) = Self")
                                        } else if (Self.findNestedType(path: bound, in: modNode, defaultModule: defaultModule)?.kind == "protocol" || modNode.nestedTypes[bound]?.kind == "protocol"),
                                                  let witness = Self.findConformer(forProtocol: bound, in: modNode, defaultModule: defaultModule) {
                                            emittedAliases.insert(assocName)
                                            extLines.append("\(extNextIndent)public typealias \(assocName) = \(witness)")
                                        }
                                    }
                                }
                            }
                        } else if parser.getTopLevelModule(for: self) != defaultModule {
                            switch pMember {
                            case .initializer(let sig):
                                if isDecimalBridge && membersList.isEmpty {
                                    let s = sig.replaceWord("A", with: "Self")
                                    if emittedStubDecls.insert("init:\(s)").inserted {
                                        extLines.append("\(extNextIndent)public \(s) { fatalError() }")
                                    }
                                }
                            case .property(let pn, let pt, let isRO, let isSt):
                                let hasProp = membersList.contains {
                                    if case .property(let mn, _, _, let mSt) = $0 { return mn == pn && mSt == isSt }
                                    return false
                                }
                                if !hasProp {
                                    let t = pt.replaceWord("A", with: "Self").replaceMultiSegmentSelfPathsWithAny()
                                    let st = isSt ? "static " : ""
                                    let acc = isRO ? "{ get { fatalError() } }" : "{ get { fatalError() } set {} }"
                                    if emittedStubDecls.insert("var:\(st)\(pn)").inserted {
                                        extLines.append("\(extNextIndent)public \(st)var \(pn): \(t) \(acc)")
                                    }
                                }
                            case .method(let mn, let ms, let isSt):
                                let baseMn = mn.split(separator: "<").first.map(String.init) ?? mn
                                let s = ms.replaceWord("A", with: "Self").replaceMultiSegmentSelfPathsWithAny()
                                let normSig: (String) -> String = { raw in
                                    raw.replacingOccurrences(of: effectiveExtPath, with: "Self")
                                        .replacingOccurrences(of: currentPath, with: "Self")
                                        .replacingOccurrences(of: "\(defaultModule).", with: "")
                                        .replacingOccurrences(of: "Swift.", with: "")
                                        .replaceWord(self.name, with: "Self")
                                        .replacingOccurrences(of: "any ", with: "")
                                        .replacingOccurrences(of: " ", with: "")
                                }
                                let normMs = normSig(ms)
                                let normS = normSig(s)
                                let hasMethod = membersList.contains {
                                    if case .method(let cmn, let cms, let mSt) = $0 {
                                        let baseCmn = cmn.split(separator: "<").first.map(String.init) ?? cmn
                                        let normCms = normSig(cms)
                                        return baseCmn == baseMn && mSt == isSt && (normCms == normMs || normCms == normS)
                                    }
                                    return false
                                }
                                if !hasMethod && !ms.contains("<") {
                                    if !s.contains("Self.") {
                                        let st = isSt ? "static " : ""
                                        if emittedStubDecls.insert("func:\(st)\(mn):\(s)").inserted {
                                            extLines.append("\(extNextIndent)public \(st)func \(s) { fatalError() }")
                                        }
                                    }
                                }
                            default:
                                break
                            }
                        }
                    }
                    if parser.getTopLevelModule(for: self) != defaultModule && pNode.conformsTransitively(to: "CustomStringConvertible", parser: parser) {
                        let hasDesc = membersList.contains {
                            if case .property(let pn, _, _, let pSt) = $0 { return pn == "description" && !pSt }
                            return false
                        }
                        if !hasDesc && emittedStubDecls.insert("var:description").inserted {
                            extLines.append("\(extNextIndent)public var description: Swift.String { get { fatalError() } }")
                        }
                    }
                }
            }
            
            // Used to unconditionally drop every extension-rendered init(from:) for struct/enum
            // kinds, on the assumption generateCode()'s own Codable-completeness fallback always
            // covers it -- but that fallback used to check only the type's own `members` for
            // struct/enum, so a real init(from:) living ONLY in an extension (e.g. a moved type
            // like TokenGenerationCore's OneShotRequest, whose real Decodable init is added via a
            // TokenGenerationCore extension, not the enum's own body) got dropped from BOTH the
            // body (correctly, nothing to duplicate) AND this extension (incorrectly, silently
            // losing the only declaration of it), so it was never emitted anywhere. Only strip it
            // here when `members` already has a real one to avoid a duplicate declaration.
            let filteredMembersList = membersList.filter { member in
                if case .initializer(let sig) = member {
                    if sig.contains("init(from:") {
                        return !members.values.contains(where: { if case .initializer(let s) = $0 { return s.contains("init(from:") } else { return false } })
                    }
                    if !isProtocol && constraintSuffix.isEmpty {
                        let normSig = sig.trimmingCharacters(in: .whitespaces)
                        if members.values.contains(where: { if case .initializer(let s) = $0 { return s.trimmingCharacters(in: .whitespaces) == normSig } else { return false } }) {
                            return false
                        }
                    }
                }
                return true
            }
            var emittedSubscriptHeaders = Set<String>()
            let sortedExt = filteredMembersList.sorted(by: { 
                switch ($0, $1) {
                case (.initializer(_), .initializer(_)): return false
                case (.initializer(_), _): return true
                case (_, .initializer(_)): return false
                case (.property(let n1, _, _, _), .property(let n2, _, _, _)): return n1 < n2
                default: return false
                }
            })
            
            for member in sortedExt {
                switch member {
                case .initializer(let sig):
                    var cleanedSig = injectDefaultArguments(signature: sig, methodName: "init", isStatic: false, parser: parser)
                    if isProtocol {
                        cleanedSig = cleanedSig.replaceWord("A", with: "Self")
                    }
                    var initGenericInScope = Set<String>()
                    if let openAngle = cleanedSig.firstIndex(of: "<"),
                       let openParen = cleanedSig.firstIndex(of: "("),
                       openAngle < openParen {
                        var depth = 0
                        var closeAngle: String.Index? = nil
                        var i = openAngle
                        while i < openParen {
                            if cleanedSig[i] == "<" { depth += 1 }
                            else if cleanedSig[i] == ">" {
                                depth -= 1
                                if depth == 0 { closeAngle = i; break }
                            }
                            i = cleanedSig.index(after: i)
                        }
                        if let ca = closeAngle {
                            let inside = String(cleanedSig[cleanedSig.index(after: openAngle)..<ca])
                            for param in inside.components(separatedBy: ",") {
                                let p = param.trimmingCharacters(in: .whitespaces)
                                if !p.isEmpty { initGenericInScope.insert(p) }
                            }
                        }
                    }
                    let effectiveScope = extInScope.union(initGenericInScope)
                    cleanedSig = cleanedSig.replaceGenericPlaceholderPathsWithAny(inScope: effectiveScope, extraAllowed: extraAllowedAssocTypes(for: cleanedSig, parser: parser), allowedByParam: allowedAssocTypesByParam(for: cleanedSig, constraintSuffix: constraintSuffix, parser: parser))
                    if !isProtocol && !renamedExtParams.isEmpty && renamedExtParams.allSatisfy({ !initGenericInScope.contains($0) }) {
                        cleanedSig = stdlibPlaceholderRename(cleanedSig)
                    }
                    cleanedSig = fixPackRefs(qualifyShadowedEnclosingTypes(
                        eraseOutOfScopePlaceholders(cleanedSig, inScope: effectiveScope),
                        parser: parser
                    ), parser: parser)
                    let convenienceMod = (kind == "class" || baseClass != nil) ? "convenience " : ""
                    if isObjcExt {
                        extLines.append("\(extNextIndent)@nonobjc public \(convenienceMod)\(cleanedSig) { fatalError() }")
                    } else {
                        extLines.append("\(extNextIndent)public \(convenienceMod)\(cleanedSig) { fatalError() }")
                    }
                case .property(let n, let t, let isReadOnly, let isStatic):
                // Swift forbids a static property with the exact same name as a nested type in the same type body.
                if isStatic && !isProtocol && self.nestedTypes[n] != nil {
                    continue
                }
                    var cleanT = t
                    let fullEnclosingPath = self.getEnclosingPath().isEmpty ? self.name : self.getEnclosingPath() + "." + self.name
                    cleanT = cleanT.stripParentPrefix(parentName: fullEnclosingPath)
                    if isProtocol {
                        cleanT = cleanT.replaceWord("A", with: "Self")
                        cleanT = cleanT.replacePlaceholderDotsWithSelf(validAssoc: getAllAssociatedTypes(parser: parser))
                        let hasExecConfig = isProtocol && members.values.contains { if case .associatedType(let a) = $0 { return a.contains("Executor") }; return false }
                    if hasExecConfig { cleanT = cleanT.replacingOccurrences(of: "Self.Executor.Configuration", with: "___SELF_EXEC_CONFIG___") }
                    cleanT = cleanT.replaceMultiSegmentSelfPathsWithAny()
                    if hasExecConfig { cleanT = cleanT.replacingOccurrences(of: "___SELF_EXEC_CONFIG___", with: "Self.Executor.Configuration") }
                    } else {
                        cleanT = cleanT.replaceGenericPlaceholderPathsWithAny(inScope: extInScope, extraAllowed: extraAllowedAssocTypes(for: cleanT, parser: parser), allowedByParam: allowedAssocTypesByParam(for: cleanT, constraintSuffix: constraintSuffix, parser: parser))
                    }
                    if !isProtocol && !renamedExtParams.isEmpty {
                        cleanT = stdlibPlaceholderRename(cleanT)
                    }
                    cleanT = fixPackRefs(qualifyShadowedEnclosingTypes(extCleanScope(cleanT), parser: parser), parser: parser)
                    
                    let staticMod = isStatic ? "static " : ""
                    if n == "defaultResolverSpecification" && isStatic && cleanT == "some Sendable" &&
                       conformances.contains(where: { $0 == "_IntentValue" || $0.hasSuffix("._IntentValue") }) {
                        cleanT = "AppIntents.EmptyResolverSpecification<Self>"
                    }
                    if cleanT.contains("<some Sendable>"), let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                        var protoCandidates = isProtocol ? [self.name] : Array(conformances)
                        let extBoundRegex = try? NSRegularExpression(pattern: #":\s*([A-Za-z_][A-Za-z0-9_]*)"#, options: [])
                        let nsCS = constraintSuffix as NSString
                        for m in extBoundRegex?.matches(in: constraintSuffix, options: [], range: NSRange(location: 0, length: nsCS.length)) ?? [] {
                            protoCandidates.append(nsCS.substring(with: m.range(at: 1)))
                        }
                        for conf in protoCandidates {
                            let confName = conf.components(separatedBy: ".").last ?? conf
                            if let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol" {
                                let hasViewAssoc = pNode.members.values.contains {
                                    if case .associatedType(let decl) = $0 {
                                        return decl.contains(": SwiftUI.View") || decl.contains(": View")
                                    }
                                    return false
                                }
                                if hasViewAssoc {
                                    cleanT = cleanT.replacingOccurrences(of: "<some Sendable>", with: "<SwiftUI.EmptyView>")
                                    break
                                }
                            }
                        }
                    }
                    if n == "subscript" || n == "`subscript`" {
                        let renderedSub = renderSubscript(cleanT: cleanT, isProtocol: isProtocol, isReadOnly: isReadOnly, staticMod: staticMod, finalMod: "", overrideMod: "", nextIndent: extNextIndent, inScope: extInScope, isExtension: true)
                        let subHeader = renderedSub.components(separatedBy: "{").first?.trimmingCharacters(in: .whitespaces) ?? renderedSub
                        if emittedSubscriptHeaders.insert(subHeader).inserted {
                            extLines.append(renderedSub)
                        }
                    } else {
                        if n == "body" && cleanT == "some SwiftUI.View" && (hasConformance("Widget") || hasConformance("SwiftUI.Widget") || hasConformance("WidgetKit.Widget")) {
                        cleanT = "some SwiftUI.WidgetConfiguration"
                    }
                    if n == "body" && cleanT == "some SwiftUI.View" && (hasConformance("DynamicInstructions") || hasConformance("StoreContent") || hasConformance("WidgetConfiguration") || hasConformance("SwiftUI.WidgetConfiguration") || hasConformance("ControlWidgetConfiguration") || hasConformance("SwiftUI.ControlWidgetConfiguration") || hasConformance("ControlWidgetTemplate") || hasConformance("SwiftUI.ControlWidgetTemplate")) && !hasConformance("View") && !hasConformance("SwiftUI.View") {
                        cleanT = "Never"
                    }
                    if n == "ancestorSpace" && hasConformance("CoordinateSpace3D") && cleanT == "(some Sendable)?" {
                        cleanT = "\(escapeKeyword(self.name))?"
                    }
                    if cleanT.contains("some Sendable") || cleanT.contains("IdentifiedStoreContent<Any>"), let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                        for conf in conformances {
                            let confName = conf.components(separatedBy: ".").last ?? conf
                            if let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol" {
                                for pm in pNode.members.values {
                                    if case .property(let pn, let pt, _, _) = pm, pn == n, (pt.contains("Self.") || pt.contains("A.")) {
                                        let assocNames = pNode.members.values.compactMap { m -> String? in
                                            if case .associatedType(let decl) = m,
                                               (decl.contains(": SwiftUI.View") || decl.contains(": View")) {
                                                return decl.replacingOccurrences(of: "associatedtype ", with: "")
                                                    .components(separatedBy: ":").first?
                                                    .trimmingCharacters(in: .whitespaces)
                                            }
                                            return nil
                                        }
                                        if assocNames.contains(where: { pt.contains("Self.\($0)") || pt.contains("A.\($0)") }) {
                                            if cleanT == "some Sendable" {
                                                cleanT = "some SwiftUI.View"
                                            } else {
                                                cleanT = cleanT.replacingOccurrences(of: "<some Sendable>", with: "<SwiftUI.EmptyView>")
                                                cleanT = cleanT.replacingOccurrences(of: "IdentifiedStoreContent<Any>", with: "IdentifiedStoreContent<SwiftUI.EmptyView>")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    let defaultVal = TypeNode.defaultReturnValue(for: cleanT)
                        let getter = defaultVal == "fatalError()" ? "{ fatalError() }" : (defaultVal.isEmpty ? "{}" : "{ return \(defaultVal) }")
                        let hasLifetime = isReadOnly && isLifetimeSpanType(cleanT)
                        let getPrefix = hasLifetime ? "@_lifetime(borrow self) get" : "get"
                        let effectiveReadOnly = isReadOnly || cleanT.contains("repeat each ")
                        let suffix = effectiveReadOnly ? "{ \(getPrefix) \(getter) }" : "{ \(getPrefix) \(getter) set {} }"
                        if cleanT.contains("Mutex<") || cleanT.contains("Synchronization.Mutex<") || (!isStatic && (cleanT.contains("Atomic<") || cleanT.contains("Synchronization.Atomic<"))) {
                            extLines.append("\(extNextIndent)public \(staticMod)let \(n): \(cleanT)")
                        } else {
                            extLines.append("\(extNextIndent)public \(staticMod)var \(n): \(cleanT) \(suffix)")
                        }
                    }
                case .method(let name, let sig, var isStatic):
                    var cleanedSig = sig.strippingOperatorFixityMarkers()
                    let cleanN = name.strippingOperatorFixityMarkers().trimmingCharacters(in: .whitespaces)
                    let isOperator = !cleanN.isEmpty && cleanN.allSatisfy { "+-*/=<>&|^~%!?.".contains($0) }
                    if isOperator {
                        isStatic = true
                    }
                    cleanedSig = injectDefaultArguments(signature: cleanedSig, methodName: cleanN, isStatic: isStatic, parser: parser)
                    // Only a method generic param literally named bare "A" can collide with the
                    // protocol's own "A" == Self placeholder — replaceWord("A", with: "Self")
                    // already word-boundary-skips "A1"/"A2" etc (isWordCharAfter treats a
                    // trailing digit as part of the same word), so checking for "A1" here was
                    // needlessly disabling the Self-substitution for every method that merely
                    // HAS an A1 generic param, even though A1 was never actually at risk. That
                    // false positive left bare "A" (meaning Self) unresolved in the method body,
                    // which then fell out of `inScope` and got erased to `Any` downstream —
                    // e.g. Combine's `Publisher.flatMap<A1>(...) -> Publishers.FlatMap<A1, A>`
                    // needs the trailing "A" turned into "Self", not erased to "Any".
                    let shouldReplaceA = !cleanedSig.hasGenericPlaceholderInBrackets(p: "A")
                    if isProtocol {
                        cleanedSig = cleanedSig.replacePlaceholderDotsWithSelf(validAssoc: getAllAssociatedTypes(parser: parser))
                        if shouldReplaceA {
                            cleanedSig = cleanedSig.replaceWord("A", with: "Self")
                        }
                        let hasTransAssoc = isProtocol && getAllAssociatedTypes(parser: parser).contains("Transformer")
                    let hasExecConfig = isProtocol && members.values.contains { if case .associatedType(let a) = $0 { return a.contains("Executor") }; return false }
                    if hasTransAssoc {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Transformer.Input", with: "___SELF_TRANS_INPUT___")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Transformer.Output", with: "___SELF_TRANS_OUTPUT___")
                    }
                    if hasExecConfig { cleanedSig = cleanedSig.replacingOccurrences(of: "Self.Executor.Configuration", with: "___SELF_EXEC_CONFIG___") }
                    if self.name == "_CMObjectiveCBridgeableWithRawValue" {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "Self.RawValue._ObjectiveCType", with: "Self._ObjectiveCType")
                    }
                    cleanedSig = cleanedSig.replaceMultiSegmentSelfPathsWithAny()
                    if hasTransAssoc {
                        cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_TRANS_INPUT___", with: "Self.Transformer.Input")
                        cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_TRANS_OUTPUT___", with: "Self.Transformer.Output")
                    }
                    if hasExecConfig { cleanedSig = cleanedSig.replacingOccurrences(of: "___SELF_EXEC_CONFIG___", with: "Self.Executor.Configuration") }

                        // Remove "A" and "Self" from the method generic parameter list (it represents Self)
                        if let openIdx = cleanedSig.firstIndex(of: "<"),
                           let parenIdx = cleanedSig.firstIndex(of: "("),
                           openIdx < parenIdx {
                            let methodName = String(cleanedSig[..<parenIdx]).trimmingCharacters(in: .whitespaces)
                            if methodName.contains("<") {
                                if let closeIdx = cleanedSig.firstIndex(of: ">"), openIdx < closeIdx {
                                    let inside = String(cleanedSig[cleanedSig.index(after: openIdx)..<closeIdx])
                                    let parts = inside.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                                    let filtered = parts.filter { 
                                        if $0 == "Self" { return false }
                                        if $0 == "A" && shouldReplaceA { return false }
                                        return true
                                    }
                                    if filtered.isEmpty {
                                        cleanedSig = String(cleanedSig[..<openIdx]) + String(cleanedSig[cleanedSig.index(after: closeIdx)...])
                                    } else {
                                        cleanedSig = String(cleanedSig[..<openIdx]) + "<\(filtered.joined(separator: ", "))>" + String(cleanedSig[cleanedSig.index(after: closeIdx)...])
                                    }
                                }
                            }
                        }
                    }
                    
                    var methodGenericInScope = Set<String>()
                    if let openAngle = cleanedSig.firstIndex(of: "<"),
                       let openParen = cleanedSig.firstIndex(of: "("),
                       openAngle < openParen {
                        var depth = 0
                        var closeAngle: String.Index? = nil
                        var i = openAngle
                        while i < openParen {
                            if cleanedSig[i] == "<" { depth += 1 }
                            else if cleanedSig[i] == ">" {
                                depth -= 1
                                if depth == 0 { closeAngle = i; break }
                            }
                            i = cleanedSig.index(after: i)
                        }
                        if let ca = closeAngle {
                            let inside = String(cleanedSig[cleanedSig.index(after: openAngle)..<ca])
                            for param in inside.components(separatedBy: ",") {
                                var p = param.trimmingCharacters(in: .whitespaces)
                                if p.hasPrefix("each ") {
                                    p = String(p.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                                }
                                if !p.isEmpty { methodGenericInScope.insert(p) }
                            }
                        }
                    }
                    let effectiveScope = extInScope.union(methodGenericInScope)
                    
                    if !isProtocol {
                        cleanedSig = cleanedSig.replaceGenericPlaceholderPathsWithAny(inScope: effectiveScope, extraAllowed: extraAllowedAssocTypes(for: cleanedSig, parser: parser), allowedByParam: allowedAssocTypesByParam(for: cleanedSig, constraintSuffix: constraintSuffix, parser: parser))
                    }
                    
                    if !isProtocol && !renamedExtParams.isEmpty {
                        if renamedExtParams.allSatisfy({ !methodGenericInScope.contains($0) }) {
                            cleanedSig = stdlibPlaceholderRename(cleanedSig)
                        } else if !methodGenericInScope.contains("A") && name == "Dictionary" && path == "Swift" {
                            cleanedSig = cleanedSig.replaceWord("A", with: "Key")
                        } else if !methodGenericInScope.contains("B") && name == "Dictionary" && path == "Swift" {
                            cleanedSig = cleanedSig.replaceWord("B", with: "Value")
                        }
                    }

                    let methodCleanScope = { (s: String) -> String in
                        var res = s
                        let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
                        for p in placeholders {
                            if !effectiveScope.contains(p) {
                                res = res.replaceWord(p, with: "Any")
                            }
                        }
                        return res
                    }
                    cleanedSig = methodCleanScope(cleanedSig)
                    cleanedSig = cleanedSig.removingUnusedMethodGenericParams()
                    
                    for param in methodGenericInScope {
                        var isPack = false
                        if let openBracket = cleanedSig.firstIndex(of: "<"),
                           let closeBracket = cleanedSig.firstIndex(of: ">"),
                           openBracket < closeBracket {
                            let bracketContent = String(cleanedSig[openBracket...closeBracket])
                            if bracketContent.contains("each \(param)") {
                                isPack = true
                            }
                        }
                        if isPack {
                            cleanedSig = cleanedSig.replacingOccurrences(of: "repeat \(param)", with: "repeat each \(param)")
                            cleanedSig = cleanedSig.replacingOccurrences(of: "repeat  \(param)", with: "repeat each \(param)")
                            // "repeat each A.Member" parses as "repeat (each A.Member)" — invalid,
                            // since a pack-expansion member access must bind the pack element
                            // first: "repeat (each A).Member". Parenthesize when a member access
                            // follows.
                            cleanedSig = cleanedSig.replacingOccurrences(of: "repeat each \(param).", with: "repeat (each \(param)).")
                        if cleanedSig.contains("repeat ") && cleanedSig.contains("<\(param).") {
                            cleanedSig = cleanedSig.replacingOccurrences(of: "<\(param).", with: "<(each \(param)).")
                        }

                            if let whereRange = cleanedSig.range(of: " where ") {
                                let before = String(cleanedSig[..<whereRange.upperBound])
                                let after = String(cleanedSig[whereRange.upperBound...])
                                let constraints = after.splitByCommaRespectingBrackets()
                                var newConstraints = [String]()
                                for c in constraints {
                                    let trimmed = c.trimmingCharacters(in: .whitespaces)
                                    if trimmed.contains(param) && !trimmed.contains("repeat each \(param)") {
                                        let replaced = trimmed.replaceWord(param, with: "repeat each \(param)")
                                        newConstraints.append(replaced)
                                    } else {
                                        newConstraints.append(c)
                                    }
                                }
                                cleanedSig = before + newConstraints.joined(separator: ", ")
                            }
                        }
                    }
                    
                    if self.nestedTypes["Error"] != nil && cleanedSig.contains(" where ") && cleanedSig.contains(": Error") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: #": Error(?![A-Za-z0-9_])"#, with: ": Swift.Error", options: .regularExpression)
                }
                if isProtocol, let whereRange = cleanedSig.range(of: " where ") {
                    let before = String(cleanedSig[..<whereRange.upperBound])
                    let after = String(cleanedSig[whereRange.upperBound...])
                    if after.contains(": Self") {
                        let fixedAfter = after.replacingOccurrences(of: #":\s*Self(?![A-Za-z0-9_.])"#, with: ": \(self.name)", options: .regularExpression)
                        cleanedSig = before + fixedAfter
                    }
                }
                cleanedSig = fixPackRefs(qualifyShadowedEnclosingTypes(cleanedSig, parser: parser), parser: parser)
                    let staticMod = isStatic ? "static " : ""
                    if cleanN == "==" && cleanedSig.contains("(") {
                        let parts = cleanedSig.components(separatedBy: "(")
                        let argsPart = parts.dropFirst().joined(separator: "(")
                        let sigParts = argsPart.components(separatedBy: " -> ")
                        let returnType = sigParts.count > 1 ? sigParts.last!.replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces) : "Bool"
                        let allArgs = sigParts[0].trimmingCharacters(in: .whitespaces)

                        let argTypes = allArgs.components(separatedBy: ", ")
                        if argTypes.count == 2 {
                            var left = argTypes[0].replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)
                            var right = argTypes[1].replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)

                            if left.contains(":") { left = String(left.components(separatedBy: ":").last!) }
                            if right.contains(":") { right = String(right.components(separatedBy: ":").last!) }

                            left = left.stripModuleBeforeSubscriptOrGeneric()
                            right = right.stripModuleBeforeSubscriptOrGeneric()

                            if left == "Type" { left = "`Type`" }
                            if right == "Type" { right = "`Type`" }
                            if left.hasSuffix(".Type") && !left.contains("`Type`") { left = left.replacingOccurrences(of: ".Type", with: ".`Type`") }
                            if right.hasSuffix(".Type") && !right.contains("`Type`") { right = right.replacingOccurrences(of: ".Type", with: ".`Type`") }

                            left = left.trimmingCharacters(in: .whitespaces)
                            right = right.trimmingCharacters(in: .whitespaces)
                            let returnTypeClean = returnType.trimmingCharacters(in: .whitespaces)
                            let paramPrefix = self.hasConformance("~Copyable") ? "borrowing " : ""
                            let useSelfParam = (left == right && self.kind != "class" && !isObjcExt)
                            let leftType = paramPrefix + (useSelfParam ? "Self" : (isObjcExt && left == right ? effectiveExtPath : left))
                            let rightType = paramPrefix + (useSelfParam ? "Self" : (isObjcExt && left == right ? effectiveExtPath : right))
                            let isBoolReturn = returnTypeClean == "Bool" || returnTypeClean == "Swift.Bool"
                            extLines.append("\(extNextIndent)public static func == (lhs: \(leftType), rhs: \(rightType)) -> \(returnTypeClean) { \(isBoolReturn ? "true" : "fatalError()") }")
                            continue
                        }
                    }
                    if self.nestedTypes["Error"] != nil && cleanedSig.contains(" where ") && cleanedSig.contains(": Error") {
                    cleanedSig = cleanedSig.replacingOccurrences(of: #": Error(?![A-Za-z0-9_])"#, with: ": Swift.Error", options: .regularExpression)
                }
                cleanedSig = fixPackRefs(qualifyShadowedEnclosingTypes(cleanedSig, parser: parser), parser: parser)
                    cleanedSig = TypeNode.disambiguateDuplicateParameterNames(in: cleanedSig)
                    var extLifetimeAttr = ""
                    if let arrowRange = cleanedSig.range(of: "->", options: .backwards) {
                        let retPart = String(cleanedSig[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                        if isLifetimeSpanType(retPart) {
                            extLifetimeAttr = "@_lifetime(borrow self) "
                        }
                    }
                    var returnType = "Void"
                    if let parenIdx = cleanedSig.firstIndex(of: ")") {
                        let afterParen = cleanedSig[parenIdx...]
                        if let arrowIdx = afterParen.range(of: "->") {
                            returnType = String(afterParen[arrowIdx.upperBound...]).trimmingCharacters(in: .whitespaces)
                        }
                    }
                    var finalBodyOverride: String? = nil
                    if returnType == "some Sendable", let parser = parser, let modNode = parser.modules[parser.defaultModule] {
                        for conf in conformances {
                            let confName = conf.components(separatedBy: ".").last ?? conf
                            if let pNode = modNode.nestedTypes[confName], pNode.kind == "protocol" {
                                for pm in pNode.members.values {
                                    if case .method(let mn, let ms, _) = pm, mn.split(separator: "<").first == Substring(cleanN),
                                       let arrow = ms.range(of: "->", options: .backwards) {
                                        let reqRet = String(ms[arrow.upperBound...])
                                        let viewAssocs = pNode.members.values.compactMap { m -> String? in
                                            if case .associatedType(let decl) = m,
                                               (decl.contains(": SwiftUI.View") || decl.contains(": View")) {
                                                return decl.replacingOccurrences(of: "associatedtype ", with: "")
                                                    .components(separatedBy: ":").first?
                                                    .trimmingCharacters(in: .whitespaces)
                                            }
                                            return nil
                                        }
                                        if viewAssocs.contains(where: { reqRet.contains("Self.\($0)") || reqRet.contains("A.\($0)") }),
                                           let lastArrow = cleanedSig.range(of: "->", options: .backwards) {
                                            cleanedSig = String(cleanedSig[..<lastArrow.upperBound]) + " some SwiftUI.View"
                                            returnType = "some SwiftUI.View"
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if hasConformance("Tool") && cleanN == "call" && returnType == "some Sendable",
                       let lastArrow = cleanedSig.range(of: "->", options: .backwards) {
                        cleanedSig = String(cleanedSig[..<lastArrow.upperBound]) + " some FoundationModels.PromptRepresentable"
                        finalBodyOverride = "{ return \"\" }"
                    }
                    let defaultVal = TypeNode.defaultReturnValue(for: returnType)
                    let body = defaultVal.isEmpty ? "{}" : "{ return \(defaultVal) }"
                    let finalBody = finalBodyOverride ?? (defaultVal == "fatalError()" ? "{ fatalError() }" : body)
                    extLines.append("\(extNextIndent)\(extLifetimeAttr)public \(staticMod)func \(cleanedSig) \(finalBody)")
                default:
                    break
                }
            }
            if parser?.defaultModule != "AppIntentsTypeSupport" &&
               !isProtocol &&
               (retroactiveConformanceSuffix.contains("IntentValueConvertible") || conformances.contains(where: { $0 == "IntentValueConvertible" || $0 == "AppIntents.IntentValueConvertible" })) {
                let extHasMakeContainer = sortedExt.contains { if case .method(let n, _, _) = $0, n == "makeContainer" { return true }; return false }
                let selfHasMakeContainer = self.members.values.contains { if case .method(let n, _, _) = $0, n == "makeContainer" { return true }; return false }
                if !extHasMakeContainer && !selfHasMakeContainer && !hasConformance("IntentValueConvertible") {
                    extLines.append("\(extNextIndent)public func makeContainer(context: AppIntents.IntentValueContainer.ConversionContext) -> AppIntents.IntentValueContainer { fatalError() }")
                } else if !extHasMakeContainer && !selfHasMakeContainer && self.movedFromModule == nil && parser?.getTopLevelModule(for: self) != defaultModule {
                    extLines.append("\(extNextIndent)public func makeContainer(context: AppIntents.IntentValueContainer.ConversionContext) -> AppIntents.IntentValueContainer { fatalError() }")
                }
            }
            extLines.append("}")
            if isObjcExt {
                extLines.append("// --- End ObjC Extension ---")
            }
            return extLines.joined(separator: "\n") + "\n\n"
    }

    func generateExtensions(defaultModule: String, parser: Parser? = nil, path: String = "") -> String {
        var output = ""
        let separator = (path.isEmpty || path.hasSuffix("_") || path.hasSuffix(".")) ? "" : "."
        let escapedName = escapeKeyword(name)
        let currentPath: String
        if let extInfo = parser?.stdlibTypeExtensions[name] {
            let extendedTypeMoved = parser?.findTypeNode(module: extInfo.module, path: [extInfo.stdlibType])?.movedFromModule != nil
            let extPrefix = (extInfo.module == "__C" || extendedTypeMoved) ? "" : "\(extInfo.module)."
            currentPath = "\(extPrefix)\(extInfo.stdlibType).\(escapeKeyword(extInfo.displayName))"
        } else {
            currentPath = path.isEmpty ? escapedName : path + separator + escapedName
        }
        
        var inScope = Set<String>()
        // Well-known stdlib protocols (AsyncSequence, Sequence, Collection, ...) referenced only
        // via an extension constraint (e.g. "extension AsyncSequence where A.Element: X") never
        // get their own "protocol descriptor" ABI symbol parsed when they belong to Swift itself
        // rather than the framework being generated — so `kind` stays "unknown" and the "A" ==
        // Self placeholder rename below would otherwise never fire for them.
        let wellKnownStdlibProtocols: Set<String> = ["AsyncSequence", "Sequence", "Collection", "IteratorProtocol"]
        let isProtocol = kind == "protocol" || (path == "Swift" && wellKnownStdlibProtocols.contains(name))
        var assocTypes = [String]()
        for member in members.values {
            if case .associatedType(let code) = member {
                let parts = code.components(separatedBy: " ")
                if parts.count >= 2 {
                    let cleaned = parts[1].components(separatedBy: ":").first!.trimmingCharacters(in: .whitespaces)
                    assocTypes.append(cleaned)
                    inScope.insert(cleaned)
                }
            }
        }
        let sortedAssoc = assocTypes.sorted()

        if isGeneric {
            let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
            let count = getGenericCount(parser: parser)
            for i in 0..<count {
                if isProtocol {
                    if i < sortedAssoc.count {
                        inScope.insert(sortedAssoc[i])
                    } else {
                        inScope.insert(i < placeholders.count ? placeholders[i] : "A\(i)")
                    }
                } else {
                    inScope.insert(i < placeholders.count ? placeholders[i] : "A\(i)")
                }
            }
        }

        // A retroactive conformance (below) is a property of the TYPE, not of any one extension
        // block — generateOneExtension can be called multiple times for the same type
        // (extensionMembers, each constrainedExtensions constraint, each
        // originallyDefinedInExtensions module), and re-declaring the same conformance on more
        // than one of those blocks produces "redundant conformance of 'X' to protocol 'Y'".
        // Emit it on the first block only.
        var retroactiveConformanceEmitted = false


        if !extensionMembers.isEmpty {
            output += generateOneExtension(membersList: Array(extensionMembers.values), constraint: nil, inScope: inScope, isProtocol: isProtocol, path: path, currentPath: currentPath, defaultModule: defaultModule, parser: parser, retroactiveConformanceEmitted: &retroactiveConformanceEmitted)
        } else if parser?.getTopLevelModule(for: self) == "__C" && (name == "NSDecimal" || ["CoreGraphics", "CoreMedia"].contains(defaultModule)) && constrainedExtensions.isEmpty && !conformances.isEmpty {
            output += generateOneExtension(membersList: [], constraint: nil, inScope: inScope, isProtocol: isProtocol, path: path, currentPath: currentPath, defaultModule: defaultModule, parser: parser, retroactiveConformanceEmitted: &retroactiveConformanceEmitted)
        }
        
        let sortedConstraints = constrainedExtensions.keys.sorted()
        for constraint in sortedConstraints {
            if let membersMap = constrainedExtensions[constraint] {
                var finalConstraint = constraint
                // Depth-suffixed placeholders (A1, B1, ...) name a generic parameter belonging
                // to a NESTED type one level deeper than the type this extension is declared on
                // (e.g. HealthKit.SleepSessionQuery<A>.Descriptor<A1> — "A1" is Descriptor's own
                // param, distinct from the outer SleepSessionQuery's "A"). Our generic-param
                // rendering is single-level and has no placeholder for that nested param, so a
                // constraint referencing one (e.g. "where A == A1") can't be expressed — emitting
                // it verbatim produces an unresolvable "cannot find type 'A1'"/conflicting-
                // constraint error. Render the extension unconstrained instead, matching prior
                // behavior before constrained extensions on such nested generics were emitted.
                let depthSuffixedPlaceholderPattern = "\\b[A-G][0-9]+\\b"
                var dropConstraint = false
                if finalConstraint.range(of: depthSuffixedPlaceholderPattern, options: .regularExpression) != nil {
                    dropConstraint = true
                }
                let extIsProto = isProtocol || (path != defaultModule && path != "Swift" && (parser?.externalTypeIsProtocol(module: path, typeName: name) ?? false))
                if extIsProto {
                    finalConstraint = finalConstraint.replacingOccurrences(of: "where A:", with: "where Self:")
                    finalConstraint = finalConstraint.replacingOccurrences(of: "where A ", with: "where Self ")
                    finalConstraint = finalConstraint.replacingOccurrences(of: ", A:", with: ", Self:")
                    finalConstraint = finalConstraint.replacingOccurrences(of: ", A ", with: ", Self ")
                    // Replace A.member with Self.member for associated type constraints
                    finalConstraint = finalConstraint.replaceWord("A", with: "Self")
                    finalConstraint = finalConstraint.replacingOccurrences(of: "Self.\(name).", with: "Self.")
                }
                // The real ABI can carry a conditional-conformance witness (e.g. Hashable only
                // "where A: ~Copyable, ...") separately from the type's own unconditional
                // conformance list. We don't currently model that distinction and instead render
                // Hashable/Codable/Equatable as always-unconditional on the type itself — so a
                // constrained extension re-declaring the exact same synthesized witness names
                // (==, hash(into:), hashValue, encode(to:), init(from:)) is a real duplicate-
                // declaration risk, not a second, independently-needed conformance. Drop those
                // specific names from the constrained extension when the base type already
                // declares the matching conformance unconditionally.
                let hashableWitnessNames: Set<String> = ["==", "hash", "hashValue"]
                let codableWitnessNames: Set<String> = ["encode", "init(from:)"]
                let alreadyConformsHashable = hasConformance("Hashable") || hasConformance("Equatable")
                let alreadyConformsCodable = hasConformance("Codable") || hasConformance("Decodable") || hasConformance("Encodable")
                let filteredMembersMap = membersMap.filter { _, member in
                    let memberName: String
                    switch member {
                    case .method(let n, _, _): memberName = n
                    case .property(let n, _, _, _): memberName = n
                    case .initializer(let sig): memberName = sig.hasPrefix("init(from:") ? "init(from:)" : sig
                    default: return true
                    }
                    if hashableWitnessNames.contains(memberName) && alreadyConformsHashable { return false }
                    if codableWitnessNames.contains(memberName) && alreadyConformsCodable { return false }
                    return true
                }
                if !filteredMembersMap.isEmpty {
                    output += generateOneExtension(membersList: Array(filteredMembersMap.values), constraint: dropConstraint ? nil : finalConstraint, inScope: inScope, isProtocol: isProtocol, path: path, currentPath: currentPath, defaultModule: defaultModule, parser: parser, retroactiveConformanceEmitted: &retroactiveConformanceEmitted)
                }
            }
        }
        
        let sortedOrigModules = originallyDefinedInExtensions.keys.sorted()
        for origModule in sortedOrigModules {
            if let membersMap = originallyDefinedInExtensions[origModule], !membersMap.isEmpty {
                let uniqueMembers = membersMap.values.filter { member in
                    switch member {
                    case .initializer(let sig):
                        return !members.values.contains(where: { if case .initializer(let s) = $0 { return s == sig } else { return false } })
                    case .method(let name, let sig, let isStatic):
                        let cleanSig = sig.strippingOperatorFixityMarkers()
                        return !members.values.contains(where: { if case .method(let n, let s, let st) = $0 { return (s == sig || s == cleanSig || n == name) && st == isStatic } else { return false } })
                    case .property(let name, _, _, let isStatic):
                        return !members.values.contains(where: { if case .property(let n, _, _, let st) = $0 { return n == name && st == isStatic } else { return false } })
                    default:
                        return true
                    }
                }
                if !uniqueMembers.isEmpty {
                    output += "@available(macOS 10.15, iOS 13.0, watchOS 6.0, tvOS 13.0, *)\n"
                    output += "@_originallyDefinedIn(module: \"\(origModule)\", macOS 10.15)\n"
                    output += generateOneExtension(membersList: uniqueMembers, constraint: nil, inScope: inScope, isProtocol: isProtocol, path: path, currentPath: currentPath, defaultModule: defaultModule, parser: parser, retroactiveConformanceEmitted: &retroactiveConformanceEmitted)
                }
            }
        }
        
        if kind == "protocol" {
             let sortedNested = nestedTypes.values.sorted(by: { $0.name < $1.name })
             for nested in sortedNested {
                 output += nested.generateCode(indent: "", nameOverride: "\(name)_\(nested.name)", parser: parser) + "\n\n"
             }
        } else if getGenericCount(parser: parser) > 0 {
            var constrainedGroups: [String: [TypeNode]] = [:]
            for nested in nestedTypes.values.sorted(by: { $0.name < $1.name }) {
                if let ec = nested.enclosingExtensionConstraint {
                    constrainedGroups[ec, default: []].append(nested)
                }
            }
            for ec in constrainedGroups.keys.sorted() {
                output += "extension \(currentPath) \(ec) {\n"
                for nested in constrainedGroups[ec]! {
                    output += nested.generateCode(indent: "    ", parser: parser) + "\n"
                }
                output += "}\n\n"
            }
        }

        // Emit Equatable extension only for classes where Equatable was stripped from the header
        // (i.e., not exported by the TBD). If it's in the header already, no extension needed.
        let equatableWasKeptInHeader = parser?.conformancesFromTBDByType[name]?.contains("\(name):Equatable") == true
        if kind == "class" && baseClass != "NSObject" && !hasConformance("NSObject") && hasConformance("Equatable") && !equatableWasKeptInHeader {
             if hasEqualityOperator() {
                 output += "extension \(currentPath): Equatable {}\n"
             } else {
                 var genericType = currentPath
                 if isGeneric {
                     let count = getGenericCount(parser: parser)
                     let placeholders = ["A", "B", "C", "D", "E", "F", "G"]
                     var params = [String]()
                     for i in 0..<count {
                         if i < placeholders.count {
                             params.append(placeholders[i])
                         } else {
                             params.append("A\(i)")
                         }
                     }
                     genericType += "<\(params.joined(separator: ", "))>"
                 }
                 output += "extension \(currentPath): Equatable { public static func == (lhs: \(genericType), rhs: \(genericType)) -> Bool { fatalError() } }\n"
             }
        }
        
        let sortedNested = nestedTypes.values.sorted(by: { $0.name < $1.name })
        for nested in sortedNested {
            output += nested.generateExtensions(defaultModule: defaultModule, parser: parser, path: currentPath)
        }
        
        return output
    }

    private func splitFunctionType(_ typeStr: String) -> (params: String, ret: String)? {
        let trimmed = typeStr.trimmingCharacters(in: .whitespaces)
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
        guard let arrow = arrowIdx else { return nil }
        let left = String(trimmed[..<arrow]).trimmingCharacters(in: .whitespaces)
        let right = String(trimmed[trimmed.index(arrow, offsetBy: 2)...]).trimmingCharacters(in: .whitespaces)
        return (left, right)
    }

    private func renderSubscript(cleanT: String, isProtocol: Bool, isReadOnly: Bool, staticMod: String, finalMod: String, overrideMod: String, nextIndent: String, inScope: Set<String>, isExtension: Bool = false) -> String {
        var params = cleanT
        var retType = "Any"
        var genericPart = ""
        
        if let split = splitFunctionType(cleanT) {
            var paramsPart = split.params
            retType = split.ret
            
            if paramsPart.hasPrefix("<") {
                if let closeAngleIdx = paramsPart.firstIndex(of: ">") {
                    genericPart = String(paramsPart[..<paramsPart.index(after: closeAngleIdx)]).trimmingCharacters(in: .whitespaces)
                    paramsPart = String(paramsPart[paramsPart.index(after: closeAngleIdx)...]).trimmingCharacters(in: .whitespaces)
                }
            }
            
            params = Parser.fixUnnamedParameters(paramsPart, isSubscript: true)
            params = params.replacingOccurrences(of: #"\b(?:borrowing|consuming)\s+"#, with: "", options: .regularExpression)
        }
        
        if !genericPart.isEmpty {
            var cleanedSig = genericPart + params + " -> " + retType
            
            let genericPlaceholders = ["A", "B", "C", "D"]
            var paramsToRemoveFromBrackets = [String]()
            for p in genericPlaceholders {
                let variations = [p, "\(p)1", "\(p)2", "\(p)11", "\(p)21", "\(p)31"]
                for v in variations {
                    if cleanedSig.hasGenericPlaceholderInBrackets(p: v) {
                        if inScope.contains(v) {
                            paramsToRemoveFromBrackets.append(v)
                        } else {
                            cleanedSig = cleanedSig.replacingOccurrences(of: "<\(v)>", with: "<Generic\(p)>")
                            cleanedSig = cleanedSig.replacingOccurrences(of: "<\(v),", with: "<Generic\(p),")
                            cleanedSig = cleanedSig.replacingOccurrences(of: ", \(v)>", with: ", Generic\(p)>")
                            cleanedSig = cleanedSig.replacingOccurrences(of: ", \(v),", with: ", Generic\(p),")
                            cleanedSig = cleanedSig.replaceWord(v, with: "Generic\(p)")
                        }
                    }
                }
            }
            
            for p in paramsToRemoveFromBrackets {
                if let openBracket = cleanedSig.firstIndex(of: "<"),
                   let closeBracket = cleanedSig.firstIndex(of: ">"),
                   openBracket < closeBracket {
                    let prefix = cleanedSig[..<openBracket]
                    var list = String(cleanedSig[cleanedSig.index(after: openBracket)..<closeBracket])
                    let suffix = cleanedSig[closeBracket...]
                    
                    list = list.replaceWord(p, with: "")
                    list = list.replacingOccurrences(of: ",,", with: ",")
                    list = list.trimmingCharacters(in: CharacterSet(charactersIn: ", "))
                    
                    if list.isEmpty {
                        cleanedSig = String(prefix) + String(suffix.dropFirst())
                    } else {
                        cleanedSig = String(prefix) + "<\(list)>" + String(suffix.dropFirst())
                    }
                }
            }
            cleanedSig = cleanedSig.replacingOccurrences(of: "<>", with: "")
            
            params = cleanedSig
            genericPart = ""
            retType = "Any"
            if let split = splitFunctionType(cleanedSig) {
                let paramsPart = split.params
                retType = split.ret
                if paramsPart.hasPrefix("<") {
                    if let closeAngleIdx = paramsPart.firstIndex(of: ">") {
                        genericPart = String(paramsPart[..<paramsPart.index(after: closeAngleIdx)]).trimmingCharacters(in: .whitespaces)
                        params = String(paramsPart[paramsPart.index(after: closeAngleIdx)...]).trimmingCharacters(in: .whitespaces)
                    } else {
                        params = paramsPart
                    }
                } else {
                    params = paramsPart
                }
            }
        }
        
        if !genericPart.isEmpty {
            let inner = genericPart.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            let gps = inner.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            var newGps = [String]()
            for gp in gps {
                if params.contains("InlineArray<\(gp),") {
                    newGps.append("let \(gp): Int")
                } else {
                    newGps.append(gp)
                }
            }
            genericPart = "<" + newGps.joined(separator: ", ") + ">"
        }
        
        if isProtocol && !isExtension {
            let suffix = isReadOnly ? "{ get }" : "{ get set }"
            return "\(nextIndent)\(staticMod)subscript\(genericPart)\(params) -> \(retType) \(suffix)"
        } else {
            let defaultVal = TypeNode.defaultReturnValue(for: retType)
            let getter = defaultVal == "fatalError()" ? "{ fatalError() }" : (defaultVal.isEmpty ? "{}" : "{ return \(defaultVal) }")
            let hasLifetime = isReadOnly && isLifetimeSpanType(retType)
            let getPrefix = hasLifetime ? "@_lifetime(borrow self) get" : "get"
            let suffix = isReadOnly ? "{ \(getPrefix) \(getter) }" : "{ \(getPrefix) \(getter) set {} }"
            return "\(nextIndent)public \(finalMod)\(overrideMod)\(staticMod)subscript\(genericPart)\(params) -> \(retType) \(suffix)"
        }
    }
}
