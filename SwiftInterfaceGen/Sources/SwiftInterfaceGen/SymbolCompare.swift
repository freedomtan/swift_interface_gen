import Foundation

extension SwiftInterfaceGen {
    static func runCompare(args: [String]) {
        guard let compareIdx = args.firstIndex(of: "--compare"),
              compareIdx + 3 < args.count else {
            print("Usage: swift-interface-gen --compare <exports_file_path> <dylib_path> <stubs_s_output_path>")
            exit(1)
        }
        
        let tbdPath = args[compareIdx + 1]
        let dylibPath = args[compareIdx + 2]
        let stubsSPath = args[compareIdx + 3]
        
        guard let tbdContent = try? String(contentsOfFile: tbdPath, encoding: .utf8) else {
            print("Error: Could not read expected symbols file at \(tbdPath)")
            exit(1)
        }
        
        let tbdSyms = extractSymbols(from: tbdContent)
        let globalsOnly = args.contains("--globals-only")
        let dylibSyms = extractDylibSymbols(dylibPath: dylibPath, globalsOnly: globalsOnly)
        
        if ConfigManager.verbose {
            print("Total symbols in expected file: \(tbdSyms.count)")
            print("Total symbols in Dylib: \(dylibSyms.count)")
        }
        
        func normalize(_ sym: String) -> String {
            if sym.hasPrefix("_") {
                return String(sym.dropFirst())
            }
            return sym
        }
        
        var normalizedTbd = [String: String]()
        for s in tbdSyms {
            normalizedTbd[normalize(s)] = s
        }
        
        var normalizedDylib = [String: String]()
        for s in dylibSyms {
            normalizedDylib[normalize(s)] = s
        }
        
        var missing = [String]()
        for (norm, orig) in normalizedTbd {
            if normalizedDylib[norm] == nil {
                missing.append(orig)
            }
        }
        missing.sort()
        
        var extra = [String]()
        for (norm, orig) in normalizedDylib {
            if normalizedTbd[norm] == nil {
                extra.append(orig)
            }
        }
        extra.sort()
        
        // The header+"Count:" lines below are regex-parsed by verify_public.py's run_compare()
        // as a fallback when "Generated N stubs" isn't present -- keep them unconditional even
        // though the per-symbol listing that follows is verbose-only.
        print("\n--- Missing Symbols (in TBD/Expected but not in Dylib) ---")
        print("Count: \(missing.count)")
        if ConfigManager.verbose {
            for s in missing.prefix(50) {
                print("  \(s)")
            }
            if missing.count > 50 {
                print("  ... and \(missing.count - 50) more")
            }
        }

        print("\n--- Extra Symbols (in Dylib but not in TBD/Expected) ---")
        print("Count: \(extra.count)")
        if ConfigManager.verbose {
            for s in extra.prefix(50) {
                print("  \(s)")
            }
            if extra.count > 50 {
                print("  ... and \(extra.count - 50) more")
            }
        }
        
        // Generate stubs.s
        func isDataSymbol(_ sym: String) -> Bool {
            if sym.hasPrefix("_OBJC_CLASS_$_") || sym.hasPrefix("_OBJC_METACLASS_$_") || sym.hasPrefix("_OBJC_IVAR_$_") {
                return true
            }
            let dataSuffixes = ["vpZ", "vp", "vpv", "vpvZ", "MF", "Mf", "WV", "VN", "MI", "Mi", "MP", "TL", "TM", "Mr", "MrZ"]
            for suf in dataSuffixes {
                if sym.hasSuffix(suf) {
                    return true
                }
            }
            return false
        }
        
        var textStubs = ""
        var dataStubs = ""
        for sym in missing {
            if isDataSymbol(sym) {
                dataStubs += ".globl \(sym)\n.no_dead_strip \(sym)\n.align 3\n\(sym):\n    .quad 0\n    .quad 0\n"
            } else {
                textStubs += ".globl \(sym)\n.no_dead_strip \(sym)\n.align 2\n\(sym):\n    ret\n"
            }
        }
        let stubsContent = ".text\n" + textStubs + "\n.data\n" + dataStubs
        do {
            try stubsContent.write(toFile: stubsSPath, atomically: true, encoding: .utf8)
            print("Generated \(missing.count) stubs in \(stubsSPath).")
        } catch {
            print("Error writing stubs.s file: \(error)")
        }
    }
    
    static func extractDylibSymbols(dylibPath: String, globalsOnly: Bool = false) -> Set<String> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nm")
        process.arguments = [globalsOnly ? "-gU" : "-U", dylibPath]
        
