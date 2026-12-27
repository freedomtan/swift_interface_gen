import Foundation

@main
struct SwiftInterfaceGen {
    // Some modules are declared "implementation detail" of an umbrella module and can't be
    // imported directly -- e.g. `import RealityFoundation` fails with "module
    // 'RealityFoundation' is an implementation detail of 'RealityKit'; import 'RealityKit'
    // instead", the same error for every RealityKit-family framework (RealityKit,
    // _RealityKit_SwiftUI, _RealityKit_ComputeGraph, _USDKit_RealityKit) and every
    // AppIntents-family one (AppIntentsTypeSupport -> AppIntents). Used both to substitute the
    // import statement (resolveImports()) and to rewrite dotted-qualified type references in
    // the generated code body itself (applyObjCAndFoundationRenames) -- fixing only the import
    // leaves `AppIntentsTypeSupport.SomeType` references unresolvable, since that literal
    // module-qualifier name never becomes valid no matter what gets imported.
    static let implementationDetailUmbrellas: [String: String] = [
        "AppIntentsTypeSupport": "AppIntents",
        "RealityFoundation": "RealityKit",
    ]

    static func main() {
        ensureDeterministicHashing()
        let args = CommandLine.arguments
        ConfigManager.verbose = args.contains("--verbose") || args.contains("--debug")
        if args.contains("--compare") {
            runCompare(args: args)
            return
        }
        if args.count < 2 {
            print("Usage: swift-interface-gen <path_to_tbd> [--config <path_to_config.json>] [--verbose|--debug] or swift-interface-gen --compare <tbd_path> <dylib_path> [aliases_output_path]")
            return
        }

        let tbdPath = args[1]
        
        if let configIndex = args.firstIndex(of: "--config"), configIndex + 1 < args.count {
            ConfigManager.load(from: args[configIndex + 1])
        }

        guard let content = try? String(contentsOfFile: tbdPath, encoding: .utf8) else {
            print("Error: Could not read TBD file at \(tbdPath)")
            return
        }

        let currentModule = (tbdPath as NSString).lastPathComponent.replacingOccurrences(of: ".tbd", with: "")
        // A .tbd for a framework with `reexported-libraries:` is a multi-document file: its
        // own `--- !tapi-tbd` document, followed by one more per reexported library (Apple
        // flattens each dependency's full symbol table into the same file at .tbd-generation
        // time). Scanning the whole file for symbols would double-count those reexported
        // symbols as if they were this target's own — they're already fetched separately,
        // correctly, via extractReexportedLibraries()'s explicit per-library .tbd lookup below
        // (depth 1). Only the first document is this target's own ABI.
        let ownDocument = content.components(separatedBy: "--- !tapi-tbd").dropFirst().first.map { "--- !tapi-tbd" + $0 } ?? content
        let symbols = extractSymbols(from: ownDocument)
        
        let parser = Parser()
        parser.defaultModule = currentModule
        parser.primaryTargetModule = currentModule
        parser.currentPrecomputeModule = currentModule
        parser.tbdPath = tbdPath
        parser.selfAlignEnabled = args.contains("--self-align")
        
        let reexportedLibraries = extractReexportedLibraries(from: content)
        for lib in reexportedLibraries {
            let libPath = resolveLibraryPath(lib)
            if let libContent = try? String(contentsOfFile: libPath, encoding: .utf8) {
                if ConfigManager.verbose { print("Discovered dependency: \(lib) -> \(libPath)", to: &Self.standardError) }
                let libModule = (lib as NSString).lastPathComponent.replacingOccurrences(of: ".framework", with: "")
                if Self.implementationDetailUmbrellas[libModule] == currentModule { continue }
                // ObjC classes from dependency frameworks appear as __C.ClassName in Swift.
                // Register them under "__C" so stub generation knows not to create local stubs for them.
                registerObjcClasses(from: libContent, parser: parser, module: "__C")
                let libSymbols = extractSymbols(from: libContent)
                processSymbols(libSymbols, parser: parser, module: libModule, depth: 1)
            }
        }
        
        // Process Swift symbols first so enum/struct kinds are established before
        // ObjC class registration, preventing ObjC from overriding Swift-known kinds.
        processSymbols(symbols, parser: parser, module: currentModule, depth: 0)
        registerObjcClasses(from: content, parser: parser, module: currentModule)
        
        if let dict = try? JSONSerialization.data(withJSONObject: parser.discoveredGenerics, options: [.prettyPrinted]),
           let str = String(data: dict, encoding: .utf8) {
            try? str.write(toFile: "discovered_generics.json", atomically: true, encoding: .utf8)
        }

        let startGen = Date()
        let allCode = parser.generateAll()
        if ConfigManager.verbose { print("generateAll took: \(Date().timeIntervalSince(startGen))s", to: &Self.standardError) }

        let startPost = Date()
        // ObjC bridge files must exist BEFORE postProcess() runs: postProcess()'s
        // --self-align path (selfAlignInterface) compiles the generated interface to a
        // temp dylib and needs the bridge header to resolve bridged ObjC types. Writing
        // them afterwards (as this used to) meant the very first run in a fresh cwd
        // silently failed self-alignment (e.g. Network's 857 / HealthKit's 175 first-pass
        // stubs), succeeding only on a second run that found a stale bridge on disk.
        writeObjcBridgeFiles(parser: parser, currentModule: currentModule, swiftCode: allCode)

        // Bare-name aliases for the framework's own undeclared ObjC/C types (see
        // Parser.isSelfOwnedObjCTypeName), skipping any name the bridge header already declares.
        let bridgeText = (try? String(contentsOfFile: "\(currentModule)Interface_bridge.h", encoding: .utf8)) ?? ""
        var aliasedCode = allCode
        for c in parser.selfOwnedAliasCandidates where !bridgeText.containsWord(c.name) {
            aliasedCode += "public typealias \(c.name)\(c.gps) = \(c.flattenedName)\(c.gps)\n"
        }
        for name in parser.selfOwnedStubCandidates where !bridgeText.containsWord(name) {
            aliasedCode += "public struct \(name): Hashable, Codable, Sendable {}\n"
            if name.hasPrefix("__C_") {
                let shortName = String(name.dropFirst(4))
                if !bridgeText.containsWord(shortName) &&
                   !aliasedCode.contains("public typealias \(shortName) =") &&
                   !parser.selfOwnedAliasCandidates.contains(where: { $0.name == shortName }) {
                    aliasedCode += "public typealias \(shortName) = \(name)\n"
                }
            }
        }
        if currentModule == "AppKit" {
            let publicAppKitTypes = Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "AppKit")
                .union(Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "Foundation"))
            appendOverlayObjCClassStubs(to: &aliasedCode, module: "AppKit", publicHeaderTypes: publicAppKitTypes, parser: parser)
            if aliasedCode.containsWord("NSUnderlineStyle") {
                aliasedCode += "extension NSUnderlineStyle: Swift.Hashable {}\n"
            }
        }
        if currentModule == "Foundation" {
            let publicFoundationTypes = Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "Foundation")
            appendOverlayObjCClassStubs(to: &aliasedCode, module: "Foundation", publicHeaderTypes: publicFoundationTypes, parser: parser)
            if aliasedCode.containsWord("BundleResourceRequest") &&
               !publicFoundationTypes.contains("NSBundleResourceRequest") &&
               !aliasedCode.contains("class BundleResourceRequest") {
                aliasedCode += "open class BundleResourceRequest: NSObject {}\n"
            }
        }

        let finalCode = postProcess(aliasedCode, parser: parser)
        if ConfigManager.verbose { print("postProcess took: \(Date().timeIntervalSince(startPost))s", to: &Self.standardError) }
        
        if let stubsIndex = args.firstIndex(of: "--generate-stubs"), stubsIndex + 1 < args.count {
            let outputDir = args[stubsIndex + 1]
            // A stub-module import cycle (detected below) used to be resolved by the CALLER
            // (orchestrate.py) killing this process and spawning a fresh one with an updated
            // SWIFT_INTERFACE_GEN_BUILDING_TARGETS -- which re-parsed every transitively
            // discovered dependency's own .tbd from scratch, since a new process starts with an
            // empty Parser. Retrying in-process instead reuses this same `parser`, whose
            // processedModules guard (see processSymbols()) already makes a repeat
            // generateStubs() call skip all the expensive demangle/parse work for any dependency
            // it already processed -- only the (cheap) rendering actually redoes work.
            // Frozen once, before any retry, and reused for every retry's generateStubs() call
            // -- see the matching comment on generateStubs()'s selfDeclaredExtensionPaths
            // parameter (GenerateStubs.swift) for why re-reading parser.selfDeclaredExternalExtensionPaths
            // fresh on a later retry would be wrong, not just redundant.
            let frozenSelfDeclaredExtensionPaths = parser.selfDeclaredExternalExtensionPaths
            let maxCycleRetries = 10
            for _ in 0..<maxCycleRetries {
                generateStubs(outputCode: finalCode, currentModule: currentModule, outputDir: outputDir, parser: parser, selfDeclaredExtensionPaths: frozenSelfDeclaredExtensionPaths)
                let stubModules = ((try? FileManager.default.contentsOfDirectory(atPath: outputDir)) ?? [])
                    .filter { $0.hasSuffix(".swift") }
                    .map { String($0.dropLast(".swift".count)) }
                let cyclicStubModules = findStubImportCycles(outputDir: outputDir, stubModules: stubModules)
                let currentTargets = Set((ProcessInfo.processInfo.environment["SWIFT_INTERFACE_GEN_BUILDING_TARGETS"] ?? "")
                    .split(separator: ",").map(String.init))
                let newCycles = cyclicStubModules.subtracting(currentTargets)
                if newCycles.isEmpty { break }
                let allCyclic = currentTargets.union(cyclicStubModules).sorted()
                print("  Detected stub-module import cycle: \(newCycles.sorted()) -- regenerating with back-references stripped", to: &Self.standardError)
                setenv("SWIFT_INTERFACE_GEN_BUILDING_TARGETS", allCyclic.joined(separator: ","), 1)
                try? FileManager.default.removeItem(atPath: outputDir)
                try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
            }
            // Report whatever SWIFT_INTERFACE_GEN_BUILDING_TARGETS this process ended up
            // resolving to (it can grow beyond what the caller originally seeded it with) back
            // to orchestrate.py via a sidecar file, so its own LATER subprocess invocations for
            // this same target (the post-dependency-build rescan passes) stay consistent --
            // otherwise those would regenerate stub content without the back-reference
            // stripping that made this cycle resolvable, reintroducing the same problem.
            let finalTargets = ProcessInfo.processInfo.environment["SWIFT_INTERFACE_GEN_BUILDING_TARGETS"] ?? ""
            try? finalTargets.write(toFile: "\(outputDir)/.circular_targets", atomically: true, encoding: .utf8)
            return
        }
        
        let imports = resolveImports(from: allCode, currentModule: currentModule, parser: parser)
        let alignedCode = annotateMacOSUnavailableDeclarations(finalCode, importedModules: imports, parser: parser)
        let reexportedModules = Set(reexportedLibraries.map { ($0 as NSString).lastPathComponent })
        for imp in imports {
            if reexportedModules.contains(imp) {
                print("@_exported import \(imp)")
            } else {
                print("import \(imp)")
            }
        }
        
        // Filter out symbols that our mock library cannot provide (see filteredExportSymbols()
        // for the shared logic, also reused by selfAlignInterface()).
        let filteredExports = filteredExportSymbols(currentModule: currentModule, tbdContent: content, parser: parser)

        let exportsContent = filteredExports.joined(separator: "\n") + "\n"
        try? exportsContent.write(toFile: "\(currentModule)_exports.txt", atomically: true, encoding: .utf8)
        
        print(alignedCode)
        
    }

    // Swift seeds its Set/Dictionary hashing randomly per process, so iterating `members`,
    // `conformances`, `discoveredGenerics`, etc. yields a different order every run. That order
    // is observable in the generated source (member ordering, and even whether an
    // `associatedtype`/`@_silgen_name` requirement is emitted at all -- HealthKit alternates
    // between 174 and 175 self-align stubs), which makes output non-reproducible and silently
    // defeats orchestrate.py's byte-for-byte stub-source cache. SWIFT_DETERMINISTIC_HASHING=1
    // makes the ordering stable for a fixed Swift runtime version.
    //
    // It MUST be set before the Swift runtime initializes -- a setenv() from inside main() is
    // too late, since the seed is already captured (verified: in-process setenv does nothing).
    // So re-exec ourselves exactly once with the variable set. The guard variable prevents an
    // infinite loop if exec somehow fails to take effect.
    static func ensureDeterministicHashing() {
        let env = ProcessInfo.processInfo.environment
        if env["SWIFT_DETERMINISTIC_HASHING"] != nil || env["_SWIFT_INTERFACE_GEN_REEXEC"] != nil {
            return
        }
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return }
        let path = String(cString: buffer)
        var childEnv = env
        childEnv["SWIFT_DETERMINISTIC_HASHING"] = "1"
        childEnv["_SWIFT_INTERFACE_GEN_REEXEC"] = "1"
        // + nil terminator on each, per execve's char ** contract.
        var argv = CommandLine.arguments.map { strdup($0) }
        argv.append(nil)
        var envp = childEnv.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        execve(path, argv, envp)
        // Only reached if execve failed (e.g. the binary was deleted mid-run); fall through and
        // run normally rather than aborting -- output is merely nondeterministic, not broken.
    }


    struct StandardError: TextOutputStream {
        func write(_ string: String) {
            fputs(string, stderr)
        }
    }
    static var standardError = StandardError()
}

@_silgen_name("swift_demangle")
func _stdlib_demangleImpl(
    _ mangledName: UnsafePointer<Int8>,
    mangledNameLength: Int,
    outputBuffer: UnsafeMutablePointer<Int8>?,
    outputBufferLength: UnsafeMutablePointer<Int>?,
    flags: Int32
) -> UnsafeMutablePointer<Int8>?

@_silgen_name("swift_demangle_flat")
func swift_demangle_flat(_ symbol: UnsafePointer<Int8>) -> UnsafePointer<Int8>?

@_silgen_name("swift_demangle_ast")
func swift_demangle_ast(_ symbol: UnsafePointer<Int8>) -> UnsafePointer<Int8>?