        let pipe = Pipe()
        process.standardOutput = pipe
        
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if let output = String(data: data, encoding: .utf8) {
                var symbols = Set<String>()
                output.enumerateLines { line, _ in
                    let parts = line.split { $0.isWhitespace }
                    if parts.count >= 3 {
                        let symType = parts[1]
                        let symName = parts[2]
                        if symType != "U" && symType != "u" && symType != "b" {
                            symbols.insert(String(symName))
                        }
                    } else if parts.count == 2 {
                        let symType = parts[0]
                        let symName = parts[1]
                        if symType != "U" && symType != "u" && symType != "b" {
                            symbols.insert(String(symName))
                        }
                    }
                }
                return symbols
            }
        } catch {
            print("Error running nm: \(error)")
        }
        return []
    }

    struct DylibSymbolLinkage {
        var exportable: Set<String> = []
        var trueLocal: Set<String> = []
        var undefined: Set<String> = []
    }

    static func parseNmMachOLinkage(_ output: String) -> DylibSymbolLinkage {
        var linkage = DylibSymbolLinkage()
        let exportablePrefixes = [
            "non-external (was a private external) ",
            "weak private external ",
            "weak external ",
            "private external ",
            "external ",
        ]
        output.enumerateLines { line, _ in
            guard let openParen = line.firstIndex(of: "("),
                  let closeParen = line[openParen...].firstIndex(of: ")") else {
                return
            }
            let section = String(line[openParen...closeParen])
            let rest = line[line.index(after: closeParen)...].trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty else { return }

            if section == "(undefined)" {
                var tail = Substring(rest)
                let linkageTokens = ["weak ", "private ", "external ", "non-external "]
                var stripped = true
                while stripped {
                    stripped = false
                    for tok in linkageTokens where tail.hasPrefix(tok) {
                        tail = tail.dropFirst(tok.count)
                        stripped = true
                    }
                }
                if let sym = tail.split(whereSeparator: { $0.isWhitespace }).first {
                    linkage.undefined.insert(String(sym))
                }
                return
            }

            for prefix in exportablePrefixes where rest.hasPrefix(prefix) {
                let tail = rest.dropFirst(prefix.count)
                if let sym = tail.split(whereSeparator: { $0.isWhitespace }).first {
                    linkage.exportable.insert(String(sym))
                }
                return
            }

            if rest.hasPrefix("non-external ") {
                let tail = rest.dropFirst("non-external ".count)
                if let sym = tail.split(whereSeparator: { $0.isWhitespace }).first {
                    linkage.trueLocal.insert(String(sym))
                }
            }
        }
        return linkage
    }

    static func extractDylibSymbolLinkage(dylibPath: String) -> DylibSymbolLinkage {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nm")
        process.arguments = ["-m", dylibPath]

        let pipe = Pipe()
        process.standardOutput = pipe

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if let output = String(data: data, encoding: .utf8) {
                return parseNmMachOLinkage(output)
            }
        } catch {
            print("Error running nm -m: \(error)")
        }
        return DylibSymbolLinkage()
    }

    static func partitionSelfAlignMissingSymbols(
        expectedSymbols: [String],
        linkage: DylibSymbolLinkage
    ) -> (inline: [String], sidecar: [String]) {
        func normalize(_ sym: String) -> String {
            sym.hasPrefix("_") ? String(sym.dropFirst()) : sym
        }

        let normalizedExportable = Set(linkage.exportable.map(normalize))
        let normalizedTrueLocal = Set(linkage.trueLocal.map(normalize))
        let normalizedUndefined = Set(linkage.undefined.map(normalize))

        var seen = Set<String>()
        var inline: [String] = []
        var sidecar: [String] = []
        for s in expectedSymbols {
            let norm = normalize(s)
            guard !seen.contains(norm) else { continue }
            seen.insert(norm)
            guard !normalizedExportable.contains(norm) else { continue }
            if normalizedTrueLocal.contains(norm) || normalizedUndefined.contains(norm) {
                sidecar.append(s)
            } else {
                inline.append(s)
            }
        }
        inline.sort()
        sidecar.sort()
        return (inline, sidecar)
    }

    // Extensions on Swift stdlib types (e.g. RawSpan, Float, Double, Int, etc.) defined in this
    // module use mangled names starting with _$ss, _$sSf, etc. -- we can't define extensions on
    // ~Escapable stdlib types or system primitive types, so those (and any cross-module-extension
    // symbol not attributable to this module) get filtered from the expected-export set. Shared
    // by main()'s <module>_exports.txt writer and selfAlignInterface(), which must diff against
    // this same filtered set rather than raw parser.tbdSymbols (which also includes depth-1
    // reexported-library symbols that were never expected to be exported by this module).
    static func filteredExportSymbols(currentModule: String, tbdContent: String, parser: Parser) -> [String] {
        let stdlibExtPrefixes = ["_$ss", "_$sSf", "_$sSd", "_$sSi", "_$sSu", "_$sSb",
                                 "_$sSS", "_$sSs",  // Float/Double/Int/UInt/Bool/String/Substring
                                 "_$sSo"]           // ObjC class extensions (So = Swift ObjC bridge)
        var movedTypeNames = Set<String>()
        if let moduleNode = parser.modules[currentModule] {
            for t in moduleNode.nestedTypes.values where t.movedFromModule != nil {
                movedTypeNames.insert(t.name)
            }
        }

        var filteredExports = parser.ownTbdSymbols.sorted().filter { sym in
            if stdlibExtPrefixes.contains(where: { sym.hasPrefix($0) }) {
                return false
            }
            if sym.hasPrefix("_$s") || sym.hasPrefix("$s") {
                if let mod = Parser.getMangledModule(sym), mod != currentModule {
                    // Can't just check for the literal "<currentModule.count><currentModule>E"
                    // substring -- Swift's mangler substitutes repeated identifier prefixes with
                    // back-references (e.g. CoreAIDelegates's shared "CoreAI" prefix with an
                    // earlier-mangled CoreAICompiler collapses "15CoreAIDelegatesE" down to
                    // "0A11AIDelegatesE"), so the literal marker silently never matches and a
                    // real cross-module extension member (e.g. CoreAIDelegates's own
                    // `extension Compiler { static func compileModel(...) }`) gets dropped from
                    // the exports list entirely, breaking linking for anything that calls it.
                    let isExtension: Bool
                    if let demangled = demangle(symbol: sym) {
                        isExtension = demangled.contains("(extension in \(currentModule))")
                    } else {
                        let extMarker = "\(currentModule.count)\(currentModule)E"
                        isExtension = sym.contains(extMarker)
                    }
                    let isMoved = movedTypeNames.contains(where: { sym.contains($0) })
                    if !isExtension && !isMoved {
                        return false
                    }
                }
            }
            return true
        }
        let ownObjcClasses = extractObjcClasses(from: tbdContent)
        for cls in ownObjcClasses {
            if !cls.hasPrefix("_Tt") {
                filteredExports.append("_OBJC_CLASS_$_\(cls)")
                filteredExports.append("_OBJC_METACLASS_$_\(cls)")
            }
        }
        filteredExports.sort()
        return filteredExports
    }

    static func extractMissingModules(_ text: String) -> Set<String> {
        var result = Set<String>()
        let marker = "no such module '"
        var searchRange = text.startIndex..<text.endIndex
        while let markerRange = text.range(of: marker, range: searchRange) {
            let afterMarker = markerRange.upperBound
            guard let closeRange = text.range(of: "'", range: afterMarker..<text.endIndex) else { break }
            result.insert(String(text[afterMarker..<closeRange.lowerBound]))
            searchRange = closeRange.upperBound..<text.endIndex
        }
        // Parse `missing required module 'X'` and `missing required modules: 'A', 'B', ...`
        for line in text.components(separatedBy: "\n") {
            if let reqRange = line.range(of: "missing required module") {
                var s = reqRange.upperBound
                while let openQ = line.range(of: "'", range: s..<line.endIndex) {
                    let nameStart = openQ.upperBound
                    guard let closeQ = line.range(of: "'", range: nameStart..<line.endIndex) else { break }
                    let mod = String(line[nameStart..<closeQ.lowerBound]).trimmingCharacters(in: .whitespaces)
                    if !mod.isEmpty { result.insert(mod) }
                    s = closeQ.upperBound
                }
            }
            // Safety net for `module 'X' is an implementation detail of 'Y'`
            if let modRange = line.range(of: "module '"),
               let detailRange = line.range(of: "' is an implementation detail of", range: modRange.upperBound..<line.endIndex) {
                let mod = String(line[modRange.upperBound..<detailRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !mod.isEmpty { result.insert(mod) }
            }
        }
        return result
    }

    // Mirrors verify_public.py's emit_empty_stub(): a minimal Swift module (source, .swiftmodule,
    // .swiftinterface, dylib) under <frameworksDir>/<moduleName>.framework/ so `import
    // <moduleName>` resolves for a private SDK dependency the self-align compile can't otherwise
    // see (no real declarations, but selfAlignInterface only needs the import to succeed, not the
    // dependency's own symbols to be complete). Always written into selfAlignInterface's own
    // per-call temp frameworks dir, never the persistent repo-root LocalFrameworks/ -- that
    // directory is shared with orchestrate.py's private-target builds and can contain a
    // same-named module (e.g. Combine) that legitimately shadows the real SDK one for private
    // targets but must never shadow it here (confirmed: SoundAnalysis's self-align compile broke
    // as soon as LocalFrameworks/Combine.framework was rebuilt by an unrelated `orchestrate.py
    // Combine` run, because -F search order let our own hand-generated Combine -- which doesn't
    // emit primary-associated-type syntax for Publisher/Subject -- shadow the real one).
    private final class StubSourceNode {
        var children: [String: StubSourceNode] = [:]
        var arity: Int = 0
        var isProtocol: Bool = false
        var kind: String? = nil
    }

    private static func scanBalancedAngle(_ chars: [Character], start: Int) -> (closeIdx: Int, argCount: Int) {
        var depthAngle = 0
        var depthParen = 0
        var depthBracket = 0
        var count = 1
        var i = start
        while i < chars.count {
            let ch = chars[i]
            if ch == "<" {
                depthAngle += 1
            } else if ch == ">" {
                depthAngle -= 1
                if depthAngle == 0 {
                    return (i, count)
                }
            } else if ch == "(" {
                depthParen += 1
            } else if ch == ")" {
                if depthParen > 0 { depthParen -= 1 }
            } else if ch == "[" {
                depthBracket += 1
            } else if ch == "]" {
                if depthBracket > 0 { depthBracket -= 1 }
            } else if ch == "," && depthAngle == 1 && depthParen == 0 && depthBracket == 0 {
                count += 1
            }
            i += 1
        }
        return (-1, 0)
    }

    private static var tbdTypeKindsCache: [String: [String: String]] = [:]
    private static let tbdTypeKindsLock = NSLock()

    static func resolveDependencyTypeKinds(moduleName: String, sdkRoot: String) -> [String: String] {
        let cacheKey = "\(sdkRoot)|\(moduleName)"
        tbdTypeKindsLock.lock()
        if let cached = tbdTypeKindsCache[cacheKey] {
            tbdTypeKindsLock.unlock()
            return cached
        }
        tbdTypeKindsLock.unlock()

        let candidates = [
            "\(sdkRoot)/System/Library/PrivateFrameworks/\(moduleName).framework/\(moduleName).tbd",
            "\(sdkRoot)/System/Library/Frameworks/\(moduleName).framework/\(moduleName).tbd",
            "\(sdkRoot)/System/Library/SubFrameworks/\(moduleName).framework/\(moduleName).tbd",
        ]
        guard let tbdPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }),
              let tbdText = try? String(contentsOfFile: tbdPath, encoding: .utf8),
              let symPat = try? NSRegularExpression(pattern: "_\\$s[A-Za-z0-9_]+(?:CMn|OMn|VMn|Mp)\\b") else {
            tbdTypeKindsLock.lock()
            tbdTypeKindsCache[cacheKey] = [:]
            tbdTypeKindsLock.unlock()
            return [:]
        }

        let nsText = tbdText as NSString
        let matches = symPat.matches(in: tbdText, range: NSRange(location: 0, length: nsText.length))
        var seen = Set<String>()
        var kinds: [String: String] = [:]
        let prefix = "\(moduleName)."
        let badChars = CharacterSet(charactersIn: " ()<>")

        for m in matches {
            let sym = nsText.substring(with: m.range)
            guard seen.insert(sym).inserted else { continue }
            let kind: String
            if sym.hasSuffix("CMn") { kind = "class" }
            else if sym.hasSuffix("OMn") { kind = "enum" }
            else if sym.hasSuffix("VMn") { kind = "struct" }
            else if sym.hasSuffix("Mp") { kind = "protocol" }
            else { continue }
            guard let dem = demangle(symbol: sym) else { continue }
            var cleaned = dem
            if cleaned.hasPrefix("nominal type descriptor for ") {
                cleaned = String(cleaned.dropFirst("nominal type descriptor for ".count))
            } else if cleaned.hasPrefix("protocol descriptor for ") {
                cleaned = String(cleaned.dropFirst("protocol descriptor for ".count))
            }
            guard cleaned.hasPrefix(prefix) else { continue }
            let relPath = String(cleaned.dropFirst(prefix.count))
            guard !relPath.isEmpty && relPath.rangeOfCharacter(from: badChars) == nil else { continue }
            kinds[relPath] = kind
        }

        tbdTypeKindsLock.lock()
        tbdTypeKindsCache[cacheKey] = kinds
        tbdTypeKindsLock.unlock()
        return kinds
    }

    static func buildStubSource(moduleName: String, interfaceCode: String, tbdTypeKinds: [String: String] = [:]) -> String {
        if interfaceCode.isEmpty {
            return "// empty stub for \(moduleName)\n"
        }

        var tree: [String: StubSourceNode] = [:]
        let escapedMod = NSRegularExpression.escapedPattern(for: moduleName)
        let modPrefixPat = try? NSRegularExpression(pattern: "\\b\(escapedMod)\\.")
        let identPat = try? NSRegularExpression(pattern: "[A-Za-z_][A-Za-z0-9_]*")
        let declHeadPat = try? NSRegularExpression(pattern: "^\\s*(?:public\\s+|open\\s+|final\\s+|indirect\\s+|@\\w+(?:\\([^)]*\\))?\\s+)*(?:struct|class|enum|actor|protocol)\\b[^{]*?:\\s*([^{]+)")
        let protoPrefixPat = try? NSRegularExpression(pattern: "(?:\\b(?:any|some)\\s+|&\\s*)$")
        let extPat = try? NSRegularExpression(pattern: "^\\s*extension\\s+\(escapedMod)\\.([A-Za-z_][A-Za-z0-9_.]*)\\s*(?::|\\{|where\\b)")
        let nestedDeclPat = try? NSRegularExpression(pattern: "^\\s*(?:public\\s+|open\\s+|final\\s+|indirect\\s+|@\\w+(?:\\([^)]*\\))?\\s+)*(?:enum|struct|class|actor|typealias)\\s+([A-Za-z_][A-Za-z0-9_]*)\\b")

        let allLines = interfaceCode.components(separatedBy: "\n")

        for origLine in allLines {
            var rawLine = origLine
            var stripped = rawLine.trimmingCharacters(in: .whitespaces)
            if ["struct", "class", "enum", "protocol"].contains(where: { stripped == "import \($0) \(moduleName).\(moduleName)" }) {
                if tree[moduleName] == nil {
                    tree[moduleName] = StubSourceNode()
                }
                continue
            }
            var stubKind: String? = nil
            if stripped.hasPrefix("// @stub-kind:") {
                let rest = String(stripped.dropFirst("// @stub-kind:".count)).trimmingCharacters(in: .whitespaces)
                let parts = rest.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                if parts.count == 2 {
                    let k = String(parts[0])
                    if k == "enum" || k == "class" || k == "struct" || k == "protocol" {
                        stubKind = k
                        rawLine = String(parts[1])
                        stripped = rawLine
                    } else {
                        continue
                    }
                } else {
                    continue
                }
            } else if stripped.hasPrefix("// @stub-type:") {
                rawLine = String(stripped.dropFirst("// @stub-type:".count)).trimmingCharacters(in: .whitespaces)
                stripped = rawLine
            } else if stripped.isEmpty || stripped.hasPrefix("//") || stripped.hasPrefix("import ") {
                continue
            }

            let nsLine = rawLine as NSString
            let lineLen = nsLine.length
            var confSpan: (Int, Int)? = nil
            if let dm = declHeadPat?.firstMatch(in: rawLine, range: NSRange(location: 0, length: lineLen)) {
                let r = dm.range(at: 1)
                if r.location != NSNotFound {
                    confSpan = (r.location, r.location + r.length)
                }
            }
            let whereRange = nsLine.range(of: " where ")
            let whereIdx = whereRange.location != NSNotFound ? whereRange.location : -1
            let braceIdx: Int
            if whereIdx != -1 {
                let br = nsLine.range(of: "{", range: NSRange(location: whereIdx, length: lineLen - whereIdx))
                braceIdx = br.location != NSNotFound ? br.location : -1
            } else {
                braceIdx = -1
            }

            let chars = Array(rawLine)
            let matches = modPrefixPat?.matches(in: rawLine, range: NSRange(location: 0, length: lineLen)) ?? []
            for m in matches {
                // Convert UTF-16 match end to character index via substring prefix length
                let matchStartUTF16 = m.range.location
                let matchEndUTF16 = m.range.location + m.range.length
                var pos = nsLine.substring(to: matchEndUTF16).count
                var segments: [(String, Int)] = []
                while pos < chars.count {
                    let utf16Start = String(chars[0..<pos]).utf16.count
                    guard let im = identPat?.firstMatch(in: rawLine, options: [.anchored], range: NSRange(location: utf16Start, length: lineLen - utf16Start)) else {
                        break
                    }
                    let segName = nsLine.substring(with: im.range)
                    pos += segName.count
                    var segArity = 0
                    var wsPos = pos
                    while wsPos < chars.count && (chars[wsPos] == " " || chars[wsPos] == "\t") {
                        wsPos += 1
                    }
                    if wsPos < chars.count && chars[wsPos] == "<" {
                        let (closeIdx, argCount) = scanBalancedAngle(chars, start: wsPos)
                        if closeIdx != -1 {
                            segArity = argCount
                            pos = closeIdx + 1
                        }
                    }
                    segments.append((segName, segArity))
                    if pos < chars.count && chars[pos] == "." {
                        let nextUTF16 = String(chars[0..<(pos + 1)]).utf16.count
                        if nextUTF16 < lineLen,
                           identPat?.firstMatch(in: rawLine, options: [.anchored], range: NSRange(location: nextUTF16, length: lineLen - nextUTF16)) != nil {
                            pos += 1
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }

                while let last = segments.last, last.1 == 0 && (last.0 == "Type" || last.0 == "Protocol" || last.0 == "self") {
                    segments.removeLast()
                }
                guard let firstSeg = segments.first,
                      let firstChar = firstSeg.0.first,
                      firstChar.isUppercase || firstChar == "_" else {
                    continue
                }

                let prefix = nsLine.substring(to: matchStartUTF16)
                let prefixLen = (prefix as NSString).length
                var isProto = protoPrefixPat?.firstMatch(in: prefix, range: NSRange(location: 0, length: prefixLen)) != nil
                if !isProto, let cs = confSpan, cs.0 <= matchStartUTF16 && matchStartUTF16 < cs.1 {
                    isProto = true
                }
                if !isProto && whereIdx != -1 {
                    let endW = braceIdx != -1 ? braceIdx : lineLen
                    if whereIdx < matchStartUTF16 && matchStartUTF16 < endW {
                        let between = nsLine.substring(with: NSRange(location: whereIdx, length: matchStartUTF16 - whereIdx)) as NSString
                        let lastColon = between.range(of: ":", options: .backwards).location
                        let lastComma = between.range(of: ",", options: .backwards).location
                        let colonPos = lastColon != NSNotFound ? lastColon : -1
                        let commaPos = lastComma != NSNotFound ? lastComma : -1
                        if colonPos > commaPos {
                            isProto = true
                        }
                    }
                }

                var currMap = tree
                var leaf: StubSourceNode? = nil
                for (idx, (segName, segArity)) in segments.enumerated() {
                    let node: StubSourceNode
                    if idx == 0 {
                        if let existing = tree[segName] {
                            node = existing
                        } else {
                            node = StubSourceNode()
                            tree[segName] = node
                        }
                    } else if let parent = leaf {
                        if let existing = parent.children[segName] {
                            node = existing
                        } else {
                            node = StubSourceNode()
                            parent.children[segName] = node
                        }
                    } else {
                        node = StubSourceNode()
                        currMap[segName] = node
                    }
                    if segArity > node.arity {
                        node.arity = segArity
                    }
                    leaf = node
                    currMap = node.children
                }
                if let leaf = leaf {
                    if isProto {
                        leaf.isProtocol = true
                    }
                    if let k = stubKind {
                        leaf.kind = k
                        if k == "protocol" {
                            leaf.isProtocol = true
                        }
                    }
                }
            }
        }

        if tree.isEmpty {
            return "// empty stub for \(moduleName)\n"
        }

        if !tbdTypeKinds.isEmpty {
            func applyTbdKinds(nodes: [String: StubSourceNode], prefix: String) {
                for (name, node) in nodes {
                    let relPath = prefix.isEmpty ? name : "\(prefix).\(name)"
                    applyTbdKinds(nodes: node.children, prefix: relPath)
                    guard node.kind == nil, let tbdKind = tbdTypeKinds[relPath] else { continue }
                    if tbdKind == "class" {
                        node.kind = "class"
                        node.isProtocol = false
                    } else if tbdKind == "enum" || tbdKind == "struct" {
                        if !node.isProtocol {
                            node.kind = tbdKind
                        }
                    } else if tbdKind == "protocol" {
                        if node.children.isEmpty && node.arity == 0 {
                            let fq = "\(moduleName).\(relPath)"
                            let usedConcretely = interfaceCode.contains("[\(fq) :") ||
                                                 interfaceCode.contains("[\(fq):") ||
                                                 interfaceCode.contains("Set<\(fq)>") ||
                                                 interfaceCode.contains("\(fq)(")
                            if !usedConcretely {
                                node.kind = "protocol"
                                node.isProtocol = true
                            }
                        }
                    }
                }
            }
            applyTbdKinds(nodes: tree, prefix: "")
        }

        // Prune nested types already declared by `extension <moduleName>.<ParentPath>` in interfaceCode.
        var extDepth: Int? = nil
        var extParent: String? = nil
        var braceDepth = 0
        for rawLine in allLines {
            let nsLine = rawLine as NSString
            let lineLen = nsLine.length
            if extDepth == nil {
                if let em = extPat?.firstMatch(in: rawLine, range: NSRange(location: 0, length: lineLen)), em.range(at: 1).location != NSNotFound {
                    extParent = nsLine.substring(with: em.range(at: 1))
                    extDepth = braceDepth
                }
            } else if braceDepth == extDepth! + 1 {
                if let nm = nestedDeclPat?.firstMatch(in: rawLine, range: NSRange(location: 0, length: lineLen)),
                   nm.range(at: 1).location != NSNotFound,
                   let parentPath = extParent {
                    let nestedName = nsLine.substring(with: nm.range(at: 1))
                    let segs = parentPath.split(separator: ".").map(String.init)
                    var nodeMap = tree
                    var targetInfo: StubSourceNode? = nil
                    for (idx, seg) in segs.enumerated() {
                        guard let info = nodeMap[seg] else { break }
                        if idx == segs.count - 1 {
                            targetInfo = info
                        } else {
                            nodeMap = info.children
                        }
                    }
                    if let targetInfo = targetInfo {
                        targetInfo.children.removeValue(forKey: nestedName)
                    }
                }
            }
            braceDepth += rawLine.filter { $0 == "{" }.count - rawLine.filter { $0 == "}" }.count
            if let ed = extDepth, braceDepth <= ed {
                extDepth = nil
                extParent = nil
            }
        }

        func renderNode(name: String, info: StubSourceNode, indent: String = "") -> [String] {
            let children = info.children
            let arity = info.arity
            let kind = info.kind
            let isProto = info.isProtocol && children.isEmpty && arity == 0
            if isProto {
                return ["\(indent)public protocol \(name) {}"]
            }
            var gp = ""
            if arity > 0 {
                let letters = ["A", "B", "C", "D", "E", "F", "G"]
                let params = (0..<arity).map { i in
                    (i < letters.count && children[letters[i]] == nil) ? letters[i] : "T\(i)"
                }
                gp = "<\(params.joined(separator: ", "))>"
            }
            let err = name.hasSuffix("Error") ? "Swift.Error, " : ""
            if kind == "enum" {
                if children.isEmpty {
                    return ["\(indent)public enum \(name)\(gp): \(err)Hashable, Codable, Sendable { case _stub }"]
                }
                var lines = ["\(indent)public enum \(name)\(gp): \(err)Hashable, Codable, Sendable {", "\(indent)    case _stub"]
                for cname in children.keys.sorted() {
                    lines.append(contentsOf: renderNode(name: cname, info: children[cname]!, indent: indent + "    "))
                }
                lines.append("\(indent)}")
                return lines
            }
            if kind == "class" {
                var lines = [
                    "\(indent)open class \(name)\(gp): \(err)Hashable, @unchecked Sendable {",
                    "\(indent)    public init() {}",
                    "\(indent)    public static func == (lhs: \(name), rhs: \(name)) -> Swift.Bool { false }",
                    "\(indent)    public func hash(into hasher: inout Swift.Hasher) {}",
                ]
                for cname in children.keys.sorted() {
                    lines.append(contentsOf: renderNode(name: cname, info: children[cname]!, indent: indent + "    "))
                }
                lines.append("\(indent)}")
                return lines
            }
            if children.isEmpty {
                return ["\(indent)public struct \(name)\(gp): \(err)Hashable, Codable, Sendable {}"]
            }
            var lines = ["\(indent)public struct \(name)\(gp): \(err)Hashable, Codable, Sendable {"]
            for cname in children.keys.sorted() {
                lines.append(contentsOf: renderNode(name: cname, info: children[cname]!, indent: indent + "    "))
            }
            lines.append("\(indent)}")
            return lines
        }

        var outLines = ["// auto-generated stub for \(moduleName)"]
        for tname in tree.keys.sorted() {
            outLines.append(contentsOf: renderNode(name: tname, info: tree[tname]!))
        }
        return outLines.joined(separator: "\n") + "\n"
    }

    static func emitEmptyStubFramework(moduleName: String, sdkRoot: String, frameworksDir: String, interfaceCode: String = "") {
        let fw = "\(frameworksDir)/\(moduleName).framework"

        // If a real, already-built framework for this module exists in the project's own
        // persistent LocalFrameworks/ (built by orchestrate.py's private-target pipeline, e.g.
        // FeatureFlags), copy it in read-only rather than synthesizing an empty stub -- an empty
        // stub would be missing every real declaration (e.g. HealthKit's real
        // `FeatureFlags.FeatureFlagsKey` conformance), causing spurious "no type named X in
        // module" errors. Mirrors verify_public.py's own emit_empty_stub().
        //
        // Resolved relative to the GENERATOR BINARY, not cwd: verify_public.py (since the
        // generated/-intermediates relocation) runs the generator with cwd set to a per-framework
        // temp dir, so a cwd-relative "LocalFrameworks/" would never find the project's copy and
        // HealthKit would fall back to an empty FeatureFlags stub (failing first-run
        // self-alignment with "no type named 'FeatureFlagsKey' in module 'FeatureFlags'").
        // argv[0] is used rather than Bundle.main.executablePath because the latter is nil for
        // a plain `swiftc -o` binary (not a bundle), and here the caller always invokes the
        // binary by an explicit, cwd-independent absolute path.
        let repoRoot = (CommandLine.arguments[0] as NSString).deletingLastPathComponent
        let candidates = [
            "\(repoRoot)/LocalFrameworks/\(moduleName).framework",
            "LocalFrameworks/\(moduleName).framework",
        ]
        if let persistentFw = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }),
           (try? FileManager.default.copyItem(atPath: persistentFw, toPath: fw)) != nil,
           FileManager.default.fileExists(atPath: fw) {
            return
        }

        let modDir = "\(fw)/Modules/\(moduleName).swiftmodule"
        guard (try? FileManager.default.createDirectory(atPath: modDir, withIntermediateDirectories: true)) != nil else { return }

        let srcPath = NSTemporaryDirectory() + "_empty_stub_\(moduleName)_\(UUID().uuidString).swift"
        let tbdKinds = resolveDependencyTypeKinds(moduleName: moduleName, sdkRoot: sdkRoot)
        let stubSource = buildStubSource(moduleName: moduleName, interfaceCode: interfaceCode, tbdTypeKinds: tbdKinds)
        guard (try? stubSource.write(toFile: srcPath, atomically: true, encoding: .utf8)) != nil else { return }
        defer { try? FileManager.default.removeItem(atPath: srcPath) }

        let iface = "\(modDir)/arm64-apple-macos.swiftinterface"
        let modFile = "\(modDir)/arm64-apple-macos.swiftmodule"
        let emitModule = Process()
        emitModule.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
        emitModule.arguments = [
            "-emit-module", "-module-name", moduleName, srcPath,
            "-enable-library-evolution", "-language-mode", "6",
            "-sdk", sdkRoot,
            "-emit-module-interface-path", iface, "-o", modFile
        ]
        // Process.waitUntilExit() traps if the process was never actually launched -- bail out
        // the same best-effort way every earlier step in this function already does (guard +
        // return) rather than swallow a launch failure via `try?` and crash on the next line.
        guard (try? emitModule.run()) != nil else { return }
        emitModule.waitUntilExit()

        let lib = "\(fw)/\(moduleName)"
        let emitLib = Process()
        emitLib.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
        emitLib.arguments = [
            "-emit-library", "-o", lib, srcPath,
            "-enable-library-evolution", "-module-name", moduleName,
            "-sdk", sdkRoot, "-language-mode", "6",
            "-Xlinker", "-install_name",
            "-Xlinker", "/System/Library/Frameworks/\(moduleName).framework/\(moduleName)",
            "-Xlinker", "-not_for_dyld_shared_cache"
        ]
        guard (try? emitLib.run()) != nil else { return }
        emitLib.waitUntilExit()
    }

}
